//! `ControlCLIParser`: arguments to a request (or a client-side automation), with the Swift CLI's
//! rules, defaults and messages.

use crate::failure::{Failure, Result};
use crate::help::{FEISHU_SCHEDULE_HELP, HELP};
use crate::json::encoder_number;
use crate::request::{Request, PANE_ENV, SESSION_ENV, SOCKET_ENV, TERMINAL_CREATOR};
use crate::state_dir::Env;
use serde_json::{Map, Value};

#[derive(Debug, Clone, PartialEq)]
pub enum Source {
    File(String),
    Inline(String),
    Stdin,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ScriptSpec {
    pub source: Source,
    pub args: Map<String, Value>,
    pub all: bool,
    pub duration: Option<f64>,
    pub fail_fast: bool,
    pub indent: bool,
    pub session: Option<String>,
    pub block: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Output {
    Json,
    Keymap,
    ConfigReload,
    Quiet,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Automation {
    Script(ScriptSpec),
    Events { session: Option<String>, all: bool },
    Wait { target: String, session: Option<String>, duration: Option<f64> },
    Api { method: String, args: Map<String, Value>, output: Output },
    ApiList { quiet: bool },
    ApiDescribe(String),
    ConfigCheck(Option<String>),
    BlockTypes,
    Requests(Vec<Request>),
    SessionMove { session: Option<String>, before: Option<String>, after: Option<String>, index: Option<i64> },
    WindowMove { window: Option<String>, session: Option<String>, before: Option<String>, after: Option<String>, index: Option<i64> },
    WindowInspect { window: Option<String>, session: Option<String> },
}

#[derive(Debug, Clone, PartialEq)]
pub struct Invocation {
    pub request: Request,
    pub socket: Option<String>,
    pub json: bool,
    pub trim: bool,
    pub listing: String,
    pub automation: Option<Automation>,
    pub sessions: Vec<String>,
    pub focus_window: bool,
    /// `send --enter`: Return goes as its own key press after the text (see `runner::ENTER_DELAY`).
    pub enter: bool,
}

impl Invocation {
    fn new(request: Request, socket: Option<String>, json: bool) -> Self {
        Invocation { request, socket, json, trim: false, listing: "sessions".into(), automation: None, sessions: vec![], focus_window: false, enter: false }
    }
}

/// What reads stdin: the real one, or a test's bytes.
pub struct Stdin<'a> {
    pub data: Option<&'a dyn Fn() -> Vec<u8>>,
}

impl Stdin<'_> {
    pub fn real() -> Stdin<'static> {
        Stdin { data: None }
    }

    fn read(&self) -> Vec<u8> {
        match self.data {
            Some(f) => f(),
            None => read_stdin(),
        }
    }

    /// Reads only when stdin is not a terminal (the real one), or always (a test's).
    fn read_if_piped(&self) -> Option<Vec<u8>> {
        match self.data {
            Some(f) => Some(f()),
            None => (!stdin_is_terminal()).then(read_stdin),
        }
    }
}

pub fn read_stdin() -> Vec<u8> {
    use std::io::Read;
    let mut out = Vec::new();
    let _ = std::io::stdin().read_to_end(&mut out);
    out
}

pub fn stdin_is_terminal() -> bool {
    use std::io::IsTerminal;
    std::io::stdin().is_terminal()
}

fn bad(message: impl Into<String>) -> Failure {
    Failure::new(message)
}

pub fn is_script_path(value: &str) -> bool {
    value.ends_with(".lua") || value.contains('/')
}

/// `10m`, `90s`, `1h30m`, `500ms` or a number of seconds.
pub fn duration(raw: &str) -> Result<f64> {
    if let Ok(seconds) = raw.parse::<f64>() {
        if seconds >= 0.0 {
            return Ok(seconds);
        }
    }
    let invalid = || bad(format!("Invalid duration: {raw}"));
    let chars: Vec<char> = raw.chars().collect();
    let mut total = 0.0;
    let mut number = String::new();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        if c.is_numeric() || c == '.' {
            number.push(c);
            i += 1;
            continue;
        }
        let mut unit = c.to_string();
        i += 1;
        if unit == "m" && i < chars.len() && chars[i] == 's' {
            unit = "ms".into();
            i += 1;
        }
        let scale = match unit.as_str() {
            "ms" => 0.001,
            "s" => 1.0,
            "m" => 60.0,
            "h" => 3600.0,
            _ => return Err(invalid()),
        };
        let value: f64 = number.parse().map_err(|_| invalid())?;
        total += value * scale;
        number.clear();
    }
    if !number.is_empty() || !(total > 0.0 || raw == "0") {
        return Err(invalid());
    }
    Ok(total)
}

fn swift_double(raw: &str) -> Option<f64> {
    if raw.is_empty() || raw.starts_with(char::is_whitespace) || raw.ends_with(char::is_whitespace) {
        return None;
    }
    raw.parse::<f64>().ok()
}

/// `KEY=VALUE` for `fugue do ACTION`: `true`/`false`/`null`, JSON, a number, else a string.
pub fn parse_assignment_value(raw: &str) -> Value {
    match raw {
        "true" => return Value::Bool(true),
        "false" => return Value::Bool(false),
        "null" => return Value::Null,
        _ => {}
    }
    if raw.starts_with('{') || raw.starts_with('[') || raw.starts_with('"') {
        if let Ok(v) = serde_json::from_str::<Value>(raw) {
            return crate::json::as_configuration_value(&v);
        }
    }
    if let Some(n) = swift_double(raw) {
        let count = raw.chars().count();
        if n.is_finite()
            && raw.trim_matches(|c| c == ' ' || c == '\t') == raw
            && !(count > 1 && raw.starts_with('0') && !raw.starts_with("0."))
            && !(count > 2 && raw.starts_with("-0") && !raw.starts_with("-0."))
        {
            return encoder_number(n);
        }
    }
    Value::String(raw.to_string())
}

/// `n=2` is a number, `on=true` a boolean, anything else a string (Lua script arguments).
pub fn script_value(raw: &str) -> Value {
    match raw {
        "true" => return Value::Bool(true),
        "false" => return Value::Bool(false),
        _ => {}
    }
    if let Some(n) = swift_double(raw) {
        if n.is_finite() && !raw.starts_with('+') {
            return encoder_number(n);
        }
    }
    Value::String(raw.to_string())
}

/// `--args JSON|@FILE|-`.
pub fn read_args(raw: &str, stdin: &Stdin) -> Result<Map<String, Value>> {
    let data = if raw == "-" {
        stdin.read()
    } else if let Some(path) = raw.strip_prefix('@') {
        std::fs::read(path).map_err(|_| bad(format!("Cannot read {path}")))?
    } else {
        raw.as_bytes().to_vec()
    };
    match serde_json::from_slice::<Value>(&data) {
        Ok(Value::Object(map)) => match crate::json::as_configuration_value(&Value::Object(map)) {
            Value::Object(m) => Ok(m),
            _ => unreachable!(),
        },
        _ => Err(bad("Arguments must be a JSON object")),
    }
}

/// `UUID(uuidString:)`: 8-4-4-4-12 hex digits.
pub fn is_uuid(raw: &str) -> bool {
    let parts: Vec<&str> = raw.split('-').collect();
    parts.len() == 5
        && [8, 4, 4, 4, 12].iter().zip(&parts).all(|(n, p)| p.len() == *n && p.chars().all(|c| c.is_ascii_hexdigit()))
}

/// A bare UUID gets its kind's prefix (`block:`, `window:`, `session:`).
pub fn prefixed(raw: &str, kind: &str) -> String {
    if raw.starts_with(&format!("{kind}:")) || !is_uuid(raw) {
        raw.to_string()
    } else {
        format!("{kind}:{raw}")
    }
}

fn parse_flag_bool(token: &str, prefix: &str) -> Result<Option<bool>> {
    if token == prefix {
        return Ok(Some(true));
    }
    if let Some(v) = token.strip_prefix(&format!("{prefix}=")) {
        return match v {
            "true" | "1" => Ok(Some(true)),
            "false" | "0" => Ok(Some(false)),
            _ => Err(bad(format!("Use {prefix}[=true|false]"))),
        };
    }
    Ok(None)
}

/// Commands the sibling GUI binary runs (Lua, agent installers, config checks).
#[derive(Debug, Clone, PartialEq)]
pub enum GuiDelegation {
    Direct(Vec<String>),
    Control(Vec<String>),
}

pub fn gui_delegation_if_needed(raw: &[String]) -> Option<GuiDelegation> {
    if raw.first().map(String::as_str) == Some("--check-config") {
        return Some(GuiDelegation::Direct(raw.to_vec()));
    }
    let (_, args) = crate::state_dir::extract_flag(raw).ok()?;
    let verb = args.first()?;
    let sub = args.get(1).map(String::as_str);
    if args.iter().take_while(|a| *a != "--").any(|a| a == "--help") {
        return None;
    }
    let control = || Some(GuiDelegation::Control(raw.to_vec()));
    match verb.as_str() {
        "config" if sub == Some("check") => control(),
        "skill" | "hooks" if matches!(sub, Some("setup" | "status" | "remove")) => control(),
        "do" if is_lua_script_invocation(&args) => control(),
        _ => None,
    }
}

const VALUED: &[&str] = &[
    "--socket", "-s", "--session", "-w", "--window", "-b", "--block", "-e", "--eval", "--args", "--for", "--before",
    "--after", "--index", "-c", "--cwd", "--label", "--split", "--ratio",
];

fn positionals(arguments: &[String]) -> Vec<String> {
    let mut positional = Vec::new();
    let mut skip = false;
    for token in arguments.iter().skip(1) {
        if token == "--" {
            break;
        }
        if skip {
            skip = false;
            continue;
        }
        if VALUED.contains(&token.as_str()) {
            skip = true;
            continue;
        }
        if !token.starts_with('-') || token == "-" {
            positional.push(token.clone());
        }
    }
    positional
}

fn has_eval(arguments: &[String]) -> bool {
    arguments.iter().skip(1).any(|a| a == "-e" || a == "--eval" || a.starts_with("--eval="))
}

fn is_lua_script_invocation(arguments: &[String]) -> bool {
    if arguments.first().map(String::as_str) != Some("do") {
        return false;
    }
    let positional = positionals(arguments);
    has_eval(arguments) || positional.first().map(|p| p == "-" || is_script_path(p)).unwrap_or(false)
}

fn resolve_socket(socket: Option<String>, state_dir: Option<&str>) -> Result<Option<String>> {
    if let Some(value) = socket {
        return Ok(Some(crate::client::file_path(&value)?));
    }
    if let Some(raw) = state_dir {
        let dir = crate::state_dir::resolve(raw, false)?;
        return Ok(Some(crate::state_dir::control_socket(&dir)));
    }
    Ok(None)
}

fn one_of_count(before: &Option<String>, after: &Option<String>, index: &Option<i64>) -> usize {
    before.is_some() as usize + after.is_some() as usize + index.is_some() as usize
}

