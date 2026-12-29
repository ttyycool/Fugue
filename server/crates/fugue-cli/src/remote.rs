//! `fugue --host NAME COMMAND …` and `fugue remote add|ls|rm` (`RemoteHostCommand`,
//! `LocalServerRegistry`): the same commands, run on another machine's fugue-server.
//!
//! Hosts live in this machine's fugue-server (`remote_hosts.v1`); without one, in
//! `~/.config/fugue/remotes.json`. A connected peer of this machine's server (`peer.list`, such
//! as the Mac whose Fugue Agents registered as `mac` with a devbox's server) is tried first.

use crate::failure::{Failure, Result};
use crate::framed;
use crate::help::REMOTE_HELP;
use crate::json;
use crate::parser::{self, Automation, Invocation, Output, Stdin};
use crate::request::{Request, PANE_ENV, PROTOCOL_VERSION, SOCKET_ENV};
use crate::runner::{err, error_json, out, println_out, write_json};
use crate::state_dir::Env;
use serde_json::{json, Map, Value};
use std::time::Duration;

#[derive(Debug, Clone, PartialEq)]
pub struct Host {
    pub name: String,
    pub url: String,
    pub token: String,
    /// `deck` for hosts Fugue Agents saved, `server` for the registry's.
    pub source: Option<String>,
    /// `unixSocket` for a socket host the registry keeps (reached directly).
    pub kind: String,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SavedHost {
    pub id: String,
    pub cli_name: String,
    pub name: String,
    pub address: String,
    pub kind: String,
    pub token: String,
    pub has_token: bool,
}

pub fn config_path(env: &Env) -> String {
    if let Some(explicit) = env.get("FUGUE_REMOTES_FILE").filter(|s| !s.is_empty()) {
        return explicit.clone();
    }
    let base = env
        .get("XDG_CONFIG_HOME")
        .filter(|s| !s.is_empty())
        .cloned()
        .unwrap_or_else(|| format!("{}/.config", crate::state_dir::effective_home().to_string_lossy()));
    format!("{base}/fugue/remotes.json")
}

pub fn is_valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.chars().count() <= 32
        && name.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || "-_.".contains(c))
}

pub fn load_hosts(env: &Env) -> Result<Vec<Host>> {
    let path = config_path(env);
    let Ok(data) = std::fs::read(&path) else { return Ok(vec![]) };
    let corrupt = || Failure::new(format!("Cannot read {path}: The data couldn’t be read because it isn’t in the correct format."));
    let missing = || Failure::new(format!("Cannot read {path}: The data couldn’t be read because it is missing."));
    let value: Value = serde_json::from_slice(&data).map_err(|_| corrupt())?;
    let hosts = value.get("hosts").ok_or_else(missing)?.as_array().ok_or_else(corrupt)?;
    let mut out = Vec::new();
    for h in hosts {
        let get = |k: &str| -> Result<String> {
            match h.get(k) {
                Some(Value::String(s)) => Ok(s.clone()),
                Some(_) => Err(corrupt()),
                None => Err(missing()),
            }
        };
        out.push(Host {
            name: get("name")?,
            url: get("url")?,
            token: get("token")?,
            source: h.get("source").and_then(Value::as_str).map(String::from),
            kind: String::new(),
        });
    }
    Ok(out)
}

