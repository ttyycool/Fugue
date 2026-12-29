//! `fugue browser <subcommand>` (`BrowserCommand`): drives the Fugue Agents side-panel pages over
//! its `deck.sock` (`op: "browser"`).

use crate::failure::{as_bool, as_int, Failure, Result};
use crate::help::BROWSER_HELP;
use crate::json;
use crate::runner::{err, println_out};
use crate::state_dir::Env;
use serde_json::{Map, Value};
use std::collections::BTreeMap;
#[cfg(not(windows))]
use std::io::{Read, Write};
use std::time::Duration;

#[derive(Debug, Clone, PartialEq)]
pub struct Parsed {
    pub action: String,
    pub id: Option<String>,
    pub json: bool,
    pub params: BTreeMap<String, String>,
}

const SUPPORTED: &[&str] = &[
    "navigate", "snapshot", "click", "hover", "fill", "select", "press", "scroll", "back", "forward", "reload", "wait",
    "screenshot", "eval", "console", "network", "ls", "close",
];

pub fn parse(args: &[String]) -> Result<Parsed> {
    let raw_sub = args.first().filter(|s| !s.is_empty()).ok_or_else(|| Failure::new("Give a browser subcommand (run `fugue browser --help`)"))?;
    let sub = if raw_sub == "open" { "navigate".to_string() } else { raw_sub.clone() };
    if !SUPPORTED.contains(&sub.as_str()) {
        return Err(Failure::new(format!("Unknown browser subcommand: {raw_sub}")));
    }
    let mut id = None;
    let mut json_out = false;
    let mut params = BTreeMap::new();
    let mut positional: Vec<String> = Vec::new();
    let mut i = 1;
    while i < args.len() {
        let a = args[i].as_str();
        match a {
            "--id" => {
                i += 1;
                match args.get(i) {
                    Some(v) if !v.is_empty() => id = Some(v.clone()),
                    _ => return Err(Failure::new("--id needs a value")),
                }
            }
            "--json" => json_out = true,
            "--interactive-only" => {
                params.insert("interactive_only".into(), "true".into());
            }
            "--clear" => {
                params.insert("clear".into(), "true".into());
            }
            "--errors-only" => {
                params.insert("errors_only".into(), "true".into());
            }
            "--full-page" => {
                params.insert("full_page".into(), "true".into());
            }
            "--network-idle" => {
                params.insert("network_idle".into(), "true".into());
            }
            "--ephemeral" => {
                params.insert("ephemeral".into(), "true".into());
            }
            "--js" => {
                params.insert("force_js".into(), "true".into());
            }
            "--wait-ms" | "--ms" | "--timeout-ms" | "--max-elements" | "--text" | "--selector" | "--out" | "--ref" | "--px" => {
                let key = a[2..].replace('-', "_");
                i += 1;
                let v = args.get(i).ok_or_else(|| Failure::new(format!("{a} needs a value")))?;
                params.insert(key, v.clone());
            }
            _ => {
                if a.starts_with('-') {
                    return Err(Failure::new(format!("Unexpected flag: {a}")));
                }
                positional.push(a.to_string());
            }
        }
        i += 1;
    }
    match sub.as_str() {
        "navigate" => {
            if positional.len() != 1 {
                return Err(Failure::new("navigate expects exactly one URL"));
            }
            params.insert("url".into(), crate::open_url::web_url(&positional[0])?);
        }
        "click" | "hover" => {
            if positional.len() != 1 {
                return Err(Failure::new(format!("{sub} expects a ref (e.g. e1) or CSS selector")));
            }
            params.insert("target".into(), positional[0].clone());
        }
        "fill" | "select" => {
            if positional.len() != 2 {
                return Err(Failure::new(format!("{sub} expects <ref|selector> <value>")));
            }
            params.insert("target".into(), positional[0].clone());
            params.insert("value".into(), positional[1].clone());
        }
        "press" => {
            if positional.len() != 1 {
                return Err(Failure::new("press expects a key name (e.g. Enter, Tab, Escape, Cmd+A)"));
            }
            params.insert("key".into(), positional[0].clone());
        }
        "scroll" => {
            if positional.len() > 1 {
                return Err(Failure::new("scroll expects at most one direction (up|down|left|right|top|bottom)"));
            }
            let dir = match positional.first() {
                Some(d) => {
                    let lower = d.to_lowercase();
                    if !["up", "down", "left", "right", "top", "bottom"].contains(&lower.as_str()) {
                        return Err(Failure::new("scroll direction must be up, down, left, right, top, or bottom"));
                    }
                    lower
                }
                None => "down".into(),
            };
            params.insert("direction".into(), dir);
        }
        "eval" => {
            if positional.is_empty() {
                return Err(Failure::new("eval expects a JavaScript expression"));
            }
            params.insert("script".into(), positional.join(" "));
        }
        _ => {
            if let Some(p) = positional.first() {
                return Err(Failure::new(format!("Unexpected argument: {p}")));
            }
        }
    }
    Ok(Parsed { action: sub, id, json: json_out, params })
}