/// An automation invocation, or None for single-request commands.
pub fn parse_automation(
    arguments: &[String],
    raw_socket: Option<String>,
    state_dir: Option<&str>,
    env: &Env,
    stdin: &Stdin,
) -> Result<Option<Invocation>> {
    let Some(verb) = arguments.first() else { return Ok(None) };
    let sub = arguments.get(1).map(String::as_str).unwrap_or("");
    let has_sub = arguments.len() > 1;
    let positional = positionals(arguments);
    let handled = match verb.as_str() {
        "do" => has_eval(arguments) || positional.first().map(|p| p == "-" || is_script_path(p)).unwrap_or(false),
        "events" | "wait" | "api" | "config" | "keymap" => true,
        "kill" => !positional.is_empty(),
        "send-key" => positional.len() > 1,
        "session" => has_sub && ["move", "kill", "destroy"].contains(&sub),
        "window" => has_sub && ["inspect", "focus", "move"].contains(&sub),
        "block" => has_sub && ["focus", "rename", "call", "types", "stream"].contains(&sub),
        _ => false,
    };
    if !handled {
        return Ok(None);
    }

    let mut words: Vec<String> = Vec::new();
    let mut socket = raw_socket;
    let (mut session, mut window, mut block): (Option<String>, Option<String>, Option<String>) = (None, None, None);
    let (mut before, mut after, mut index): (Option<String>, Option<String>, Option<i64>) = (None, None, None);
    let (mut json, mut all, mut quiet, mut wrap, mut fail_fast) = (false, false, false, false, false);
    let mut code: Option<String> = None;
    let mut duration_value: Option<f64> = None;
    let mut args: Option<Map<String, Value>> = None;
    let mut i = 1;
    while i < arguments.len() {
        let token = arguments[i].as_str();
        let mut value = || -> Result<String> {
            i += 1;
            arguments.get(i).cloned().ok_or_else(|| bad("An option is missing its value"))
        };
        match token {
            "--" => {
                words.extend(arguments[i + 1..].iter().cloned());
                break;
            }
            "--socket" => socket = Some(value()?),
            "-s" | "--session" => session = Some(value()?),
            "-w" | "--window" => window = Some(value()?),
            "-b" | "--block" => block = Some(value()?),
            "-e" | "--eval" => code = Some(value()?),
            "--args" => {
                let raw = value()?;
                let mut merged = args.take().unwrap_or_default();
                for (k, v) in read_args(&raw, stdin)? {
                    merged.insert(k, v);
                }
                args = Some(merged);
            }
            "--for" => duration_value = Some(duration(&value()?)?),
            "--before" => before = Some(value()?),
            "--after" => after = Some(value()?),
            "--index" => {
                let raw = value()?;
                match raw.parse::<i64>() {
                    Ok(n) if n >= 1 => index = Some(n),
                    _ => return Err(bad("--index counts from one")),
                }
            }
            "--json" => json = true,
            "--all" | "-A" => all = true,
            "-q" | "--quiet" => quiet = true,
            "--wrap" => wrap = true,
            "--fail-fast" => fail_fast = true,
            "--on" | "--off" => words.push(token.to_string()),
            _ => {
                if let Some(raw) = token.strip_prefix("--args=") {
                    let mut merged = args.take().unwrap_or_default();
                    for (k, v) in read_args(raw, stdin)? {
                        merged.insert(k, v);
                    }
                    args = Some(merged);
                } else if let Some(raw) = token.strip_prefix("--eval=") {
                    code = Some(raw.to_string());
                } else if let Some(raw) = token.strip_prefix("--for=") {
                    duration_value = Some(duration(raw)?);
                } else if token.starts_with('-') && token != "-" {
                    return Err(bad(format!("Unknown option: {token}")));
                } else {
                    words.push(token.to_string());
                }
            }
        }
        i += 1;
    }

    let socket = resolve_socket(socket, state_dir)?;
    let inherit = socket.is_none() || socket.as_ref() == env.get(SOCKET_ENV);
    let pane = if inherit { env.get(PANE_ENV).map(|p| prefixed(p, "block")) } else { None };
    let session = session.map(|s| prefixed(&s, "session"));
    let window = window.map(|w| prefixed(&w, "window"));
    let block = block.map(|b| prefixed(&b, "block"));

    let make = |automation: Automation, json: bool| -> Invocation {
        let mut inv = Invocation::new(Request::op("whoami"), socket.clone(), json);
        inv.automation = Some(automation);
        inv
    };
    let session_args = |extra: Map<String, Value>| -> Map<String, Value> {
        let mut result = extra;
        if let Some(s) = &session {
            result.insert("session_id".into(), Value::from(s.clone()));
        } else if let Some(b) = &block {
            result.insert("block_id".into(), Value::from(b.clone()));
        } else if let Some(p) = &pane {
            result.insert("block_id".into(), Value::from(p.clone()));
        }
        result
    };

    let inv = match verb.as_str() {
        "do" => {
            let mut pairs = words.clone();
            let source = if let Some(code) = code {
                Source::Inline(code)
            } else {
                let Some(first) = words.first() else {
                    return Err(bad("Use fugue do (ACTION | SCRIPT | -e CODE | -) [KEY=VALUE...]"));
                };
                pairs = words[1..].to_vec();
                if first == "-" { Source::Stdin } else { Source::File(first.clone()) }
            };
            let mut merged = args.unwrap_or_default();
            for pair in pairs {
                match pair.find('=') {
                    Some(eq) if eq > 0 => {
                        merged.insert(pair[..eq].to_string(), script_value(&pair[eq + 1..]));
                    }
                    _ => return Err(bad("Script arguments must be KEY=VALUE or --args JSON")),
                }
            }
            let spec = ScriptSpec {
                source,
                args: merged,
                all,
                duration: duration_value,
                fail_fast,
                indent: json,
                session: session.clone(),
                block: block.clone().or(if session.is_none() { pane.clone() } else { None }),
            };
            make(Automation::Script(spec), json)
        }
        "events" => {
            if !words.is_empty() {
                return Err(bad("Use fugue events [-s SESSION | --all] [--json]"));
            }
            if all && session.is_some() {
                return Err(bad("Choose -s or --all"));
            }
            make(Automation::Events { session, all }, json)
        }
        "wait" => {
            if words.len() != 1 {
                return Err(bad("Use fugue wait TARGET [--for DURATION] [--json]"));
            }
            make(Automation::Wait { target: words[0].clone(), session, duration: duration_value }, json)
        }
        "api" => match sub {
            "call" if has_sub => {
                if words.len() != 2 && words.len() != 3 {
                    return Err(bad("Use fugue api call METHOD [ARGS]"));
                }
                let mut call_args = if words.len() == 3 { read_args(&words[2], stdin)? } else { Map::new() };
                if let Some(s) = &session {
                    if !call_args.contains_key("session_id") {
                        call_args.insert("session_id".into(), Value::from(s.clone()));
                    }
                }
                make(Automation::Api { method: words[1].clone(), args: call_args, output: Output::Json }, json)
            }
            "list" if has_sub => make(Automation::ApiList { quiet }, json),
            "describe" if has_sub => {
                if words.len() != 2 {
                    return Err(bad("Use fugue api describe METHOD"));
                }
                make(Automation::ApiDescribe(words[1].clone()), json)
            }
            _ => return Err(bad("Use fugue api call|list|describe")),
        },
        "config" => match sub {
            "check" if has_sub => {
                if words.len() > 2 {
                    return Err(bad("Use fugue config check [PATH]"));
                }
                make(Automation::ConfigCheck(words.get(1).cloned()), json)
            }
            "reload" if has_sub => {
                if words.len() != 1 {
                    return Err(bad("Use fugue config reload [--json]"));
                }
                make(Automation::Api { method: "server.config_reload".into(), args: Map::new(), output: Output::ConfigReload }, json)
            }
            _ => return Err(bad("Use fugue config check [PATH] or fugue config reload")),
        },
        "keymap" => {
            if !words.is_empty() {
                return Err(bad("Use fugue keymap [--json]"));
            }
            make(Automation::Api { method: "client.keymap".into(), args: Map::new(), output: Output::Keymap }, json)
        }
        "kill" => {
            let mut inv = make(Automation::Requests(vec![]), json);
            inv.sessions = words.iter().map(|w| prefixed(w, "session")).collect();
            inv
        }
        "send-key" => {
            let target = block.clone().or(if session.is_none() && window.is_none() { pane.clone() } else { None });
            let mut requests = Vec::new();
            for w in &words {
                let r = Request {
                    op: "send-key".into(),
                    block: target.clone(),
                    session: session.clone(),
                    window: window.clone(),
                    text: Some(w.clone()),
                    ..Default::default()
                };
                requests.push(r);
            }
            for r in &requests {
                r.validate()?;
            }
            make(Automation::Requests(requests), json)
        }
        "session" => match sub {
            "move" => {
                if words.len() > 2 {
                    return Err(bad("Use fugue session move [SESSION] (--before S | --after S | --index N)"));
                }
                if one_of_count(&before, &after, &index) != 1 {
                    return Err(bad("Pass exactly one of --before, --after or --index"));
                }
                let target = if words.len() == 2 {
                    Some(prefixed(&words[1], "session"))
                } else {
                    session.clone().or_else(|| env.get(SESSION_ENV).map(|s| prefixed(s, "session")))
                };
                make(
                    Automation::SessionMove {
                        session: target,
                        before: before.map(|b| prefixed(&b, "session")),
                        after: after.map(|a| prefixed(&a, "session")),
                        index,
                    },
                    json,
                )
            }
            _ => {
                if words.len() < 2 {
                    return Err(bad("Use fugue session kill SESSION..."));
                }
                let mut inv = make(Automation::Requests(vec![]), json);
                inv.sessions = words[1..].iter().map(|w| prefixed(w, "session")).collect();
                inv
            }
        },
        "window" => match sub {
            "inspect" => {
                if words.len() > 2 {
                    return Err(bad("Use fugue window inspect [WINDOW]"));
                }
                let w = if words.len() == 2 { Some(prefixed(&words[1], "window")) } else { window };
                make(Automation::WindowInspect { window: w, session }, json)
            }
            "focus" => {
                if words.len() > 2 {
                    return Err(bad("Use fugue window focus [WINDOW|next|prev]"));
                }
                let target = if words.len() == 2 { Some(words[1].clone()) } else { window.clone() };
                match target.as_deref() {
                    Some(t @ ("next" | "prev" | "previous")) => {
                        let mut call_args = session_args(Map::new());
                        if wrap {
                            call_args.insert("wrap".into(), Value::Bool(true));
                        }
                        let method = if t == "next" { "session.focus_next_window" } else { "session.focus_previous_window" };
                        make(Automation::Api { method: method.into(), args: call_args, output: Output::Quiet }, json)
                    }
                    Some(t) => {
                        let mut extra = Map::new();
                        extra.insert("window_id".into(), Value::from(prefixed(t, "window")));
                        make(Automation::Api { method: "session.focus_window".into(), args: session_args(extra), output: Output::Quiet }, json)
                    }
                    None => {
                        let mut inv = make(Automation::WindowInspect { window: None, session }, false);
                        inv.focus_window = true;
                        inv
                    }
                }
            }
            "move" => {
                if words.len() > 2 {
                    return Err(bad("Use fugue window move [WINDOW] (--before W | --after W | --index N)"));
                }
                if one_of_count(&before, &after, &index) != 1 {
                    return Err(bad("Pass exactly one of --before, --after or --index"));
                }
                make(
                    Automation::WindowMove {
                        window: if words.len() == 2 { Some(prefixed(&words[1], "window")) } else { window },
                        session,
                        before: before.map(|b| prefixed(&b, "window")),
                        after: after.map(|a| prefixed(&a, "window")),
                        index,
                    },
                    json,
                )
            }
            _ => return Ok(None),
        },
        "block" => match sub {
            "focus" => {
                if words.len() > 2 {
                    return Err(bad("Use fugue block focus [BLOCK]"));
                }
                let target = if words.len() == 2 { Some(prefixed(&words[1], "block")) } else { block.clone().or(pane.clone()) };
                let Some(target) = target else { return Err(bad("Pass a block")) };
                let mut a = Map::new();
                a.insert("block_id".into(), Value::from(target));
                make(Automation::Api { method: "session.focus_block".into(), args: a, output: Output::Quiet }, json)
            }
            "rename" => {
                if words.len() != 2 && words.len() != 3 {
                    return Err(bad("Use fugue block rename [BLOCK] LABEL"));
                }
                let new_label = words.last().cloned().unwrap_or_default();
                let target = if words.len() == 3 { Some(prefixed(&words[1], "block")) } else { block.clone().or(pane.clone()) };
                let Some(target) = target else { return Err(bad("Pass a block")) };
                let mut a = Map::new();
                a.insert("block_id".into(), Value::from(target));
                a.insert("label".into(), Value::from(new_label));
                make(Automation::Api { method: "session.set_block_label".into(), args: a, output: Output::Quiet }, json)
            }
            "call" => {
                if words.len() != 2 && words.len() != 3 {
                    return Err(bad("Use fugue block call METHOD [ARGS]"));
                }
                let Some(target) = block.clone().or(pane.clone()) else {
                    return Err(bad("Pass --block BLOCK"));
                };
                let mut call_args = if words.len() == 3 { read_args(&words[2], stdin)? } else { Map::new() };
                call_args.insert("block_id".into(), Value::from(target));
                let method = if words[1].contains('.') { words[1].clone() } else { format!("{TERMINAL_CREATOR}.{}", words[1]) };
                make(Automation::Api { method, args: call_args, output: Output::Json }, json)
            }
            "types" => make(Automation::BlockTypes, json),
            _ => return Err(bad("Fugue can't stream raw block data; use fugue events -s SESSION --json or fugue capture")),
        },
        _ => return Ok(None),
    };
    Ok(Some(inv))
}

/// `fugue --json ls`, `fugue -b BLOCK capture`: options before the command, which the fugue-server
/// edition of the CLI accepted, move after it (and after a subcommand word). The Swift CLI took
/// the first word as the command and refused these.
pub fn hoist_leading_flags(args: Vec<String>) -> Vec<String> {
    const VALUELESS: &[&str] = &["--json", "--trim", "--enter"];
    const VALUED: &[&str] = &["-b", "--block", "-s", "--session", "-w", "--window", "--socket"];
    let mut lead: Vec<String> = Vec::new();
    let mut i = 0;
    while i < args.len() {
        if VALUELESS.contains(&args[i].as_str()) {
            lead.push(args[i].clone());
            i += 1;
        } else if VALUED.contains(&args[i].as_str()) && i + 1 < args.len() {
            lead.extend(args[i..i + 2].iter().cloned());
            i += 2;
        } else {
            break;
        }
    }
    if lead.is_empty() || i >= args.len() || args[i].starts_with('-') {
        return args;
    }
    let mut out = vec![args[i].clone()];
    let mut j = i + 1;
    let has_sub = ["window", "block", "session", "api", "config", "feishu", "web"].contains(&args[i].as_str());
    if has_sub && j < args.len() && !args[j].starts_with('-') {
        out.push(args[j].clone());
        j += 1;
    }
    out.extend(lead);
    out.extend(args[j..].iter().cloned());
    out
}