pub fn save_hosts(hosts: &[Host], env: &Env) -> Result<()> {
    let path = config_path(env);
    let dir = std::path::Path::new(&path).parent().map(|p| p.to_path_buf()).unwrap_or_default();
    std::fs::create_dir_all(&dir).map_err(|e| Failure::new(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700));
    }
    let mut sorted = hosts.to_vec();
    sorted.sort_by(|a, b| a.name.cmp(&b.name));
    let rows: Vec<Value> = sorted
        .iter()
        .map(|h| {
            let mut m = Map::new();
            m.insert("name".into(), Value::from(h.name.clone()));
            m.insert("url".into(), Value::from(h.url.clone()));
            m.insert("token".into(), Value::from(h.token.clone()));
            if let Some(s) = &h.source {
                m.insert("source".into(), Value::from(s.clone()));
            }
            Value::Object(m)
        })
        .collect();
    let data = json::to_string(&json!({ "hosts": rows }), true, json::Style::EncoderEscapingSlashes);
    let temp = format!("{path}.tmp-{}", std::process::id());
    let write = || -> std::io::Result<()> {
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        use std::io::Write;
        opts.open(&temp)?.write_all(data.as_bytes())
    };
    if write().is_err() {
        return Err(Failure::new(format!("Cannot write {path}")));
    }
    if std::fs::rename(&temp, &path).is_err() {
        let _ = std::fs::remove_file(&temp);
        return Err(Failure::new(format!("Cannot write {path}")));
    }
    Ok(())
}

// MARK: - The local server's registry

fn registry_call(method: &str, params: Value, env: &Env) -> Result<Option<Value>> {
    match framed::local_call(env, method, params) {
        Ok(v) => Ok(v.map(|v| if v.is_object() { v } else { json!({}) })),
        Err(f) if f.message.starts_with("method_not_found") => Ok(None),
        Err(f) => Err(f),
    }
}

fn saved_host(value: Option<&Value>) -> Option<SavedHost> {
    let h = value?.as_object()?;
    let id = h.get("id")?.as_str()?.to_string();
    let s = |k: &str| h.get(k).and_then(Value::as_str).unwrap_or("").to_string();
    Some(SavedHost {
        id,
        cli_name: s("cli_name"),
        name: s("name"),
        address: s("address"),
        kind: s("kind"),
        token: s("token"),
        has_token: h.get("has_token").and_then(Value::as_bool).unwrap_or(false),
    })
}

/// `Some(Some(host))`, `Some(None)` when the registry has no such host, None without a registry.
pub fn registry_resolve(name: &str, env: &Env) -> Result<Option<Option<SavedHost>>> {
    match registry_call("remote_hosts.resolve", json!({ "name": name }), env) {
        Ok(None) => Ok(None),
        Ok(Some(reply)) => Ok(Some(saved_host(reply.get("host")))),
        Err(f) if f.message.starts_with("not_found") => Ok(Some(None)),
        Err(f) => Err(f),
    }
}

pub fn registry_list(env: &Env) -> Result<Option<Vec<SavedHost>>> {
    let Some(reply) = registry_call("remote_hosts.list", json!({}), env)? else { return Ok(None) };
    Ok(Some(reply.get("hosts").and_then(Value::as_array).map(|a| a.iter().filter_map(|h| saved_host(Some(h))).collect()).unwrap_or_default()))
}

fn registry_add(name: &str, address: &str, token: Option<&str>, env: &Env) -> Result<Option<SavedHost>> {
    let mut params = json!({ "name": name, "address": address });
    if let Some(t) = token.filter(|t| !t.is_empty()) {
        params["token"] = Value::from(t);
    }
    let Some(reply) = registry_call("remote_hosts.add", params, env)? else { return Ok(None) };
    Ok(saved_host(reply.get("host")))
}

fn registry_remove(id: &str, env: &Env) -> Result<Option<bool>> {
    let Some(reply) = registry_call("remote_hosts.remove", json!({ "id": id }), env)? else { return Ok(None) };
    Ok(Some(reply.get("removed").and_then(Value::as_bool).unwrap_or(false)))
}