pub fn request_payload(parsed: &Parsed, env: &Env) -> Map<String, Value> {
    let mut payload = Map::new();
    payload.insert("op".into(), Value::from("browser"));
    payload.insert("action".into(), Value::from(parsed.action.clone()));
    if let Some(id) = &parsed.id {
        payload.insert("id".into(), Value::from(id.clone()));
    }
    if let Some(p) = env.get("FUGUE_PANE").filter(|s| !s.is_empty()) {
        payload.insert("block_id".into(), Value::from(if p.starts_with("block:") { p.clone() } else { format!("block:{p}") }));
    }
    if let Some(s) = env.get("FUGUE_SESSION").filter(|s| !s.is_empty()) {
        payload.insert("session_id".into(), Value::from(s.clone()));
    }
    for (k, v) in &parsed.params {
        payload.insert(k.clone(), Value::from(v.clone()));
    }
    payload
}

pub fn run(args: &[String], env: &Env) -> i32 {
    if args.is_empty() || args.iter().any(|a| a == "--help") || args.first().map(String::as_str) == Some("help") {
        println_out(BROWSER_HELP);
        return 0;
    }
    let parsed = match parse(args) {
        Ok(p) => p,
        Err(e) => {
            err(&format!("fugue browser: {}\n", e.message));
            return 2;
        }
    };
    let payload = request_payload(&parsed, env);
    let timeout = if let Some(ms) = parsed.params.get("timeout_ms").and_then(|r| r.parse::<i64>().ok()) {
        (ms / 1000 + 5).max(5) as u64
    } else if ["navigate", "wait", "reload"].contains(&parsed.action.as_str()) {
        30
    } else {
        15
    };
    match send_request(&payload, &crate::open_url::deck_socket_path(env), timeout) {
        Err(e) => {
            if parsed.json {
                print_json(&serde_json::json!({"ok": false, "error": e.message}));
            } else {
                err(&format!("fugue browser: {}\n", e.message));
            }
            1
        }
        Ok(response) => {
            let ok = response.get("ok").and_then(as_bool).unwrap_or(false);
            if parsed.json {
                print_json(&response);
            } else if ok {
                print_human(&parsed.action, &response);
            } else {
                err(&format!("fugue browser: {}\n", response.get("error").and_then(Value::as_str).unwrap_or("failed")));
            }
            if ok {
                0
            } else {
                1
            }
        }
    }
}

#[cfg(not(windows))]
fn is_socket(path: &str) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::FileTypeExt;
        std::fs::symlink_metadata(path).map(|m| m.file_type().is_socket()).unwrap_or(false)
    }
    #[cfg(not(unix))]
    {
        std::path::Path::new(path).exists()
    }
}

#[cfg(windows)]
pub fn send_request(payload: &Map<String, Value>, socket_path: &str, timeout_sec: u64) -> Result<Value> {
    let mut line = serde_json::to_vec(payload).map_err(|_| Failure::new("Invalid browser request"))?;
    line.push(b'\n');
    let reply = crate::open_url::exchange(&line, socket_path, Duration::from_secs(timeout_sec))
        .ok_or_else(|| Failure::new("Fugue Agents is not accepting browser requests"))?;
    serde_json::from_slice::<Value>(&reply).ok().filter(Value::is_object)
        .ok_or_else(|| Failure::new("Fugue Agents returned an unreadable reply"))
}