/// Parses a command line (without `--host`) into an invocation.
pub fn parse(raw: &[String], env: &Env, stdin: &Stdin) -> Result<Invocation> {
    let (state_dir_flag, parsed) = crate::state_dir::extract_flag(raw)?;
    let mut arguments = hoist_leading_flags(parsed);
    if arguments.first().map(String::as_str) == Some("block")
        && arguments.len() > 1
        && ["send", "send-key", "capture", "zoom", "move", "swap"].contains(&arguments[1].as_str())
    {
        arguments.remove(0);
        if arguments[0] == "zoom" && arguments.len() > 1 && !arguments[1].starts_with('-') {
            arguments.insert(1, "--block".into());
        }
    }
    if arguments.first().map(String::as_str) == Some("session")
        && arguments.len() > 1
        && (arguments[1] == "ls" || arguments[1] == "list")
    {
        arguments.remove(0);
    }
    let mut socket_flag = None;
    if let Some(index) = arguments.iter().position(|a| a == "--socket") {
        if index + 1 < arguments.len() && !arguments[..index].iter().any(|a| a == "--") {
            socket_flag = Some(arguments[index + 1].clone());
        }
    }
    if let Some(inv) = parse_automation(&arguments, socket_flag.clone(), state_dir_flag.as_deref(), env, stdin)? {
        return Ok(inv);
    }
    let Some(raw_verb) = arguments.first() else { return Err(bad(HELP)) };
    let verb = if raw_verb == "--version" || raw_verb == "-V" { "version".to_string() } else { raw_verb.clone() };
    if verb == "feishu" {
        return parse_feishu_command(&arguments, socket_flag, state_dir_flag.as_deref(), env, stdin);
    }

    let mut rename_label: Option<String> = None;
    let mut words: Vec<String> = Vec::new();
    let mut command: Option<Vec<String>> = None;
    let (mut socket, mut session, mut window, mut block, mut target): (Option<String>, Option<String>, Option<String>, Option<String>, Option<String>) =
        (None, None, None, None, None);
    let (mut cwd, mut label, mut direction): (Option<String>, Option<String>, Option<String>) = (None, None, None);
    let (mut ratio, mut amount, mut tab_index): (Option<i64>, Option<f64>, Option<i64>) = (None, None, None);
    let (mut enabled, mut focus): (Option<bool>, Option<bool>) = (None, None);
    let mut action_name: Option<String> = None;
    let mut action_args: Option<Map<String, Value>> = None;
    let (mut json, mut trim, mut enter) = (false, false, false);
    let mut feishu_chat: Option<String> = None;
    let mut no_feishu_route = false;
    let mut index = 1;
    while index < arguments.len() {
        let token = arguments[index].clone();
        let mut value = || -> Result<String> {
            index += 1;
            arguments.get(index).cloned().ok_or_else(|| bad("An option is missing its value"))
        };
        match token.as_str() {
            "--" => {
                let rest = arguments[index + 1..].to_vec();
                if ["run", "new", "split"].contains(&verb.as_str()) || (verb == "window" && words.first().map(String::as_str) == Some("new")) {
                    command = Some(rest);
                } else {
                    words.extend(rest);
                }
                break;
            }
            "--socket" => socket = Some(value()?),
            "-s" | "--session" => session = Some(value()?),
            "-w" | "--window" => window = Some(value()?),
            "-b" | "--block" => block = Some(value()?),
            "-c" | "--cwd" => cwd = Some(value()?),
            "--label" => label = Some(value()?),
            "--feishu-chat" => {
                if feishu_chat.is_some() {
                    return Err(bad("Specify --feishu-chat once"));
                }
                let raw = value()?.trim().to_string();
                if raw.is_empty() {
                    return Err(bad("--feishu-chat needs a group chat ID (oc_...)"));
                }
                feishu_chat = Some(raw);
            }
            "--no-feishu-route" => no_feishu_route = true,
            "--split" => direction = Some(value()?),
            "--ratio" => {
                let raw = value()?;
                match raw.parse::<i64>() {
                    Ok(n) if (1..=99).contains(&n) => ratio = Some(n),
                    _ => return Err(bad("Ratio must be an integer between 1 and 99")),
                }
            }
            "--no-focus" => focus = Some(false),
            "--args" => {
                let raw = value()?;
                let decoded = read_args(&raw, stdin).map_err(|_| bad("--args must be a JSON object, @FILE or -"))?;
                let mut merged = action_args.take().unwrap_or_default();
                for (k, v) in decoded {
                    merged.insert(k, v);
                }
                action_args = Some(merged);
            }
            "--json" => json = true,
            "--trim" => trim = true,
            "--enter" => enter = true,
            "--on" => {
                if enabled.is_some() {
                    return Err(bad("Choose --on or --off"));
                }
                enabled = Some(true);
            }
            "--off" => {
                if enabled.is_some() {
                    return Err(bad("Choose --on or --off"));
                }
                enabled = Some(false);
            }
            _ => {
                if let Some(flag) = parse_flag_bool(&token, "--focus")? {
                    focus = Some(flag);
                } else if token == "-1" && verb == "focus" {
                    words.push(token);
                } else {
                    if token.starts_with('-') && token != "-" {
                        return Err(bad(format!("Unknown option: {token}")));
                    }
                    words.push(token);
                }
            }
        }
        index += 1;
    }

    let socket = resolve_socket(socket, state_dir_flag.as_deref())?;

    let operation: String;
    let mut listing = "sessions".to_string();
    match verb.as_str() {
        "version" => operation = "version".into(),
        "ls" | "list" => operation = "list".into(),
        "window" => {
            let Some(sub) = words.first().cloned() else { return Err(bad("Use fugue window ls|new|rename|close")) };
            match sub.as_str() {
                "ls" | "list" => {
                    if words.len() != 1 {
                        return Err(bad("Use fugue window ls"));
                    }
                    operation = "list".into();
                    listing = "windows".into();
                    words.clear();
                }
                "new" => {
                    if words.len() > 2 {
                        return Err(bad("Use fugue window new [LABEL] [--feishu-chat CHAT_ID | --no-feishu-route] [-- COMMAND...]"));
                    }
                    if words.len() == 2 {
                        if label.is_some() {
                            return Err(bad("Specify window label once"));
                        }
                        label = Some(words[1].clone());
                    }
                    operation = "new".into();
                    words.clear();
                }
                "rename" => {
                    if words.len() != 2 && words.len() != 3 {
                        return Err(bad("Use fugue window rename [ID] LABEL"));
                    }
                    operation = "window-rename".into();
                    rename_label = words.last().cloned();
                    if words.len() == 3 {
                        if window.is_some() || block.is_some() {
                            return Err(bad("Choose one window target"));
                        }
                        window = Some(words[1].clone());
                    }
                    words.clear();
                }
                "close" => {
                    if words.len() != 1 && words.len() != 2 {
                        return Err(bad("Use fugue window close [ID]"));
                    }
                    operation = "window-close".into();
                    if words.len() == 2 {
                        if window.is_some() || block.is_some() {
                            return Err(bad("Choose one window target"));
                        }
                        window = Some(words[1].clone());
                    }
                    words.clear();
                }
                _ => return Err(bad("Use fugue window ls|new|rename|close")),
            }
        }
        "block" => {
            let Some(sub) = words.first().cloned() else { return Err(bad("Use fugue block ls|inspect|close")) };
            match sub.as_str() {
                "ls" | "list" => {
                    if words.len() != 1 {
                        return Err(bad("Use fugue block ls"));
                    }
                    operation = "list".into();
                    listing = "blocks".into();
                    words.clear();
                }
                "inspect" => {
                    if words.len() != 1 && words.len() != 2 {
                        return Err(bad("Use fugue block inspect [ID]"));
                    }
                    operation = "block-inspect".into();
                    if words.len() == 2 {
                        if block.is_some() {
                            return Err(bad("Choose one block target"));
                        }
                        block = Some(words[1].clone());
                    }
                    words.clear();
                }
                "close" | "kill" => {
                    if words.len() != 1 && words.len() != 2 {
                        return Err(bad("Use fugue block close [ID]"));
                    }
                    operation = "kill".into();
                    if words.len() == 2 {
                        if block.is_some() {
                            return Err(bad("Choose one block target"));
                        }
                        block = Some(words[1].clone());
                    }
                    words.clear();
                }
                _ => return Err(bad("Use fugue block ls|inspect|close")),
            }
        }
        "session" => {
            if words.len() == 2 && words[0] == "inspect" && session.is_none() {
                operation = "inspect".into();
                session = Some(words[1].clone());
            } else if words.first().map(String::as_str) == Some("rename") && (words.len() == 2 || words.len() == 3) {
                operation = "rename".into();
                rename_label = words.last().cloned();
                if words.len() == 3 {
                    if session.is_some() || window.is_some() || block.is_some() {
                        return Err(bad("Choose one session target"));
                    }
                    session = Some(words[1].clone());
                }
            } else {
                return Err(bad("Use fugue session inspect ID or session rename [ID] LABEL"));
            }
            words.clear();
        }
        "run" => {
            if command.as_ref().map(|c| c.is_empty()).unwrap_or(true) {
                return Err(bad("Use fugue run -- EXECUTABLE ARGUMENT..."));
            }
            operation = "new".into();
        }
        "new" => operation = "new".into(),
        "split" => {
            operation = "split".into();
            if words.len() == 1 {
                if direction.is_some() {
                    return Err(bad("Specify split direction once"));
                }
                direction = Some(words.remove(0));
            }
        }
        "move" => {
            words = words
                .into_iter()
                .map(|w| match w.as_str() {
                    "above" => "up".to_string(),
                    "below" => "down".to_string(),
                    _ => w,
                })
                .collect();
            if words.len() == 2 && block.is_none() {
                if let Some(pane) = env.get(PANE_ENV) {
                    if socket.is_none() || socket.as_ref() == env.get(SOCKET_ENV) {
                        words.insert(0, pane.clone());
                    }
                }
            }
            if words.len() != 3 || block.is_some() {
                return Err(bad("Use fugue move [BLOCK] DIRECTION ANCHOR"));
            }
            operation = "move".into();
            block = Some(words[0].clone());
            direction = Some(words[1].clone());
            target = Some(words[2].clone());
            words.clear();
        }
        "swap" => {
            if words.len() != 2 || block.is_some() {
                return Err(bad("Use fugue swap BLOCK_A BLOCK_B"));
            }
            operation = "swap".into();
            block = Some(words[0].clone());
            target = Some(words[1].clone());
            words.clear();
        }
        "resize" => {
            operation = "resize".into();
            let number = |s: &str| -> Result<f64> {
                match swift_double(s) {
                    Some(n) if n.is_finite() => Ok(n),
                    _ => Err(bad("Resize amount must be a number")),
                }
            };
            match words.len() {
                1 => direction = Some(words.remove(0)),
                2 => {
                    if crate::request::DIRECTIONS.contains(&words[0].as_str()) {
                        direction = Some(words[0].clone());
                        amount = Some(number(&words[1])?);
                    } else {
                        if block.is_some() {
                            return Err(bad("Choose one block target"));
                        }
                        block = Some(words[0].clone());
                        direction = Some(words[1].clone());
                    }
                    words.clear();
                }
                3 => {
                    if block.is_some() {
                        return Err(bad("Choose one block target"));
                    }
                    block = Some(words[0].clone());
                    direction = Some(words[1].clone());
                    amount = Some(number(&words[2])?);
                    words.clear();
                }
                _ => return Err(bad("Use fugue resize [BLOCK] DIRECTION [AMOUNT]")),
            }
        }
        "focus" => {
            operation = "focus".into();
            if words.len() == 1 {
                let raw = words.remove(0);
                let one = |a: &Option<String>, b: &Option<String>| -> Result<()> {
                    if a.is_some() || b.is_some() {
                        Err(bad("Choose one focus target"))
                    } else {
                        Ok(())
                    }
                };
                if raw.starts_with("window:") {
                    one(&window, &block)?;
                    window = Some(raw);
                } else if raw.starts_with("block:") {
                    one(&block, &window)?;
                    block = Some(raw);
                } else if let Some(idx) = raw.parse::<i64>().ok().filter(|i| *i == -1 || (1..=999).contains(i)) {
                    one(&block, &window)?;
                    tab_index = Some(idx);
                } else {
                    one(&block, &window)?;
                    block = Some(raw);
                }
            }
        }
        "actions" => operation = "actions".into(),
        "do" => {
            let Some(first) = words.first().filter(|f| !f.is_empty()).cloned() else {
                return Err(bad("Use fugue do ACTION [KEY=VALUE...] [--args JSON]"));
            };
            operation = "do".into();
            action_name = Some(first);
            let had_args = action_args.is_some();
            let mut merged = action_args.take().unwrap_or_default();
            for pair in &words[1..] {
                match pair.find('=') {
                    Some(eq) if eq > 0 => {
                        merged.insert(pair[..eq].to_string(), parse_assignment_value(&pair[eq + 1..]));
                    }
                    _ => return Err(bad("Arguments to fugue do must be KEY=VALUE or --args JSON")),
                }
            }
            if !merged.is_empty() || had_args {
                action_args = Some(merged);
            }
            words.clear();
        }
        "web" => {
            operation = "web".into();
            if let Some(sub) = words.first() {
                let lower = sub.to_lowercase();
                if words.len() != 1 || !["url", "qr", "status", "rotate", "on", "off"].contains(&lower.as_str()) {
                    return Err(bad("Use fugue web [url|qr|status|rotate|on|off] [-b BLOCK] [--json]"));
                }
                action_name = Some(lower);
                words.clear();
            } else {
                action_name = Some("url".into());
            }
        }
        "whoami" | "capture" | "send" | "send-key" | "zoom" | "kill" => operation = verb.clone(),
        _ => return Err(bad(format!("Unknown command: {verb}\n{HELP}"))),
    }

    let skip_inherited_pane =
        ["list", "inspect", "version", "actions", "move", "swap", "web"].contains(&operation.as_str()) || tab_index.is_some();
    if !skip_inherited_pane
        && block.is_none()
        && session.is_none()
        && window.is_none()
        && (socket.is_none() || socket.as_ref() == env.get(SOCKET_ENV))
    {
        block = env.get(PANE_ENV).cloned();
    }

    let text: Option<String>;
    if operation == "rename" || operation == "window-rename" {
        text = rename_label;
    } else if operation == "send" || operation == "send-key" {
        if operation == "send" && words.is_empty() {
            if let Some(data) = stdin.read_if_piped() {
                words = vec![String::from_utf8_lossy(&data).into_owned()];
            }
        }
        if words.len() != 1 {
            return Err(bad("Pass exactly one text/key argument, quoted when it contains spaces"));
        }
        // The Swift CLI appended "\r" to the text in the same write; agents with paste detection
        // (Cursor CLI and others) take text and Return in one write as a paste and never submit
        // it, so Return is sent as its own key afterwards.
        text = Some(words[0].clone());
    } else {
        if !words.is_empty() {
            return Err(bad("Unexpected positional arguments"));
        }
        text = None;
    }

    let op = operation.as_str();
    let applies = (!enter || op == "send")
        && (!trim || op == "capture")
        && (enabled.is_none() || op == "zoom")
        && (direction.is_none() || ["split", "move", "resize"].contains(&op))
        && (cwd.is_none() || ["new", "split"].contains(&op))
        && (label.is_none() || op == "new")
        && (ratio.is_none() || ["split", "move"].contains(&op))
        && (focus.is_none() || ["new", "split", "move"].contains(&op))
        && (action_args.is_none() || op == "do")
        && (feishu_chat.is_none() || op == "new")
        && (!no_feishu_route || op == "new");
    if !applies {
        return Err(bad("An option does not apply to this command"));
    }
    if feishu_chat.is_some() && no_feishu_route {
        return Err(bad("Choose either --feishu-chat or --no-feishu-route"));
    }
    if let Some(chat) = feishu_chat {
        action_args = Some(Map::from_iter([(crate::request::NEW_FEISHU_CHAT_ARGUMENT.to_string(), Value::from(chat))]));
    } else if no_feishu_route {
        action_args = Some(Map::from_iter([(crate::request::NEW_NO_FEISHU_ROUTE_ARGUMENT.to_string(), Value::Bool(true))]));
    }

    let request = Request {
        op: operation.clone(),
        block,
        target,
        session,
        window,
        index: tab_index,
        text,
        label,
        command,
        cwd,
        direction,
        ratio,
        amount,
        enabled,
        focus,
        action: action_name,
        args: action_args,
        method: None,
        scope: None,
    };
    request.validate()?;
    let mut inv = Invocation::new(request, socket, json);
    inv.trim = trim;
    inv.enter = enter && operation == "send";
    inv.listing = listing;
    Ok(inv)
}