/// `--host NAME`: the registry's host first, then `remotes.json`.
pub fn host_named(name: &str, env: &Env) -> Result<Host> {
    let mut known: Vec<String> = Vec::new();
    if let Some(answer) = registry_resolve(name, env)? {
        if let Some(saved) = answer {
            match saved.kind.as_str() {
                "http" | "https" | "unixSocket" => {}
                kind => {
                    return Err(Failure::new(format!(
                        "'{name}' is {} host; --host reaches HTTP(S) and relay hosts (connect it in Fugue)",
                        if kind == "ssh" { "an ssh://" } else { "a socket" }
                    )))
                }
            }
            return Ok(Host { name: saved.cli_name, url: saved.address, token: saved.token, source: Some("server".into()), kind: saved.kind });
        }
        if let Ok(Some(list)) = registry_list(env) {
            known.extend(list.into_iter().map(|h| h.cli_name));
        }
    }
    let hosts = load_hosts(env)?;
    if let Some(found) = hosts.iter().find(|h| h.name == name) {
        return Ok(found.clone());
    }
    known.extend(hosts.into_iter().map(|h| h.name));
    known.sort();
    known.dedup();
    let names = known.join(", ");
    Err(Failure::new(format!(
        "No saved host named '{name}'{}",
        if names.is_empty() { "; add one with `fugue remote add NAME URL --token TOKEN`".to_string() } else { format!(" (saved: {names})") }
    )))
}

// MARK: - `fugue remote …`

pub fn run_remote(args: &[String], env: &Env) -> i32 {
    match remote_command(args, env) {
        Ok(code) => code,
        Err(e) => {
            err(&format!("fugue: {}\n", e.message));
            1
        }
    }
}

fn remote_command(args: &[String], env: &Env) -> Result<i32> {
    let Some(sub) = args.first().filter(|s| !["--help", "-h", "help"].contains(&s.as_str())) else {
        println_out(REMOTE_HELP);
        return Ok(0);
    };
    let mut rest: Vec<String> = args[1..].to_vec();
    let json_out = rest.iter().any(|a| a == "--json");
    rest.retain(|a| a != "--json");
    match sub.as_str() {
        "add" => {
            let mut token: Option<String> = None;
            if let Some(i) = rest.iter().position(|a| a == "--token") {
                if i + 1 >= rest.len() {
                    return Err(Failure::new("--token needs a value"));
                }
                token = Some(rest[i + 1].clone());
                rest.drain(i..=i + 1);
            }
            if rest.len() != 2 {
                return Err(Failure::new("Use: fugue remote add NAME URL [--token TOKEN]"));
            }
            let name = rest[0].clone();
            if !is_valid_name(&name) {
                return Err(Failure::new("A host name is 1-32 characters of a-z, 0-9, '-', '_' or '.'"));
            }
            let (url, url_token) = split_token(&rest[1])?;
            let effective = token.clone().or(url_token.clone());
            if let Some(saved) = registry_add(&name, &url, effective.as_deref(), env)? {
                if json_out {
                    write_json(&json!({"ok": true, "name": saved.cli_name, "url": saved.address, "id": saved.id}), true);
                } else {
                    println_out(&format!("Saved {} ({})", saved.cli_name, saved.address));
                }
                return Ok(0);
            }
            let mut hosts = load_hosts(env)?;
            hosts.retain(|h| h.name != name);
            hosts.push(Host { name: name.clone(), url: url.clone(), token: effective.unwrap_or_default(), source: None, kind: String::new() });
            save_hosts(&hosts, env)?;
            if json_out {
                write_json(&json!({"ok": true, "name": name, "url": url}), true);
            } else {
                println_out(&format!("Saved {name} ({url})"));
            }
        }
        "ls" | "list" => {
            if let Some(extra) = rest.first() {
                return Err(Failure::new(format!("Unexpected argument: {extra}")));
            }
            if let Some(saved) = registry_list(env)? {
                if json_out {
                    let rows: Vec<Value> = saved
                        .iter()
                        .map(|h| json!({"name": h.cli_name, "label": h.name, "url": h.address, "kind": h.kind, "has_token": h.has_token, "source": "server", "id": h.id}))
                        .collect();
                    write_json(&json!({"ok": true, "hosts": rows}), true);
                } else {
                    for h in &saved {
                        let mut notes = Vec::new();
                        if !(h.has_token || (h.kind != "http" && h.kind != "https")) {
                            notes.push("no token".to_string());
                        }
                        if h.name != h.cli_name {
                            notes.push(h.name.clone());
                        }
                        let mut parts = vec![h.cli_name.clone(), h.address.clone()];
                        if !notes.is_empty() {
                            parts.push(format!("({})", notes.join(", ")));
                        }
                        println_out(&parts.join("  "));
                    }
                }
                return Ok(0);
            }
            let hosts = load_hosts(env)?;
            if json_out {
                let rows: Vec<Value> = hosts
                    .iter()
                    .map(|h| json!({"name": h.name, "url": h.url, "has_token": !h.token.is_empty(), "source": h.source.clone().unwrap_or_else(|| "cli".into())}))
                    .collect();
                write_json(&json!({"ok": true, "hosts": rows}), true);
            } else {
                for h in &hosts {
                    let mut notes = Vec::new();
                    if h.token.is_empty() {
                        notes.push("no token");
                    }
                    if h.source.as_deref() == Some("deck") {
                        notes.push("from Fugue Agents");
                    }
                    let mut parts = vec![h.name.clone(), h.url.clone()];
                    if !notes.is_empty() {
                        parts.push(format!("({})", notes.join(", ")));
                    }
                    println_out(&parts.join("  "));
                }
            }
        }
        "rm" | "remove" => {
            if rest.len() != 1 {
                return Err(Failure::new("Use: fugue remote rm NAME"));
            }
            if let Some(Some(saved)) = registry_resolve(&rest[0], env)? {
                if registry_remove(&saved.id, env)? == Some(true) {
                    if json_out {
                        write_json(&json!({"ok": true}), true);
                    }
                    return Ok(0);
                }
            }
            let mut hosts = load_hosts(env)?;
            if !hosts.iter().any(|h| h.name == rest[0]) {
                return Err(Failure::new(format!("No saved host named '{}'", rest[0])));
            }
            hosts.retain(|h| h.name != rest[0]);
            save_hosts(&hosts, env)?;
            if json_out {
                write_json(&json!({"ok": true}), true);
            }
        }
        other => return Err(Failure::new(format!("Unknown remote command: {other}\n\n{REMOTE_HELP}"))),
    }
    Ok(0)
}