#[cfg(not(windows))]
pub fn send_request(payload: &Map<String, Value>, socket_path: &str, timeout_sec: u64) -> Result<Value> {
    if !is_socket(socket_path) {
        return Err(Failure::new(format!("Fugue Agents is not running (no {socket_path})")));
    }
    let mut stream = crate::open_url::connect_plain(socket_path, Duration::from_secs(timeout_sec))
        .ok_or_else(|| Failure::new("Fugue Agents is not accepting browser requests"))?;
    let mut line = json::to_string(&Value::Object(payload.clone()), false, json::Style::Serialization).into_bytes();
    line.push(b'\n');
    stream.write_all(&line).map_err(|_| Failure::new("failed writing request to Fugue Agents"))?;
    let mut data = Vec::new();
    let mut buf = [0u8; 8192];
    while data.len() < 8 * 1024 * 1024 {
        let n = stream.read(&mut buf).unwrap_or(0);
        if n == 0 {
            break;
        }
        data.extend_from_slice(&buf[..n]);
        if data.contains(&b'\n') {
            break;
        }
    }
    let unreadable = || Failure::new("Fugue Agents returned an unreadable reply");
    let nl = data.iter().position(|b| *b == b'\n').ok_or_else(unreadable)?;
    serde_json::from_slice::<Value>(&data[..nl]).ok().filter(Value::is_object).ok_or_else(unreadable)
}

fn print_json(value: &Value) {
    println_out(&json::to_string(value, false, json::Style::Serialization));
}

fn print_human(action: &str, response: &Value) {
    let s = |v: &Value, k: &str| v.get(k).and_then(Value::as_str).map(String::from);
    let entries = || -> Vec<Value> {
        match response.get("entries").and_then(Value::as_array) {
            Some(a) if a.iter().all(Value::is_object) => a.clone(),
            _ => vec![],
        }
    };
    match action {
        "snapshot" => match s(response, "snapshot") {
            Some(t) => println_out(&t),
            None => print_json(response),
        },
        "screenshot" => {
            let path = s(response, "path").unwrap_or_default();
            let w = response.get("width").and_then(as_int).unwrap_or(0);
            let h = response.get("height").and_then(as_int).unwrap_or(0);
            println_out(&format!("{path} ({w}x{h})"));
        }
        "eval" => {
            if let Some(value) = response.get("value") {
                match value {
                    Value::String(t) => println_out(t),
                    Value::Array(_) | Value::Object(_) => println_out(&json::to_string(value, false, json::Style::Serialization)),
                    other => println_out(&crate::failure::describe(other)),
                }
            }
        }
        "console" => {
            let e = entries();
            if e.is_empty() {
                println_out("(no console messages)");
            } else {
                for entry in e {
                    let level = s(&entry, "level").unwrap_or_else(|| "log".into()).to_uppercase();
                    println_out(&format!("[{level}] {}", s(&entry, "message").unwrap_or_default()));
                }
            }
        }
        "network" => {
            let e = entries();
            if e.is_empty() {
                println_out("(no network requests)");
            } else {
                for entry in e {
                    let method = s(&entry, "method").unwrap_or_else(|| "GET".into());
                    let status = entry.get("status").and_then(as_int).unwrap_or(0);
                    let ms = entry.get("duration_ms").and_then(as_int).unwrap_or(0);
                    let url = s(&entry, "url").unwrap_or_default();
                    let e = s(&entry, "error").unwrap_or_default();
                    let suffix = if e.is_empty() { String::new() } else { format!(" ({e})") };
                    println_out(&format!("{method} {status} {ms}ms {url}{suffix}"));
                }
            }
        }
        "ls" => {
            let pages = match response.get("pages").and_then(Value::as_array) {
                Some(a) if a.iter().all(Value::is_object) => a.clone(),
                _ => vec![],
            };
            if pages.is_empty() {
                println_out("(no open browser pages)");
            } else {
                for page in pages {
                    let id = s(&page, "id").unwrap_or_else(|| "default".into());
                    let mode = if page.get("ephemeral").and_then(as_bool) == Some(true) { " [ephemeral]" } else { "" };
                    println_out(&format!("{id}{mode}\t{}\t{}", s(&page, "url").unwrap_or_default(), s(&page, "title").unwrap_or_default()));
                }
            }
        }
        _ => {
            if let Some(m) = s(response, "message").filter(|m| !m.is_empty()) {
                println_out(&m);
            } else if let Some(u) = s(response, "url") {
                println_out(&u);
            } else {
                println_out("ok");
            }
        }
    }
}