// MARK: - Feishu

const MAX_SCHEDULE_PROMPT_BYTES: usize = 256 * 1024;
const MAX_SCHEDULE_PRECONDITION_BYTES: usize = 64 * 1024;
const MAX_FEISHU_CONTENT_FILE_BYTES: usize = 256 * 1024;

fn split_inline(token: &str) -> (String, Option<String>) {
    if token.starts_with("--") {
        if let Some(eq) = token.find('=') {
            return (token[..eq].to_string(), Some(token[eq + 1..].to_string()));
        }
    }
    (token.to_string(), None)
}

fn parse_feishu_command(arguments: &[String], raw_socket: Option<String>, state_dir: Option<&str>, env: &Env, stdin: &Stdin) -> Result<Invocation> {
    if let Some(first_sub) = arguments.get(1).map(|s| s.to_lowercase()) {
        if first_sub == "schedule" || first_sub == "schedules" {
            return parse_feishu_schedule(&arguments[1..], raw_socket, state_dir);
        }
        if first_sub == "auth" {
            return parse_feishu_auth(arguments, raw_socket, state_dir);
        }
    }
    let scoped = arguments.get(1).is_some_and(|s| s.eq_ignore_ascii_case("trigger-reply"));
    if scoped && arguments.iter().take_while(|s| s.as_str() != "--").any(|s|
        matches!(split_inline(s).0.as_str(), "--chat" | "--open-id" | "--reply-to" | "--as-user" | "-b" | "--block"))
    {
        return Err(bad("trigger-reply cannot change its destination or terminal."));
    }
    let (mut trigger_id, mut progress) = (None, None);
    let (mut personal, mut post, mut thread, mut dry, mut wait, mut force) = (false,false,false,false,false,false);
    let mut timeout = None;
    let (mut dm, mut import) = (false, false);
    let (mut query, mut limit) = (None, None);
    let mut target_flags = 0;
    let mut card = false;
    let mut socket = raw_socket;
    let mut block: Option<String> = None;
    let mut json = false;
    let (mut title, mut mode, mut chat_id, mut open_id, mut reply_to): (Option<String>, Option<String>, Option<String>, Option<String>, Option<String>) =
        (None, None, None, None, None);
    let (mut top_level, mut no_quote, mut clear_route) = (false, false, false);
    let mut content_file: Option<String> = None;
    let (mut mentions, mut images, mut files): (Vec<String>, Vec<String>, Vec<String>) = (vec![], vec![], vec![]);
    let mut words: Vec<String> = Vec::new();
    let mut i = 1;
    while i < arguments.len() {
        let token = arguments[i].clone();
        if token == "--" {
            words.extend(arguments[i + 1..].iter().cloned());
            break;
        }
        let (flag, inline) = split_inline(&token);
        let mut value = |inline: Option<String>| -> Result<String> {
            if let Some(v) = inline {
                return Ok(v);
            }
            i += 1;
            arguments.get(i).cloned().ok_or_else(|| bad("An option is missing its value"))
        };
        let no_value = |inline: &Option<String>, name: &str| -> Result<()> {
            if inline.is_some() {
                Err(bad(format!("{name} does not take a value")))
            } else {
                Ok(())
            }
        };
        if scoped && flag.starts_with('-') && !matches!(flag.as_str(),
            "-" | "--json" | "--trigger-id" | "--content-file" | "--title" | "--post" | "--progress" | "--final") {
            return Err(bad("trigger-reply only accepts message content and trigger options."));
        }
        if matches!(flag.as_str(), "--chat" | "--open-id" | "--reply-to") { target_flags += 1; }
        match flag.as_str() {
            "--trigger-id" if scoped && trigger_id.is_none() => {
                let id = value(inline)?;
                if id.trim().is_empty() || id.starts_with('-') { return Err(bad("Provide a trigger ID.")); }
                trigger_id = Some(id);
            }
            "--progress" | "--final" if scoped && progress.is_none() => {
                no_value(&inline, &flag)?;
                progress = Some(flag == "--progress");
            }
            "--query" => query = Some(value(inline)?),
            "--limit" => limit = Some(value(inline)?.parse::<u64>().ok().filter(|n| (1..=100).contains(n))
                .ok_or_else(|| bad("--limit needs a number from 1 to 100"))?),
            "--dm" | "--import-stdin" => {
                no_value(&inline, &flag)?;
                if flag == "--dm" { dm = true; } else { import = true; }
            }
            "--as-user" | "--post" | "--reply-in-thread" | "--dry-run" | "--wait" | "--force" => {
                no_value(&inline, &flag)?;
                match flag.as_str() {
                    "--as-user" => personal = true,
                    "--post" => post = true,
                    "--reply-in-thread" => thread = true,
                    "--dry-run" => dry = true,
                    "--wait" => wait = true,
                    _ => force = true,
                }
            }
            "--timeout" => {
                timeout = Some(value(inline)?.parse::<u64>().ok().filter(|s| (1..=600).contains(s))
                    .ok_or_else(|| bad("--timeout needs 1 to 600 seconds"))?);
            }
            "--socket" => socket = Some(value(inline)?),
            "-b" | "--block" => block = Some(value(inline)?),
            "--json" => {
                no_value(&inline, "--json")?;
                json = true;
            }
            "--title" => title = Some(value(inline)?),
            "--card" => {
                no_value(&inline, "--card")?;
                card = true;
                mode = Some("card".into());
            }
            "--text" => {
                no_value(&inline, "--text")?;
                mode = Some("text".into());
            }
            "--chat" => chat_id = Some(value(inline)?),
            "--open-id" => open_id = Some(value(inline)?),
            "--reply-to" => reply_to = Some(value(inline)?),
            "--top-level" => {
                no_value(&inline, "--top-level")?;
                top_level = true;
            }
            "--no-quote" => {
                no_value(&inline, "--no-quote")?;
                no_quote = true;
            }
            "--clear" => {
                no_value(&inline, "--clear")?;
                clear_route = true;
            }
            "--content-file" => {
                if content_file.is_some() {
                    return Err(bad("--content-file may only be specified once"));
                }
                content_file = Some(value(inline)?);
            }
            "--mention" => mentions.push(value(inline)?),
            "--image" => images.push(resolve_relative_path(&value(inline)?)),
            "--file" => files.push(resolve_relative_path(&value(inline)?)),
            _ => {
                if token.starts_with('-') && token != "-" {
                    return Err(bad(format!("Unknown feishu option: {token}")));
                }
                words.push(token);
            }
        }
        i += 1;
    }
    let socket = resolve_socket(socket, state_dir)?;
    if block.is_none() && (socket.is_none() || socket.as_ref() == env.get(SOCKET_ENV)) {
        block = env.get(PANE_ENV).cloned();
    }
    let mut sub = words.first().cloned().unwrap_or_else(|| "status".into()).to_lowercase();
    let rest: Vec<String> = words.iter().skip(1).cloned().collect();
    if !scoped && !["status", "chats", "send", "title", "route", "user-send"].contains(&sub.as_str()) {
        return Err(bad("Use fugue feishu status|chats|send|title|route|auth|schedule [OPTIONS]"));
    }
    if clear_route && sub != "route" {
        return Err(bad("--clear is only valid with fugue feishu route"));
    }
    let has_send_only = title.is_some()
        || mode.is_some()
        || chat_id.is_some()
        || open_id.is_some()
        || reply_to.is_some()
        || top_level
        || no_quote
        || content_file.is_some()
        || !mentions.is_empty()
        || !images.is_empty()
        || !files.is_empty();
    let mut payload = Map::new();
    if !personal && arguments.iter().take_while(|s| s.as_str() != "--").any(|s| s == "--as-user") {
        return Err(bad("--as-user cannot be an option value. Use -- before literal message text."));
    }
    if (dm || import) && (sub != "user-send" || rest != ["auth","login"] || dm && import) {
        return Err(bad("Use --dm or --import-stdin only with user-send auth login."));
    }
    if (query.is_some() || limit.is_some()) && (sub != "user-send" || rest != ["targets"]) {
        return Err(bad("Use --query and --limit only with user-send targets."));
    }
    if (!personal && !scoped && (post || thread || dry))
        || (personal && sub != "send")
        || (dry && wait)
        || (timeout.is_some() && !wait)
        || (sub != "user-send" && (force || wait && !personal))
    {
        return Err(bad("Use --as-user with send, --wait with send or status, and --timeout only with --wait."));
    }
    if wait {
        payload.insert("wait".into(), true.into());
        payload.insert("timeout".into(), timeout.unwrap_or(300).into());
    }
    // An explicit block selects the target pane, never the origin of the request.
    if !scoped && matches!(sub.as_str(), "send" | "route" | "user-send") {
        if let Some(origin) = env.get(PANE_ENV).filter(|s| !s.is_empty() && block.as_ref() != Some(s)) {
            payload.insert("origin_block".into(), origin.clone().into());
        }
    }
    if sub == "user-send" {
        if has_send_only {
            return Err(bad("Send options require feishu send --as-user."));
        }
        let mut action = match rest.as_slice() {
            [op] if op == "targets" => {
                if let Some(text) = query { payload.insert("query".into(), text.into()); }
                if let Some(n) = limit { payload.insert("limit".into(), n.into()); }
                op.clone()
            }
            [op] if op == "ls" => op.clone(),
            [op, id] if matches!(op.as_str(), "status" | "cancel") && !id.trim().is_empty() => {
                payload.insert("ticket_id".into(), id.clone().into());
                op.clone()
            }
            [op, verb] if op == "auth" && matches!(verb.as_str(), "status" | "login" | "refresh" | "revoke") => format!("auth_{verb}"),
            _ => return Err(bad("Use user-send status ID|ls|targets|cancel ID|auth status|login|refresh|revoke.")),
        };
        if wait && action != "status" || force && action != "auth_login" {
            return Err(bad("Only status takes --wait and only auth login takes --force."));
        }
        if action == "auth_login" {
            if dm { payload.insert("deliver_dm".into(), true.into()); }
            if import {
                let data = stdin.read_if_piped().and_then(|b| String::from_utf8(b).ok())
                    .ok_or_else(|| bad("Pipe a UTF-8 credential to --import-stdin."))?;
                let credential = data.trim_end_matches(['\r','\n']);
                if credential.trim().is_empty() || credential.len() > 65536 || credential.chars().any(char::is_control) {
                    return Err(bad("Provide a single credential on standard input."));
                }
                action = "auth_import".into();
                payload.insert("credential".into(), credential.into());
            }
        }
        if force { payload.insert("force".into(), true.into()); }
        payload.insert("action".into(), action.into());
        sub = "user_send".into();
    } else if sub == "send" || scoped {
        if scoped {
            let pane = env.get(PANE_ENV).filter(|s| !s.trim().is_empty() && Some(*s) == block.as_ref());
            let token = env.get("FUGUE_TRIGGER_SESSION_TOKEN").filter(|s| !s.trim().is_empty());
            let (Some(_), Some(token)) = (pane, token) else {
                return Err(bad("Run trigger-reply in its original Fugue terminal."));
            };
            payload.insert("session_token".into(), token.clone().into());
            if let Some(id) = trigger_id { payload.insert("trigger_id".into(), id.into()); }
            payload.insert("progress".into(), progress.unwrap_or(false).into());
            mode = Some(if post || title.is_some() { "post" } else { "text" }.into());
            sub = "trigger_reply".into();
        }
        if personal {
            let valid = |id: &Option<String>, prefix: &str| {
                id.as_deref().is_some_and(|s| {
                    (6..=25).contains(&s.len()) && !s.starts_with('0') && s.bytes().all(|b| b.is_ascii_digit())
                        || s.starts_with(prefix) && s.len() > prefix.len() && s.len() <= 128
                        && s.bytes().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
                })
            };
            if target_flags != 1
                || !(valid(&chat_id, "oc_") || valid(&open_id, "ou_") || valid(&reply_to, "om_"))
                || (thread && reply_to.is_none())
            {
                return Err(bad("Use exactly one matching OpenAPI ID or numeric provider ID with --chat, --open-id or --reply-to."));
            }
            if card || top_level || no_quote || !images.is_empty() || !files.is_empty() || !mentions.is_empty()
                || post && mode.as_deref() == Some("text") {
                return Err(bad("--as-user supports only --text or --post with one explicit target."));
            }
            mode = Some(if post || title.is_some() { "post" } else { "text" }.into());
            payload.insert("as_user".into(), true.into());
            if thread { payload.insert("reply_in_thread".into(), true.into()); }
            if dry { payload.insert("dry_run".into(), true.into()); }
            // Older bot-only servers ignore unknown flags on "send". They must reject this action.
            sub = "user_send".into();
            payload.insert("action".into(), "send".into());
        }
        let mut body: String;
        if let Some(cf) = &content_file {
            if !rest.is_empty() {
                return Err(bad("--content-file and positional TEXT are mutually exclusive"));
            }
            body = read_utf8_text_file(cf, "--content-file", MAX_FEISHU_CONTENT_FILE_BYTES)?;
            if body.trim().is_empty() {
                return Err(bad(format!("--content-file '{cf}' is empty")));
            }
        } else {
            body = rest.join(" ");
            if body.is_empty() && images.is_empty() && files.is_empty() && title.is_none() {
                if let Some(data) = stdin.read_if_piped() {
                    body = String::from_utf8_lossy(&data).into_owned();
                }
            } else if body == "-" {
                body = String::from_utf8_lossy(&stdin.read()).into_owned();
            }
        }
        if personal && body.len() + title.as_ref().map_or(0, String::len) > 8_000 {
            return Err(Failure::with_details(
                "Split the message into parts of at most 8,000 UTF-8 bytes including the title.",
                serde_json::json!({"status": "error", "reason": "payload_too_large"}).as_object().cloned(),
            ));
        }
        if scoped && body.trim().is_empty() { return Err(bad("Provide reply text.")); }
        if personal && body.trim().is_empty() {
            return Err(bad("Provide personal message text within 8,000 UTF-8 bytes including the title."));
        }
        if !body.is_empty() {
            payload.insert("text".into(), Value::from(body));
        }
        if let Some(t) = title.as_ref().filter(|t| !t.is_empty()) {
            payload.insert("title".into(), Value::from(t.clone()));
        }
        if let Some(m) = &mode {
            payload.insert("mode".into(), Value::from(m.clone()));
        }
        if let Some(c) = chat_id.as_ref().filter(|c| !c.is_empty()) {
            payload.insert("chat_id".into(), Value::from(c.clone()));
        }
        if let Some(o) = open_id.as_ref().filter(|o| !o.is_empty()) {
            payload.insert("open_id".into(), Value::from(o.clone()));
        }
        if let Some(r) = reply_to.as_ref().filter(|r| !r.is_empty()) {
            payload.insert("reply_to".into(), Value::from(r.clone()));
        }
        if top_level {
            payload.insert("top_level".into(), Value::Bool(true));
        }
        if no_quote {
            payload.insert("no_quote".into(), Value::Bool(true));
        }
        if !mentions.is_empty() {
            payload.insert("mentions".into(), Value::from(mentions.clone()));
        }
        if !images.is_empty() {
            payload.insert("images".into(), Value::from(images.clone()));
        }
        if !files.is_empty() {
            payload.insert("files".into(), Value::from(files.clone()));
        }
        if !payload.contains_key("text") && !payload.contains_key("title") && images.is_empty() && files.is_empty() {
            return Err(bad("Use fugue feishu send [TEXT | --content-file PATH] [--image PATH] [--file PATH] [OPTIONS]"));
        }
    } else if sub == "route" {
        let route_chat = chat_id.as_ref().map(|c| c.trim().to_string());
        let has_other_send_options = title.is_some()
            || mode.is_some()
            || open_id.is_some()
            || reply_to.is_some()
            || top_level
            || no_quote
            || content_file.is_some()
            || !mentions.is_empty()
            || !images.is_empty()
            || !files.is_empty();
        if has_other_send_options || !rest.is_empty() {
            return Err(bad("Use fugue feishu route [--chat CHAT_ID | --clear] [-b BLOCK] [--json]"));
        }
        if route_chat.as_ref().is_some_and(|c| c.is_empty()) {
            return Err(bad("--chat needs a group chat ID (oc_...)"));
        }
        if clear_route && route_chat.is_some() {
            return Err(bad("Choose --chat or --clear, not both"));
        }
        if let Some(chat) = route_chat {
            payload.insert("chat_id".into(), Value::from(chat));
        }
        if clear_route {
            payload.insert("clear".into(), Value::Bool(true));
        }
    } else if sub == "title" {
        if has_send_only {
            return Err(bad("Send options cannot be used with fugue feishu title"));
        }
        let title_text = rest.join(" ").trim().to_string();
        if title_text.is_empty() {
            return Err(bad("Use fugue feishu title TEXT [-b BLOCK] [--json]"));
        }
        payload.insert("title".into(), Value::from(title_text));
    } else {
        if has_send_only {
            return Err(bad("Send options are only valid with fugue feishu send"));
        }
        if !rest.is_empty() {
            return Err(bad(format!("Unexpected positional arguments for fugue feishu {sub}")));
        }
    }
    let request = Request {
        op: "feishu".into(),
        block,
        action: Some(sub),
        args: (!payload.is_empty()).then_some(payload),
        ..Default::default()
    };
    request.validate()?;
    Ok(Invocation::new(request, socket, json))
}