/// A pasted address without its `?token=`, and the token.
pub fn split_token(raw: &str) -> Result<(String, Option<String>)> {
    let trimmed = raw.trim();
    let not_address = || Failure::new(format!("Not a server address: {raw}"));
    let text = if trimmed.contains("://") { trimmed.to_string() } else { format!("http://{trimmed}") };
    let (scheme, rest) = text.split_once("://").ok_or_else(not_address)?;
    if !["http", "https", "ws", "wss"].contains(&scheme.to_lowercase().as_str()) {
        return Err(not_address());
    }
    let (before_fragment, fragment) = match rest.split_once('#') {
        Some((a, b)) => (a, Some(b)),
        None => (rest, None),
    };
    let (before_query, query) = match before_fragment.split_once('?') {
        Some((a, b)) => (a, Some(b)),
        None => (before_fragment, None),
    };
    let authority = before_query.split('/').next().unwrap_or("");
    let host_port = authority.rsplit('@').next().unwrap_or("");
    let host = if host_port.starts_with('[') {
        host_port.split(']').next().unwrap_or("").trim_start_matches('[')
    } else {
        host_port.split(':').next().unwrap_or("")
    };
    if host.is_empty() || authority.contains(' ') {
        return Err(not_address());
    }
    let mut token = None;
    let mut kept: Vec<&str> = Vec::new();
    if let Some(q) = query {
        for item in q.split('&') {
            let (k, v) = item.split_once('=').unwrap_or((item, ""));
            if k == "token" {
                if token.is_none() {
                    token = Some(percent_decode_query(v));
                }
            } else {
                kept.push(item);
            }
        }
    }
    let mut url = format!("{scheme}://{before_query}");
    if query.is_some() && !kept.is_empty() {
        url.push('?');
        url.push_str(&kept.join("&"));
    }
    if let Some(f) = fragment {
        url.push('#');
        url.push_str(f);
    }
    Ok((url, token))
}

fn percent_decode_query(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(b) = u8::from_str_radix(&s[i + 1..i + 3], 16) {
                out.push(b);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

// MARK: - `--host NAME`

/// Removes `--host NAME` / `--host=NAME` (before any `--`).
pub fn extract_host_flag(args: &[String]) -> Result<(Option<String>, Vec<String>)> {
    let mut host = None;
    let mut rest = Vec::new();
    let mut i = 0;
    while i < args.len() {
        let a = &args[i];
        if a == "--" {
            rest.extend(args[i..].iter().cloned());
            break;
        }
        if a == "--host" {
            match args.get(i + 1) {
                Some(v) if !v.is_empty() => host = Some(v.clone()),
                _ => return Err(Failure::new("--host needs a host name")),
            }
            i += 2;
            continue;
        }
        if let Some(v) = a.strip_prefix("--host=") {
            if v.is_empty() {
                return Err(Failure::new("--host needs a host name"));
            }
            host = Some(v.to_string());
            i += 1;
            continue;
        }
        rest.push(a.clone());
        i += 1;
    }
    Ok((host, rest))
}

/// The op requests a parsed command sends, or a failure for commands that only run locally.
pub fn requests_for(inv: &Invocation) -> Result<Vec<Request>> {
    let requests: Vec<Request> = match &inv.automation {
        None => vec![inv.request.clone()],
        Some(Automation::Requests(list)) => {
            let mut r: Vec<Request> = inv
                .sessions
                .iter()
                .map(|s| {
                    let mut a = Map::new();
                    a.insert("session_id".into(), Value::from(s.clone()));
                    Request::call("session.destroy", a)
                })
                .collect();
            r.extend(list.iter().cloned());
            r
        }
        Some(Automation::Api { method, args, .. }) => vec![Request::call(method, args.clone())],
        Some(_) => return Err(Failure::new("This command only runs on this Mac, not with --host")),
    };
    if let Some(local) = requests.iter().find(|r| ["events", "web", "feishu", "actions", "do"].contains(&r.op.as_str())) {
        return Err(Failure::new(format!("'{}' only runs on this Mac, not with --host", local.op)));
    }
    if let Some(typing) = requests.iter().find(|r| ["send", "send-key"].contains(&r.op.as_str()) && r.block.is_none()) {
        return Err(Failure::new(format!("With --host, {} needs -b BLOCK (ids: `fugue --host NAME block ls`)", typing.op)));
    }
    Ok(requests)
}

/// Where `--host NAME` sends its requests.
enum Link {
    /// A peer connected to this machine's server, through `peer.call`.
    Peer(String),
    /// A saved host's socket.
    Socket(framed::FramedSocket, String),
    /// A saved host's WebSocket.
    Ws(WsClient),
}

impl Link {
    fn control(&mut self, request: &Request, env: &Env) -> Result<Value> {
        match self {
            Link::Peer(peer) => {
                let reply = framed::local_call(env, "peer.call", json!({ "peer": peer, "request": request.to_value() }))?
                    .ok_or_else(|| Failure::new("fugue-server is not running"))?;
                Ok(if reply.is_object() { reply } else { json!({}) })
            }
            Link::Socket(socket, name) => match socket.rpc("control", json!({ "request": request.to_value() })) {
                Ok(v) => Ok(if v.is_object() { v } else { json!({}) }),
                Err(framed::RpcError::Refused(f)) => Err(f),
                Err(framed::RpcError::Unavailable) => Err(Failure::new(format!("{name} closed the connection"))),
            },
            Link::Ws(ws) => ws.control(request),
        }
    }
}

/// A connected peer named `name` on this machine's server.
fn peer_named(name: &str, env: &Env) -> bool {
    match framed::local_call(env, "peer.list", json!({})) {
        Ok(Some(v)) => v.get("peers").and_then(Value::as_array).is_some_and(|p| p.iter().any(|x| x.as_str() == Some(name))),
        _ => false,
    }
}

pub fn run(name: &str, args: &[String], env: &Env) -> i32 {
    if args.is_empty() || args.iter().any(|a| a == "--help") || args == ["help"] {
        println_out(REMOTE_HELP);
        return 0;
    }
    let mut json_out = args.iter().any(|a| a == "--json");
    let result = (|| -> Result<()> {
        let mut remote_env = env.clone();
        remote_env.remove(PANE_ENV);
        remote_env.remove(SOCKET_ENV);
        // A saved host first; a connected peer of this machine's server (a devbox's `mac`) when
        // no host has that name.
        let host = match host_named(name, env) {
            Ok(h) => Some(h),
            Err(f) if f.message.starts_with("No saved host named") && peer_named(name, env) => None,
            Err(f) => return Err(f),
        };
        let inv = parser::parse(args, &remote_env, &Stdin::real())?;
        json_out = inv.json;
        let requests = requests_for(&inv)?;
        let mut link = match host {
            None => Link::Peer(name.to_string()),
            Some(h) if h.kind == "unixSocket" => {
                let socket = framed::FramedSocket::open(&h.url, Duration::from_secs(30))
                    .ok_or_else(|| Failure::new(format!("Cannot reach {} ({}): nothing listens there", h.name, h.url)))?;
                Link::Socket(socket, h.name)
            }
            Some(h) => Link::Ws(WsClient::open(&h)?),
        };
        for request in &requests {
            let mut value = link.control(request, env)?;
            if inv.enter && inv.automation.is_none() {
                crate::runner::press_enter_after(request, |r| link.control(r, env).map(|_| ()))?;
            }
            if inv.automation.is_some() {
                if let Some(Automation::Api { output, .. }) = &inv.automation {
                    if *output != Output::Quiet || inv.json {
                        write_json(value.get("result").unwrap_or(&Value::Null), true);
                    }
                }
                continue;
            }
            if let Some(m) = value.as_object_mut() {
                m.insert("ok".into(), Value::Bool(true));
                m.insert("protocol".into(), Value::from(PROTOCOL_VERSION));
            }
            crate::runner::emit(value, &inv)?;
        }
        Ok(())
    })();
    match result {
        Ok(()) => 0,
        Err(f) => {
            if json_out {
                out(&format!("{}\n", error_json(&f)));
            } else {
                err(&format!("fugue: {}\n", f.message));
            }
            1
        }
    }
}

pub const REMOTE_TIMEOUT: Duration = Duration::from_secs(30);

/// `ws(s)://…/v1/ws?token=…` from a saved address (http, https, ws, wss; relay `/t/<id>` kept).
pub fn web_socket_url(raw: &str, token: &str) -> Result<String> {
    let (base, url_token) = split_token(raw)?;
    let (scheme, rest) = base.split_once("://").ok_or_else(|| Failure::new(format!("Not a server address: {raw}")))?;
    let scheme = match scheme.to_lowercase().as_str() {
        "https" | "wss" => "wss",
        _ => "ws",
    };
    let rest = rest.split('#').next().unwrap_or("");
    let (before_query, _) = rest.split_once('?').unwrap_or((rest, ""));
    let (authority, path) = match before_query.find('/') {
        Some(i) => (&before_query[..i], &before_query[i..]),
        None => (before_query, ""),
    };
    let mut path = path.to_string();
    while path.ends_with('/') {
        path.pop();
    }
    for suffix in ["/v1/ws", "/mobile"] {
        if path.ends_with(suffix) {
            path.truncate(path.len() - suffix.len());
        }
    }
    let effective = if token.is_empty() { url_token.unwrap_or_default() } else { token.to_string() };
    let mut url = format!("{scheme}://{authority}{path}/v1/ws");
    if !effective.is_empty() {
        url.push_str(&format!("?token={}", query_encode(&effective)));
    }
    Ok(url)
}

fn query_encode(raw: &str) -> String {
    raw.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' | b'!' | b'$' | b'\'' | b'(' | b')' | b'*' | b',' | b';' | b':' | b'@' | b'/' | b'?' => (b as char).to_string(),
            _ => format!("%{b:02X}"),
        })
        .collect()
}