fn parse_feishu_auth(arguments: &[String], raw_socket: Option<String>, state_dir: Option<&str>) -> Result<Invocation> {
    let mut socket = raw_socket;
    let mut json = false;
    let mut scope_parts: Vec<String> = Vec::new();
    let mut open_id: Option<String> = None;
    let mut force = false;
    let mut words: Vec<String> = Vec::new();
    let mut i = 1;
    while i < arguments.len() {
        let token = arguments[i].clone();
        let mut value = || -> Result<String> {
            i += 1;
            arguments.get(i).cloned().ok_or_else(|| bad("An option is missing its value"))
        };
        match token.as_str() {
            "--" => {
                words.extend(arguments[i + 1..].iter().cloned());
                break;
            }
            "--socket" => socket = Some(value()?),
            "--json" => json = true,
            "--scope" => scope_parts.push(value()?),
            "--open-id" => open_id = Some(value()?),
            "--force" => force = true,
            _ => {
                if token.starts_with('-') {
                    return Err(bad(format!("Unknown feishu auth option: {token}")));
                }
                words.push(token);
            }
        }
        i += 1;
    }
    let socket = resolve_socket(socket, state_dir)?;
    if words.first().map(|w| w.to_lowercase()).as_deref() != Some("auth") {
        return Err(bad("Use fugue feishu status|chats|send|title|route|auth|schedule [OPTIONS]"));
    }
    let auth_action = words.get(1).cloned().unwrap_or_else(|| "status".into()).to_lowercase();
    let rest: Vec<String> = words.iter().skip(2).cloned().collect();
    if !["status", "login", "request", "refresh", "revoke", "token", "callback"].contains(&auth_action.as_str()) {
        return Err(bad("Use fugue feishu auth status|login|request|refresh|revoke|token|callback"));
    }
    let mut args = Map::new();
    args.insert("auth_action".into(), Value::from(auth_action.clone()));
    if auth_action == "callback" {
        if rest.len() != 1 {
            return Err(bad("Use fugue feishu auth callback URL"));
        }
        args.insert("callback_url".into(), Value::from(rest[0].clone()));
    } else if auth_action == "request" || auth_action == "login" {
        scope_parts.extend(rest);
    } else if !rest.is_empty() {
        return Err(bad(format!("Unexpected positional arguments for fugue feishu auth {auth_action}")));
    }
    if !scope_parts.is_empty() {
        args.insert("scope".into(), Value::from(scope_parts.join(" ")));
    }
    if let Some(o) = open_id.filter(|o| !o.is_empty()) {
        args.insert("open_id".into(), Value::from(o));
    }
    if force {
        args.insert("force".into(), Value::Bool(true));
    }
    let request = Request { op: "feishu".into(), action: Some("auth".into()), args: Some(args), ..Default::default() };
    request.validate()?;
    Ok(Invocation::new(request, socket, json))
}

fn read_utf8_text_file(raw: &str, flag: &str, max: usize) -> Result<String> {
    let resolved = resolve_relative_path(raw);
    let path = std::path::Path::new(&resolved);
    let Ok(meta) = std::fs::metadata(path) else {
        return Err(bad(format!("Cannot read {flag} '{raw}': file not found")));
    };
    if meta.is_dir() {
        return Err(bad(format!("Cannot read {flag} '{raw}': path is a directory")));
    }
    if meta.len() as usize > max {
        return Err(bad(format!("{flag} exceeds the {} KiB limit", max / 1024)));
    }
    let data = std::fs::read(path).map_err(|e| bad(format!("Cannot read {flag} '{raw}': {e}")))?;
    if data.len() > max {
        return Err(bad(format!("{flag} exceeds the {} KiB limit", max / 1024)));
    }
    String::from_utf8(data).map_err(|_| bad(format!("{flag} '{raw}' is not valid UTF-8")))
}

fn normalize_schedule_target(raw: &str, allow_inherit: bool) -> Result<String> {
    let trimmed = raw.trim();
    let invalid = || bad(if allow_inherit { "--target must be dm, inherit, or oc_xxx" } else { "--target must be dm or oc_xxx" });
    if trimmed.is_empty() {
        return Err(invalid());
    }
    match trimmed.to_lowercase().as_str() {
        "dm" | "direct" => Ok("direct".into()),
        "inherit" => {
            if !allow_inherit {
                return Err(bad("Global default --target cannot be inherit; use dm or oc_xxx"));
            }
            Ok("inherit".into())
        }
        _ => {
            if !trimmed.starts_with("oc_") || trimmed.chars().count() <= 3 || trimmed.chars().any(char::is_whitespace) {
                return Err(invalid());
            }
            Ok(trimmed.to_string())
        }
    }
}

fn parse_schedule_bool(raw: &str, flag: &str) -> Result<bool> {
    match raw.trim().to_lowercase().as_str() {
        "true" => Ok(true),
        "false" => Ok(false),
        _ => Err(bad(format!("{flag} expects true or false"))),
    }
}

fn parse_schedule_on_off(raw: &str, flag: &str) -> Result<bool> {
    match raw.trim().to_lowercase().as_str() {
        "on" | "true" => Ok(true),
        "off" | "false" => Ok(false),
        _ => Err(bad(format!("{flag} expects on or off"))),
    }
}

fn normalize_schedule_time_zone(raw: &str, allow_system: bool) -> Result<String> {
    let trimmed = raw.trim();
    if allow_system && trimmed.to_lowercase() == "system" {
        return Ok("system".into());
    }
    match crate::schedule::validated_time_zone(trimmed) {
        Some(v) => Ok(v),
        None => {
            let suffix = if allow_system {
                "Use a valid IANA time zone (e.g. Asia/Singapore) or 'system'."
            } else {
                "Use a valid IANA time zone (e.g. Asia/Singapore)."
            };
            Err(bad(format!("Invalid time zone '{raw}'. {suffix}")))
        }
    }
}