type WsStream = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

/// A short-lived WebSocket connection to a fugue-server.
pub struct WsClient {
    runtime: tokio::runtime::Runtime,
    ws: WsStream,
    name: String,
    url: String,
    next_id: u64,
}

impl WsClient {
    pub fn open(host: &Host) -> Result<Self> {
        let url = web_socket_url(&host.url, &host.token)?;
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|e| Failure::new(e.to_string()))?;
        let unreachable = |e: &dyn std::fmt::Display| Failure::new(format!("Cannot reach {} ({}): {e}", host.name, host.url));
        let ws = runtime.block_on(async {
            use tokio_tungstenite::tungstenite::client::IntoClientRequest;
            use tokio_tungstenite::tungstenite::http::HeaderValue;
            let mut request = url.as_str().into_client_request().map_err(|e| unreachable(&e))?;
            if !host.token.is_empty() {
                if let Ok(v) = HeaderValue::from_str(&format!("Bearer {}", host.token)) {
                    request.headers_mut().insert("Authorization", v);
                }
            }
            match tokio::time::timeout(REMOTE_TIMEOUT, tokio_tungstenite::connect_async(request)).await {
                Err(_) => Err(Failure::new(format!("{} did not answer in {}s", host.name, REMOTE_TIMEOUT.as_secs()))),
                Ok(Err(e)) => Err(unreachable(&e)),
                Ok(Ok((ws, _))) => Ok(ws),
            }
        })?;
        Ok(WsClient { runtime, ws, name: host.name.clone(), url: host.url.clone(), next_id: 0 })
    }

    pub fn rpc(&mut self, method: &str, params: Value) -> Result<Value> {
        use futures_util::{SinkExt, StreamExt};
        use tokio_tungstenite::tungstenite::Message;
        self.next_id += 1;
        let id = format!("cli{}", self.next_id);
        let body = serde_json::to_vec(&json!({ "id": id, "method": method, "params": params })).unwrap_or_default();
        let frame = framed::encode_frame(framed::KIND_REQUEST, &body);
        let (name, url) = (self.name.clone(), self.url.clone());
        let ws = &mut self.ws;
        self.runtime.block_on(async move {
            let unreachable = |e: &dyn std::fmt::Display| Failure::new(format!("Cannot reach {name} ({url}): {e}"));
            ws.send(Message::Binary(frame.into())).await.map_err(|e| unreachable(&e))?;
            let wait = async {
                while let Some(msg) = ws.next().await {
                    let msg = msg.map_err(|e| unreachable(&e))?;
                    let Message::Binary(data) = msg else { continue };
                    let Some((kind, payload)) = framed::decode_frame(&data) else { continue };
                    if kind != framed::KIND_RESPONSE {
                        continue;
                    }
                    let Ok(reply) = serde_json::from_slice::<Value>(payload) else { continue };
                    if reply.get("id").and_then(Value::as_str) != Some(id.as_str()) {
                        continue;
                    }
                    if reply.get("ok").and_then(Value::as_bool) == Some(true) {
                        return Ok(reply.get("result").cloned().unwrap_or(Value::Null));
                    }
                    let message = reply.get("error").and_then(Value::as_str).map(String::from).unwrap_or_else(|| format!("The request failed on {name}"));
                    return Err(Failure::new(message));
                }
                Err(unreachable(&"the server closed the connection"))
            };
            match tokio::time::timeout(REMOTE_TIMEOUT, wait).await {
                Ok(r) => r,
                Err(_) => Err(Failure::new(format!("{name} did not answer in {}s", REMOTE_TIMEOUT.as_secs()))),
            }
        })
    }

    /// One op request on the host. Servers older than the `control` method still answer `ls`,
    /// `capture`, `send` and `send-key` through their terminal methods.
    pub fn control(&mut self, request: &Request) -> Result<Value> {
        match self.rpc("control", json!({ "request": request.to_value() })) {
            Ok(v) => Ok(if v.is_object() { v } else { json!({}) }),
            Err(f) if f.message.starts_with("method_not_found") => self.legacy(request),
            Err(f) => Err(f),
        }
    }

    fn legacy(&mut self, request: &Request) -> Result<Value> {
        let name = self.name.clone();
        let block = || request.block.clone().ok_or_else(|| Failure::new(format!("{name} runs an older fugue-server: pass -b BLOCK")));
        match request.op.as_str() {
            "list" => {
                let v = self.rpc("session.list", json!({}))?;
                Ok(if v.is_object() { v } else { json!({}) })
            }
            "capture" => {
                let b = block()?;
                let result = self.rpc("block.capture", json!({"block_id": b, "format": "text"}))?;
                Ok(json!({"block_id": request.block.clone().unwrap_or_default(), "text": result.get("output").and_then(Value::as_str).unwrap_or("")}))
            }
            "send" => {
                let b = block()?;
                self.rpc("block.write", json!({"block_id": b, "data": request.text.clone().unwrap_or_default()}))?;
                Ok(json!({"block_id": request.block.clone().unwrap_or_default()}))
            }
            "send-key" => {
                let b = block()?;
                let key = request.text.clone().unwrap_or_default().to_lowercase();
                let data = match key.as_str() {
                    "enter" | "return" => "\r",
                    "tab" => "\t",
                    "escape" | "esc" => "\u{1b}",
                    "backspace" => "\u{7f}",
                    "space" => " ",
                    "up" => "\u{1b}[A",
                    "down" => "\u{1b}[B",
                    "right" => "\u{1b}[C",
                    "left" => "\u{1b}[D",
                    "ctrl+c" => "\u{03}",
                    "ctrl+d" => "\u{04}",
                    "ctrl+z" => "\u{1a}",
                    "ctrl+l" => "\u{0c}",
                    other => other,
                }
                .to_string();
                self.rpc("block.write", json!({"block_id": b, "data": data}))?;
                Ok(json!({"block_id": request.block.clone().unwrap_or_default()}))
            }
            op => Err(Failure::new(format!("{name} runs an older fugue-server without '{op}'; update it"))),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tokens_come_out_of_pasted_addresses() {
        assert_eq!(split_token("devbox:8765/?token=abc").unwrap(), ("http://devbox:8765/".to_string(), Some("abc".to_string())));
        assert_eq!(split_token("https://r.example/t/x?a=1&token=t").unwrap(), ("https://r.example/t/x?a=1".to_string(), Some("t".to_string())));
        assert!(split_token("ftp://x").is_err());
        assert_eq!(web_socket_url("https://r.example/t/x/mobile", "tok").unwrap(), "wss://r.example/t/x/v1/ws?token=tok");
        assert_eq!(web_socket_url("devbox:8765", "").unwrap(), "ws://devbox:8765/v1/ws");
    }

    #[test]
    fn host_flag_is_taken_out_before_the_double_dash() {
        let a = |s: &[&str]| s.iter().map(|x| x.to_string()).collect::<Vec<_>>();
        assert_eq!(extract_host_flag(&a(&["--host", "box", "ls"])).unwrap(), (Some("box".into()), a(&["ls"])));
        assert_eq!(extract_host_flag(&a(&["run", "--", "--host", "x"])).unwrap(), (None, a(&["run", "--", "--host", "x"])));
        assert!(extract_host_flag(&a(&["--host="])).is_err());
    }
}