fn parse_feishu_schedule(args: &[String], raw_socket: Option<String>, state_dir: Option<&str>) -> Result<Invocation> {
    let domain = args.first().map(|d| d.to_lowercase());
    if domain.as_deref() != Some("schedule") && domain.as_deref() != Some("schedules") {
        return Err(bad(FEISHU_SCHEDULE_HELP));
    }
    let rest = &args[1..];
    let sub = rest.first().map(|s| s.to_lowercase()).unwrap_or_else(|| "ls".into());
    let tail: Vec<String> = if rest.is_empty() { vec![] } else { rest[1..].to_vec() };
    let normalized = match sub.as_str() {
        "ls" | "list" => "schedule.list",
        "add" | "create" | "new" => "schedule.add",
        "update" | "edit" => "schedule.update",
        "show" | "get" | "inspect" => "schedule.show",
        "defaults" => "schedule.defaults",
        "run" | "trigger" => "schedule.run",
        "pause" | "disable" => "schedule.pause",
        "resume" | "enable" => "schedule.resume",
        "delete" | "rm" | "remove" => "schedule.delete",
        "runs" | "history" => "schedule.runs",
        "calendars" | "cal" => "schedule.calendars",
        _ => return Err(bad(FEISHU_SCHEDULE_HELP)),
    };
    let mut socket = raw_socket;
    let mut json = false;
    let mut payload = Map::new();
    let mut positional: Vec<String> = Vec::new();
    let mut used: std::collections::BTreeSet<&'static str> = Default::default();
    let (mut saw_prompt, mut saw_prompt_file, mut saw_pre, mut saw_pre_file, mut saw_no_pre, mut saw_pre_enabled) =
        (false, false, false, false, false, false);
    let (mut saw_silent, mut saw_no_silent, mut saw_mode, mut saw_notify, mut saw_target, mut saw_chat) =
        (false, false, false, false, false, false);
    let mut trigger_count = 0;
    let mut i = 0;
    while i < tail.len() {
        let tok = tail[i].clone();
        if tok == "--" {
            positional.extend(tail[i + 1..].iter().cloned());
            break;
        }
        let (flag, inline) = split_inline(&tok);
        let mut next = |inline: Option<String>| -> Result<String> {
            if let Some(v) = inline {
                return Ok(v);
            }
            i += 1;
            tail.get(i).cloned().ok_or_else(|| bad("An option is missing its value"))
        };
        let no_value = |inline: &Option<String>, name: &str| -> Result<()> {
            if inline.is_some() {
                Err(bad(format!("{name} does not take a value")))
            } else {
                Ok(())
            }
        };
        match flag.as_str() {
            "--socket" => socket = Some(next(inline)?),
            "--json" => {
                no_value(&inline, "--json")?;
                json = true;
            }
            "--cron" => {
                payload.insert("cron".into(), Value::from(next(inline)?));
                trigger_count += 1;
                used.insert("trigger");
            }
            "--at" | "--once" => {
                payload.insert("at".into(), Value::from(next(inline)?));
                trigger_count += 1;
                used.insert("trigger");
            }
            "--every" | "--interval" => {
                let raw = next(inline)?;
                match raw.parse::<i64>() {
                    Ok(n) if n > 0 => {
                        payload.insert("every".into(), encoder_number(n as f64));
                    }
                    _ => return Err(bad("--every expects a positive integer number of minutes")),
                }
                trigger_count += 1;
                used.insert("trigger");
            }
            "--tz" | "--time-zone" => {
                let raw = next(inline)?;
                let tz = normalize_schedule_time_zone(&raw, normalized == "schedule.defaults")?;
                payload.insert("time_zone".into(), Value::from(tz));
                used.insert("time_zone");
            }
            "--cal" | "--calendar" => {
                payload.insert("calendar".into(), Value::from(next(inline)?));
                used.insert("calendar");
            }
            "--day" | "--day-type" => {
                payload.insert("day_type".into(), Value::from(next(inline)?));
                used.insert("day_type");
            }
            "--agent" => {
                payload.insert("agent".into(), Value::from(next(inline)?));
                used.insert("agent");
            }
            "--agent-command" => {
                payload.insert("agent_command".into(), Value::from(next(inline)?));
                used.insert("agent_command");
            }
            "--model" => {
                payload.insert("model".into(), Value::from(next(inline)?));
                used.insert("model");
            }
            "--effort" => {
                payload.insert("effort".into(), Value::from(next(inline)?));
                used.insert("effort");
            }
            "--cwd" => {
                payload.insert("cwd".into(), Value::from(next(inline)?));
                used.insert("cwd");
            }
            "--name" => {
                payload.insert("name".into(), Value::from(next(inline)?));
                used.insert("name");
            }
            "--prompt" => {
                if saw_prompt_file {
                    return Err(bad("--prompt and --prompt-file are mutually exclusive"));
                }
                let text = next(inline)?;
                if text.len() > MAX_SCHEDULE_PROMPT_BYTES {
                    return Err(bad(format!("--prompt exceeds the {} KiB limit", MAX_SCHEDULE_PROMPT_BYTES / 1024)));
                }
                payload.insert("prompt".into(), Value::from(text));
                saw_prompt = true;
                used.insert("prompt");
            }
            "--prompt-file" => {
                if saw_prompt {
                    return Err(bad("--prompt and --prompt-file are mutually exclusive"));
                }
                let path = next(inline)?;
                let text = read_utf8_text_file(&path, "--prompt-file", MAX_SCHEDULE_PROMPT_BYTES)?;
                payload.insert("prompt".into(), Value::from(text));
                saw_prompt_file = true;
                used.insert("prompt");
            }
            "--mode" => {
                if saw_notify {
                    return Err(bad("--mode and --notify are mutually exclusive"));
                }
                let raw = next(inline)?.trim().to_lowercase();
                let m = match raw.as_str() {
                    "launch" | "launchagent" => "launch",
                    "notify" | "notifyonly" => "notify",
                    _ => return Err(bad("--mode must be launch or notify")),
                };
                payload.insert("mode".into(), Value::from(m));
                saw_mode = true;
                used.insert("mode");
            }
            "--notify" => {
                no_value(&inline, "--notify")?;
                if saw_mode {
                    return Err(bad("--mode and --notify are mutually exclusive"));
                }
                payload.insert("notify".into(), Value::Bool(true));
                saw_notify = true;
                used.insert("mode");
            }
            "--chat" => {
                if saw_target {
                    return Err(bad("--target and --chat are mutually exclusive"));
                }
                payload.insert("chat".into(), Value::from(next(inline)?));
                saw_chat = true;
                used.insert("chat");
            }
            "--target" => {
                if saw_chat {
                    return Err(bad("--target and --chat are mutually exclusive"));
                }
                let raw = next(inline)?;
                let t = normalize_schedule_target(&raw, normalized != "schedule.defaults")?;
                payload.insert("target".into(), Value::from(t));
                saw_target = true;
                used.insert("target");
            }
            "--title" => {
                payload.insert("title_template".into(), Value::from(next(inline)?));
                used.insert("title");
            }
            "--precondition" => {
                if saw_pre_file {
                    return Err(bad("--precondition and --precondition-file are mutually exclusive"));
                }
                if saw_no_pre {
                    return Err(bad("--no-precondition cannot be combined with --precondition"));
                }
                let script = next(inline)?;
                if script.len() > MAX_SCHEDULE_PRECONDITION_BYTES {
                    return Err(bad(format!("--precondition exceeds the {} KiB limit", MAX_SCHEDULE_PRECONDITION_BYTES / 1024)));
                }
                payload.insert("precondition_script".into(), Value::from(script));
                saw_pre = true;
                used.insert("precondition");
            }
            "--precondition-file" => {
                if saw_pre {
                    return Err(bad("--precondition and --precondition-file are mutually exclusive"));
                }
                if saw_no_pre {
                    return Err(bad("--no-precondition cannot be combined with --precondition-file"));
                }
                let path = next(inline)?;
                let script = read_utf8_text_file(&path, "--precondition-file", MAX_SCHEDULE_PRECONDITION_BYTES)?;
                payload.insert("precondition_script".into(), Value::from(script));
                saw_pre_file = true;
                used.insert("precondition");
            }
            "--no-precondition" => {
                no_value(&inline, "--no-precondition")?;
                if saw_pre || saw_pre_file || saw_pre_enabled {
                    return Err(bad("--no-precondition cannot be combined with other precondition options"));
                }
                payload.insert("clear_precondition".into(), Value::Bool(true));
                saw_no_pre = true;
                used.insert("no_precondition");
            }
            "--precondition-enabled" => {
                if saw_no_pre {
                    return Err(bad("--no-precondition cannot be combined with --precondition-enabled"));
                }
                let f = parse_schedule_bool(&next(inline)?, "--precondition-enabled")?;
                payload.insert("precondition_enabled".into(), Value::Bool(f));
                saw_pre_enabled = true;
                used.insert("precondition_enabled");
            }
            "--skip-precondition" => {
                no_value(&inline, "--skip-precondition")?;
                payload.insert("skip_precondition".into(), Value::Bool(true));
                used.insert("skip_precondition");
            }
            "--silent" => {
                no_value(&inline, "--silent")?;
                if saw_no_silent {
                    return Err(bad("--silent and --no-silent are mutually exclusive"));
                }
                payload.insert("silent".into(), Value::Bool(true));
                saw_silent = true;
                used.insert("silent");
            }
            "--no-silent" => {
                no_value(&inline, "--no-silent")?;
                if saw_silent {
                    return Err(bad("--silent and --no-silent are mutually exclusive"));
                }
                payload.insert("silent".into(), Value::Bool(false));
                saw_no_silent = true;
                used.insert("silent");
            }
            "--missed-alert" => {
                let f = parse_schedule_bool(&next(inline)?, "--missed-alert")?;
                payload.insert("missed_alert".into(), Value::Bool(f));
                used.insert("missed_alert");
            }
            "--tab-idle-close-hours" => {
                let raw = next(inline)?.trim().to_string();
                if raw.to_lowercase() == "default" {
                    if normalized == "schedule.defaults" {
                        return Err(bad("--tab-idle-close-hours expects a non-negative number for defaults"));
                    }
                    payload.remove("tab_idle_close_hours");
                    if normalized == "schedule.update" {
                        payload.insert("clear_tab_idle_close_hours".into(), Value::Bool(true));
                    }
                } else {
                    match swift_double(&raw) {
                        Some(h) if h.is_finite() && h >= 0.0 => {
                            payload.remove("clear_tab_idle_close_hours");
                            payload.insert("tab_idle_close_hours".into(), encoder_number(h));
                        }
                        _ => return Err(bad("--tab-idle-close-hours expects a non-negative number or 'default'")),
                    }
                }
                used.insert("tab_idle_close_hours");
            }
            "--max-run-hours" => {
                let raw = next(inline)?.trim().to_string();
                match swift_double(&raw) {
                    Some(h) if h.is_finite() && h > 0.0 => {
                        payload.insert("max_run_hours".into(), encoder_number(h));
                    }
                    _ => return Err(bad("--max-run-hours expects a positive number")),
                }
                used.insert("max_run_hours");
            }
            "--failure-alert-threshold" => {
                let raw = next(inline)?.trim().to_string();
                match raw.parse::<i64>() {
                    Ok(n) if n >= 1 => {
                        payload.insert("failure_alert_threshold".into(), encoder_number(n as f64));
                    }
                    _ => return Err(bad("--failure-alert-threshold expects an integer >= 1")),
                }
                used.insert("failure_alert_threshold");
            }
            "--dedicated-workspace" => {
                let f = parse_schedule_on_off(&next(inline)?, "--dedicated-workspace")?;
                payload.insert("dedicated_workspace".into(), Value::Bool(f));
                used.insert("dedicated_workspace");
            }
            "--workspace-name" => {
                let raw = next(inline)?;
                match crate::schedule::validate_workspace_name(&raw) {
                    Ok(v) => {
                        payload.insert("workspace_name".into(), Value::from(v.unwrap_or_default()));
                    }
                    Err(crate::schedule::NameError::ControlCharacters) => {
                        return Err(bad("--workspace-name cannot contain control characters"))
                    }
                    Err(crate::schedule::NameError::TooLong(max)) => {
                        return Err(bad(format!("--workspace-name must be at most {max} characters")))
                    }
                }
                used.insert("workspace_name");
            }
            "--date" => {
                payload.insert("date".into(), Value::from(next(inline)?));
                used.insert("date");
            }
            "--refresh" => {
                no_value(&inline, "--refresh")?;
                payload.insert("refresh".into(), Value::Bool(true));
                used.insert("refresh");
            }
            "--limit" => {
                let raw = next(inline)?;
                match raw.parse::<i64>() {
                    Ok(n) if n > 0 => {
                        payload.insert("limit".into(), encoder_number(n as f64));
                    }
                    _ => return Err(bad("--limit expects a positive integer")),
                }
                used.insert("limit");
            }
            _ => {
                if tok.starts_with('-') {
                    return Err(bad(format!("Unknown option: {tok}")));
                }
                positional.push(tok);
            }
        }
        i += 1;
    }
    if trigger_count > 1 {
        return Err(bad("Specify at most one of --cron, --at, or --every"));
    }
    let socket = resolve_socket(socket, state_dir)?;
    let has = |k: &str| used.contains(k);
    if normalized != "schedule.defaults"
        && (has("max_run_hours") || has("failure_alert_threshold") || has("dedicated_workspace") || has("workspace_name"))
    {
        return Err(bad("--max-run-hours, --failure-alert-threshold, --dedicated-workspace, and --workspace-name only apply to schedule defaults"));
    }
    if normalized != "schedule.run" && has("skip_precondition") {
        return Err(bad("--skip-precondition only applies to schedule run"));
    }
    if normalized != "schedule.calendars" && has("refresh") {
        return Err(bad("--refresh only applies to schedule calendars"));
    }
    if normalized != "schedule.add" && normalized != "schedule.update" && has("missed_alert") {
        return Err(bad("--missed-alert only applies to schedule add and update"));
    }
    let subset = |allowed: &[&str]| used.iter().all(|u| allowed.contains(u));
    let first_id = positional.first().filter(|p| !p.is_empty()).cloned();
    match normalized {
        "schedule.list" => {
            if !positional.is_empty() || !used.is_empty() {
                return Err(bad("Use fugue feishu schedule ls [--json]"));
            }
        }
        "schedule.add" => {
            if saw_no_pre {
                return Err(bad("--no-precondition only applies to schedule update"));
            }
            if has("date") || has("limit") || has("max_run_hours") || has("failure_alert_threshold") {
                return Err(bad("An option does not apply to schedule add"));
            }
            if has("time_zone") && (payload.contains_key("at") || payload.contains_key("every")) {
                return Err(bad("--tz only applies to cron schedules"));
            }
            if saw_pre_enabled && !saw_pre && !saw_pre_file {
                return Err(bad("--precondition-enabled requires --precondition or --precondition-file on add"));
            }
            if !positional.is_empty() {
                if saw_prompt || saw_prompt_file {
                    return Err(bad("Specify prompt once using --prompt, --prompt-file, or positional text"));
                }
                let joined = positional.join(" ");
                if joined.len() > MAX_SCHEDULE_PROMPT_BYTES {
                    return Err(bad(format!("Prompt exceeds the {} KiB limit", MAX_SCHEDULE_PROMPT_BYTES / 1024)));
                }
                payload.insert("prompt".into(), Value::from(joined));
            }
        }
        "schedule.update" => {
            if has("date") || has("limit") || has("max_run_hours") || has("failure_alert_threshold") || saw_chat {
                return Err(bad("An option does not apply to schedule update"));
            }
            if has("time_zone") && (payload.contains_key("at") || payload.contains_key("every")) {
                return Err(bad("--tz only applies to cron schedules"));
            }
            let Some(id) = first_id else { return Err(bad("Use fugue feishu schedule update ID_OR_NAME [OPTIONS]")) };
            if positional.len() != 1 {
                return Err(bad("Unexpected positional arguments for schedule update"));
            }
            if used.is_empty() {
                return Err(bad("Specify at least one field to update"));
            }
            payload.insert("id".into(), Value::from(id));
        }
        "schedule.show" => {
            if !used.is_empty() {
                return Err(bad("Use fugue feishu schedule show ID_OR_NAME [--json]"));
            }
            match first_id {
                Some(id) if positional.len() == 1 => {
                    payload.insert("id".into(), Value::from(id));
                }
                _ => return Err(bad("Use fugue feishu schedule show ID_OR_NAME [--json]")),
            }
        }
        "schedule.defaults" => {
            if !positional.is_empty() {
                return Err(bad("Use fugue feishu schedule defaults [--target dm|oc_xxx] [--title TEMPLATE] [--time-zone IANA|system] [--tab-idle-close-hours N] [--max-run-hours N] [--failure-alert-threshold N] [--dedicated-workspace on|off] [--workspace-name NAME] [--json]"));
            }
            if !subset(&["target", "title", "time_zone", "tab_idle_close_hours", "max_run_hours", "failure_alert_threshold", "dedicated_workspace", "workspace_name"]) {
                return Err(bad("Only --target, --title, --time-zone, --tab-idle-close-hours, --max-run-hours, --failure-alert-threshold, --dedicated-workspace, and --workspace-name apply to schedule defaults"));
            }
            if let Some(Value::String(t)) = payload.get("title_template") {
                if t.trim().is_empty() {
                    return Err(bad("--title cannot be empty for schedule defaults"));
                }
            }
        }
        "schedule.run" => {
            if !subset(&["skip_precondition"]) {
                return Err(bad("Use fugue feishu schedule run ID_OR_NAME [--skip-precondition] [--json]"));
            }
            match first_id {
                Some(id) if positional.len() == 1 => {
                    payload.insert("id".into(), Value::from(id));
                }
                _ => return Err(bad("Use fugue feishu schedule run ID_OR_NAME [--skip-precondition] [--json]")),
            }
        }
        "schedule.pause" | "schedule.resume" | "schedule.delete" => {
            let verb = &normalized["schedule.".len()..];
            let Some(id) = first_id else { return Err(bad(format!("Use fugue feishu schedule {verb} ID_OR_NAME"))) };
            payload.insert("id".into(), Value::from(id));
        }
        "schedule.runs" => {
            if let Some(id) = first_id {
                payload.insert("id".into(), Value::from(id));
            }
        }
        "schedule.calendars" => {
            if !subset(&["date", "refresh"]) {
                return Err(bad("Use fugue feishu schedule calendars [--date YYYY-MM-DD] [--refresh] [--json]"));
            }
            if !payload.contains_key("date") {
                if let Some(d) = first_id {
                    payload.insert("date".into(), Value::from(d));
                }
            }
        }
        _ => return Err(bad(FEISHU_SCHEDULE_HELP)),
    }
    let request = Request {
        op: "feishu".into(),
        action: Some(normalized.to_string()),
        args: (!payload.is_empty()).then_some(payload),
        ..Default::default()
    };
    request.validate()?;
    Ok(Invocation::new(request, socket, json))
}

/// `~` expanded (`expandingTildeInPath`: the account's home, not `HOME`); a relative path made
/// absolute against the working directory, with `.` and `..` resolved (`standardizedFileURL`).
pub fn resolve_relative_path(raw: &str) -> String {
    let expanded = if raw == "~" {
        account_home()
    } else if let Some(rest) = raw.strip_prefix("~/") {
        format!("{}/{rest}", account_home().trim_end_matches('/'))
    } else {
        raw.to_string()
    };
    if crate::request::is_absolute_path(&expanded) {
        return expanded;
    }
    let cwd = std::env::current_dir().unwrap_or_default();
    let joined = cwd.join(&expanded);
    let mut parts: Vec<String> = Vec::new();
    for c in joined.components() {
        match c {
            std::path::Component::ParentDir => {
                parts.pop();
            }
            std::path::Component::CurDir => {}
            std::path::Component::Normal(s) => parts.push(s.to_string_lossy().into_owned()),
            _ => {}
        }
    }
    let mut path = if cfg!(windows) {
        joined.components().next().map(|c| c.as_os_str().to_string_lossy().into_owned()).unwrap_or_default()
    } else {
        String::new()
    };
    if parts.is_empty() {
        path.push('/');
    }
    for p in parts {
        path.push(std::path::MAIN_SEPARATOR);
        path.push_str(&p);
    }
    path
}

/// The account's home directory (`NSHomeDirectory()`), whatever `HOME` says.
pub fn account_home() -> String {
    #[cfg(unix)]
    unsafe {
        let pw = libc::getpwuid(libc::getuid());
        if !pw.is_null() && !(*pw).pw_dir.is_null() {
            return std::ffi::CStr::from_ptr((*pw).pw_dir).to_string_lossy().into_owned();
        }
    }
    crate::state_dir::effective_home().to_string_lossy().into_owned()
}

// MARK: - Agent session-start and guide helpers

pub fn normalize_coding_agent(raw: &str) -> Option<&'static str> {
    match raw.trim().to_lowercase().as_str() {
        "claude" | "claude-code" | "claudecode" => Some("claude"),
        "codex" | "openai-codex" => Some("codex"),
        "traex" | "trae" | "trae-cli" | "trae-agent" | "trae cli" => Some("traex"),
        "agy" | "antigravity" => Some("agy"),
        "cursor" | "cursor-agent" | "cursor agent" => Some("cursor"),
        _ => None,
    }
}

pub fn session_naming_instructions(enabled: bool) -> &'static str {
    if !enabled {
        return "Rename the tab or workspace only when the user asks, using the requested label.";
    }
    "Give the current tab a label describing the user's task after the first request
that identifies the work, using `fugue window rename <label>` (omit `window_id`
so Fugue resolves your live `FUGUE_PANE`, which stays valid across app restarts
and tab moves). A greeting or empty message is not enough context. Inspect the
current tab's live label with `fugue whoami --json` before changing it; never
reuse a `window_id` from earlier in the conversation or guess from `fugue ls`.
Use two to four lowercase words joined by hyphens. Replace an empty, generic,
or temporary new-session placeholder tab label (such as `new · ...`), retain an existing
label for the same work, and update it when the task changes. A specific user tab label takes precedence. Never rename
the session/workspace (`fugue session rename`) unless the user explicitly asks.
Keep any mention brief; continue the task if rename fails."
}

pub fn parse_session_naming_flag(value: &str) -> Result<bool> {
    match value {
        "--feature-session-naming=true" => Ok(true),
        "--feature-session-naming=false" => Ok(false),
        _ => Err(bad("Use --feature-session-naming=true or false")),
    }
}

pub fn session_start_output(whoami: Option<&Value>, agent: Option<&str>, naming: bool) -> Option<String> {
    let normalized = agent.map(|a| normalize_coding_agent(a).map(str::to_string).unwrap_or_else(|| a.to_string()));
    let json_agent = matches!(normalized.as_deref(), Some("agy") | Some("cursor"));
    let Some(whoami) = whoami.filter(|w| w.get("block_id").and_then(Value::as_str).is_some()) else {
        return json_agent.then(|| "{}".to_string());
    };
    let mut lines = vec!["Fugue terminal context (validated against the running app):".to_string()];
    for key in ["session_id", "window_id", "block_id"] {
        if let Some(id) = whoami.get(key).and_then(Value::as_str) {
            lines.push(format!("{key}: {id}"));
        }
    }
    if let Some(label) = whoami.get("window_label").and_then(Value::as_str).filter(|l| !l.is_empty()) {
        lines.push(format!("window_label: {label}"));
    }
    lines.push("These IDs belong to the current Fugue launch only and change on restart; omit window_id when targeting your own tab or re-run fugue whoami --json.".to_string());
    lines.push(session_naming_instructions(naming).to_string());
    lines.push("To show the user a web page (a preview, a local server, docs), run `fugue open URL` instead of `open`: it shows the page in the Fugue Agents side panel when it is open and in the default browser otherwise. Pass --id KEY to reuse the page it already shows.".to_string());
    lines.push("To inspect or interact with a web page in the live Fugue Agents side-panel browser (DOM/Shadow-DOM/iframe snapshot with [eN] refs, click, hover, fill, select, press, scroll, wait --network-idle, full-page screenshot, console, network logs), run `fugue browser <subcommand>` (`fugue browser --help`). Pass --id KEY to isolate pages and --ephemeral for an isolated cookie session.".to_string());
    lines.push(if naming {
        "Run fugue skill show --session-naming=true for the current local command guide.".to_string()
    } else {
        "Run fugue skill show for the current local command guide.".to_string()
    });
    let text = lines.join("\n");
    let compact = |v: Value| crate::json::to_string(&v, false, crate::json::Style::Serialization);
    match normalized.as_deref() {
        Some("cursor") => Some(compact(serde_json::json!({ "additional_context": text }))),
        Some("agy") => Some(compact(serde_json::json!({ "injectSteps": [{ "systemMessage": { "systemMessage": text } }] }))),
        _ => Some(text),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn a(s: &[&str]) -> Vec<String> {
        s.iter().map(|x| x.to_string()).collect()
    }

    fn no_stdin() -> Vec<u8> {
        Vec::new()
    }

    fn parse_with(args: &[&str], env: &[(&str, &str)]) -> Result<Invocation> {
        let env: Env = env.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
        let f: &dyn Fn() -> Vec<u8> = &no_stdin;
        parse(&a(args), &env, &Stdin { data: Some(f) })
    }

    #[test]
    fn durations_read_units_and_plain_seconds() {
        assert_eq!(duration("1h30m").unwrap(), 5400.0);
        assert_eq!(duration("500ms").unwrap(), 0.5);
        assert_eq!(duration("2.5").unwrap(), 2.5);
        assert!(duration("0s").is_err());
        assert!(duration("5x").is_err());
    }

    #[test]
    fn assignments_become_numbers_booleans_json_or_strings() {
        assert_eq!(parse_assignment_value("5"), json!(5));
        assert_eq!(parse_assignment_value("007"), json!("007"));
        assert_eq!(parse_assignment_value("0.5"), json!(0.5));
        assert_eq!(parse_assignment_value("[1,2.0]"), json!([1, 2]));
        assert_eq!(parse_assignment_value("null"), Value::Null);
        assert_eq!(script_value("+5"), json!("+5"));
    }

    #[test]
    fn requests_default_to_the_terminal_the_command_runs_in() {
        let inv = parse_with(&["capture", "--trim"], &[("FUGUE_PANE", "block:1")]).unwrap();
        assert_eq!(inv.request.to_value(), json!({"op": "capture", "block": "block:1"}));
        let inv = parse_with(&["ls"], &[("FUGUE_PANE", "block:1")]).unwrap();
        assert_eq!(inv.request.to_value(), json!({"op": "list"}));
        let inv = parse_with(&["block", "zoom", "b2", "--on"], &[]).unwrap();
        assert_eq!(inv.request.to_value(), json!({"op": "zoom", "block": "b2", "enabled": true}));
        assert_eq!(parse_with(&["frob"], &[]).unwrap_err().message, format!("Unknown command: frob\n{HELP}"));
        assert_eq!(parse_with(&["ls", "--trim"], &[]).unwrap_err().message, "An option does not apply to this command");
    }

    const PANE: (&str, &str) = ("FUGUE_PANE", "block:00000000-0000-0000-0000-0000000000AA");

    fn refusal(args: &[&str]) -> String {
        parse_with(args, &[PANE]).unwrap_err().message
    }

    #[test]
    fn new_tab_commands_carry_the_feishu_group() {
        let folder = std::env::temp_dir().to_string_lossy().into_owned();
        let window = parse_with(
            &["window", "new", "cp-task", "-c", &folder, "--feishu-chat", "oc_dispatch", "--", "/usr/bin/true", "--feishu-chat"],
            &[PANE],
        )
        .unwrap();
        assert_eq!(window.request.op, "new");
        assert_eq!(window.request.label.as_deref(), Some("cp-task"));
        // Arguments after -- belong to the command.
        assert_eq!(window.request.command, Some(a(&["/usr/bin/true", "--feishu-chat"])));
        assert_eq!(window.request.args, json!({"feishu_chat_id": "oc_dispatch"}).as_object().cloned());
        assert_eq!(window.request.new_tab_feishu_chat_id(), Some("oc_dispatch"));
        assert!(window.request.waits_for_feishu());

        let run = parse_with(&["run", "--feishu-chat", " oc_dispatch ", "--", "claude"], &[PANE]).unwrap();
        assert_eq!(run.request.op, "new");
        assert_eq!(run.request.to_value()["args"], json!({"feishu_chat_id": "oc_dispatch"}));

        let top = parse_with(&["new", "--feishu-chat", "oc_dispatch", "--json"], &[PANE]).unwrap();
        assert_eq!(top.request.to_value(), json!({"op": "new", "block": PANE.1, "args": {"feishu_chat_id": "oc_dispatch"}}));
        assert!(top.json);

        let plain = parse_with(&["window", "new", "plain"], &[PANE]).unwrap();
        assert_eq!(plain.request.args, None);
        assert!(!plain.request.waits_for_feishu(), "a plain new tab keeps the short local reply deadline");
    }

    #[test]
    fn new_tab_commands_can_skip_the_sessions_default_group() {
        for args in [&["window", "new", "--no-feishu-route"][..], &["new", "--no-feishu-route"], &["run", "--no-feishu-route", "--", "claude"]] {
            let inv = parse_with(args, &[PANE]).unwrap();
            assert_eq!(inv.request.op, "new", "{args:?}");
            assert_eq!(inv.request.args, json!({"no_feishu_route": true}).as_object().cloned(), "{args:?}");
            assert!(inv.request.new_tab_disable_feishu_route(), "{args:?}");
            assert!(!inv.request.waits_for_feishu(), "--no-feishu-route does not talk to Feishu");
        }
    }

    #[test]
    fn the_feishu_group_options_are_refused_where_they_do_not_apply() {
        assert_eq!(refusal(&["window", "new", "--feishu-chat", "oc_a", "--feishu-chat", "oc_b"]), "Specify --feishu-chat once");
        assert_eq!(refusal(&["window", "new", "--feishu-chat", " "]), "--feishu-chat needs a group chat ID (oc_...)");
        assert_eq!(refusal(&["window", "new", "--feishu-chat"]), "An option is missing its value");
        assert_eq!(
            refusal(&["window", "new", "--feishu-chat", "oc_dispatch", "--no-feishu-route"]),
            "Choose either --feishu-chat or --no-feishu-route"
        );
        assert_eq!(refusal(&["run", "--no-feishu-route", "--feishu-chat", "oc_dispatch", "--", "claude"]), "Choose either --feishu-chat or --no-feishu-route");
        for args in [
            &["split", "--feishu-chat", "oc_dispatch"][..],
            &["split", "--no-feishu-route"],
            &["capture", "--feishu-chat", "oc_dispatch"],
            &["window", "ls", "--no-feishu-route"],
            // The option's own refusal comes before the one for using both.
            &["split", "--feishu-chat", "oc_dispatch", "--no-feishu-route"],
        ] {
            assert_eq!(refusal(args), "An option does not apply to this command", "{args:?}");
        }
        assert_eq!(
            refusal(&["window", "new", "a", "b", "--feishu-chat", "oc_dispatch"]),
            "Use fugue window new [LABEL] [--feishu-chat CHAT_ID | --no-feishu-route] [-- COMMAND...]"
        );
    }

    #[test]
    fn feishu_block_overrides_keep_the_origin_for_all_personal_actions_and_routes() {
        for args in [
            &["feishu", "route", "-b", "other", "--chat", "oc_example"][..],
            &["feishu", "user-send", "targets", "-b", "other"],
            &["feishu", "user-send", "auth", "revoke", "-b", "other"],
            &["feishu", "user-send", "ls", "-b", "other"],
            &["feishu", "user-send", "status", "ticket", "-b", "other"],
            &["feishu", "user-send", "cancel", "ticket", "-b", "other"],
            &["feishu", "send", "-b", "other", "body"],
        ] {
            let request = parse_with(args, &[PANE]).unwrap().request;
            assert_eq!(request.block.as_deref(), Some("other"));
            assert_eq!(request.args.unwrap()["origin_block"], PANE.1, "{args:?}");
            for env in [&[("FUGUE_PANE", "other")][..], &[("FUGUE_PANE", "")], &[]] {
                let request = parse_with(args, env).unwrap().request;
                assert!(request.args.unwrap_or_default().get("origin_block").is_none());
            }
        }
    }

    #[test]
    fn feishu_trigger_reply_is_bound_to_the_environment() {
        let env = [PANE, ("FUGUE_TRIGGER_SESSION_TOKEN", "test-only")];
        for flag in ["--chat", "--open-id", "--reply-to", "--as-user", "-b", "--block", "--image", "--socket"] {
            assert!(parse_with(&["feishu","trigger-reply",flag,"other","text"], &env).is_err());
        }
        for vars in [&env[..1], &env[1..], &[]] {
            assert!(parse_with(&["feishu","trigger-reply","hello"],vars).is_err());
        }
        assert!(parse_with(&["feishu","trigger-reply","--final","--progress","x"],&env).is_err());
        let req = parse_with(&["feishu","trigger-reply","--trigger-id","trg_example","--progress","--post","body"],&env).unwrap().request;
        assert_eq!(req.block.as_deref(),Some(PANE.1));
        assert_eq!(req.action.as_deref(),Some("trigger_reply"));
        let args = req.args.unwrap();
        assert_eq!(args["trigger_id"],"trg_example");
        assert_eq!(args["progress"],true);
        assert_eq!(args["mode"],"post");
        let req = parse_with(&["feishu","send","-b","other","--chat","oc_example","x"],&env).unwrap().request;
        assert_eq!(req.args.unwrap()["origin_block"], PANE.1);
    }

    #[test]
    fn personal_provider_login_and_targets() {
        for flag in ["--chat", "--open-id", "--reply-to"] {
            for id in ["100000", "1234567890123456789012345"] {
                assert!(parse_with(&["feishu","send","--as-user",flag,id,"Body"], &[]).is_ok());
            }
            for id in ["012345","12345","12345678901234567890123456","Example","123/456"," 123456"] {
                assert!(parse_with(&["feishu","send","--as-user",flag,id,"Body"], &[]).is_err());
            }
        }
        let cmd = ["feishu","user-send","auth","login","--import-stdin"];
        let data = || b"example\n".to_vec();
        let req = parse(&a(&cmd), &Env::new(), &Stdin{data:Some(&data)}).unwrap().request.args.unwrap();
        assert_eq!(req["action"],"auth_import");
        assert_eq!(req["credential"],"example");
        assert!(parse_with(&cmd,&[]).is_err());
        let login = parse_with(&["feishu","user-send","auth","login","--force","--dm","-b","other"], &[PANE]).unwrap();
        let args = login.request.args.unwrap();
        assert_eq!(args["deliver_dm"],true);
        assert_eq!(args["origin_block"],PANE.1);
        let list = parse_with(&["feishu","user-send","targets","--query","Team","--limit=3","--json"], &[]).unwrap();
        assert_eq!(list.request.args.unwrap()["limit"],3);
        assert!(parse_with(&["feishu","user-send","targets","--limit=0"],&[]).is_err());
        assert!(parse_with(&["feishu","user-send","status","x","--dm"],&[]).is_err());
    }

    #[test]
    fn personal_send_requires_explicit_target_and_safe_options() {
        let req = parse_with(
            &["feishu", "send", "--as-user", "--reply-to", "om_example", "--reply-in-thread", "--post", "body", "--wait", "--json"],
            &[PANE],
        )
        .unwrap();
        assert_eq!(req.request.action.as_deref(), Some("user_send"));
        assert_eq!(req.request.block.as_deref(), Some(PANE.1));
        let args = req.request.args.unwrap();
        assert_eq!(args["mode"], "post");
        assert_eq!(args["reply_in_thread"], true);
        assert_eq!(args["timeout"], 300);
        for tail in [
            vec![],
            vec!["--chat", "ou_wrong"],
            vec!["--chat", "oc_a", "--chat", "oc_b"],
            vec!["--chat", "oc_a", "--open-id", "ou_b"],
            vec!["--chat", "oc_a", "--reply-in-thread"],
            vec!["--chat", "oc_a", "--card", "--text"],
            vec!["--open-id", "ou_a", "--image", "a"],
            vec!["--chat", "oc_a", "--wait", "--timeout", "601"],
            vec!["--chat", "oc_a", "--dry-run", "--wait"],
        ] {
            let mut args = vec!["feishu", "send", "--as-user", "body"];
            args.extend(tail);
            assert!(parse_with(&args, &[]).is_err(), "{args:?}");
        }
        let long = "界".repeat(2667);
        let failure = parse_with(&["feishu", "send", "--as-user", "--chat", "oc_team", &long], &[]).unwrap_err();
        assert_eq!(failure.details.unwrap()["reason"], "payload_too_large");
        let override_block = parse_with(&["feishu", "send", "--as-user", "-b", "other", "--chat", "oc_team", "body"], &[PANE]).unwrap();
        assert_eq!(override_block.request.args.unwrap()["origin_block"], PANE.1);
        assert!(parse_with(&["feishu", "send", "--title", "--as-user", "body"], &[]).is_err());
        assert!(parse_with(&["feishu", "user-send", "auth", "token"], &[]).is_err());
        assert!(parse_with(&["feishu", "user-send", "auth", "login", "--force"], &[]).is_ok());
        assert!(parse_with(&["feishu", "user-send", "status", "id", "--wait", "--timeout=4"], &[]).is_ok());
        assert!(parse_with(&["feishu", "send", "--dry-run", "body"], &[]).is_err());
    }

    #[test]
    fn feishu_route_sets_clears_or_reports_a_terminals_route() {
        let route = parse_with(&["feishu", "route", "--chat", "oc_dispatch", "-b", "block:00000000-0000-0000-0000-0000000000bb", "--json"], &[PANE]).unwrap();
        assert_eq!(
            route.request.to_value(),
            json!({"op": "feishu", "action": "route", "block": "block:00000000-0000-0000-0000-0000000000bb",
                   "args": {"chat_id": "oc_dispatch", "origin_block": PANE.1}})
        );
        assert!(route.json);
        assert!(route.request.waits_for_feishu());

        let inherited = parse_with(&["feishu", "route", "--chat= oc_dispatch "], &[PANE]).unwrap();
        assert_eq!(inherited.request.block.as_deref(), Some(PANE.1));
        assert_eq!(inherited.request.args, json!({"chat_id": "oc_dispatch"}).as_object().cloned());

        let clear = parse_with(&["feishu", "route", "--clear"], &[PANE]).unwrap();
        assert_eq!(clear.request.args, json!({"clear": true}).as_object().cloned());

        let show = parse_with(&["feishu", "route"], &[PANE]).unwrap();
        assert_eq!(show.request.to_value(), json!({"op": "feishu", "action": "route", "block": PANE.1}));
    }

    #[test]
    fn feishu_route_refuses_what_it_cannot_mean() {
        const USAGE: &str = "Use fugue feishu route [--chat CHAT_ID | --clear] [-b BLOCK] [--json]";
        assert_eq!(refusal(&["feishu", "route", "--chat", "oc_dispatch", "--clear"]), "Choose --chat or --clear, not both");
        assert_eq!(refusal(&["feishu", "route", "--chat", "oc_dispatch", "--title", "T"]), USAGE);
        assert_eq!(refusal(&["feishu", "route", "--open-id", "ou_x"]), USAGE);
        assert_eq!(refusal(&["feishu", "route", "--top-level"]), USAGE);
        assert_eq!(refusal(&["feishu", "route", "oc_dispatch"]), USAGE);
        assert_eq!(refusal(&["feishu", "route", "--chat", " "]), "--chat needs a group chat ID (oc_...)");
        assert_eq!(refusal(&["feishu", "route", "--chat", " ", "--clear"]), "--chat needs a group chat ID (oc_...)");
        assert_eq!(refusal(&["feishu", "route", "--clear=1"]), "--clear does not take a value");
        assert_eq!(refusal(&["feishu", "send", "hello", "--clear"]), "--clear is only valid with fugue feishu route");
        assert_eq!(refusal(&["feishu", "status", "--clear"]), "--clear is only valid with fugue feishu route");
        assert_eq!(refusal(&["feishu", "bogus"]), "Use fugue feishu status|chats|send|title|route|auth|schedule [OPTIONS]");
    }

    #[test]
    fn the_help_names_the_feishu_group_options() {
        for line in [
            "window new [LABEL] [--feishu-chat CHAT_ID | --no-feishu-route] [-- COMMAND...]",
            "feishu route [--chat CHAT_ID | --clear] [-b BLOCK] [--json]",
            "--feishu-chat CHAT_ID | --no-feishu-route (new, run)",
        ] {
            assert!(HELP.contains(line), "{line}");
        }
    }

    #[test]
    fn window_focus_next_is_an_api_call() {
        let inv = parse_with(&["window", "focus", "next", "--wrap"], &[("FUGUE_PANE", "0F7E3F2A-1111-2222-3333-444455556666")]).unwrap();
        assert_eq!(
            inv.automation,
            Some(Automation::Api {
                method: "session.focus_next_window".into(),
                args: json!({"block_id": "block:0F7E3F2A-1111-2222-3333-444455556666", "wrap": true}).as_object().unwrap().clone(),
                output: Output::Quiet,
            })
        );
    }
}
