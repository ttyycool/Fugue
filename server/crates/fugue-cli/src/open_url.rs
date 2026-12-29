//! `fugue open URL` (`OpenURLCommand`): shows a page in the Fugue Agents side panel, or the default
//! browser when Deck is not open or will not show it.

use crate::failure::{Failure, Result};
use crate::help::OPEN_HELP;
use crate::json;
use crate::runner::{err, out, println_out};
use crate::state_dir::Env;
use serde_json::{json, Map, Value};
#[cfg(not(windows))]
use std::io::{Read, Write};
use std::time::Duration;

#[derive(Debug, Clone, PartialEq)]
pub struct Options {
    pub url: String,
    pub id: Option<String>,
    pub fallback: bool,
    pub json: bool,
}

/// Per-user Deck endpoint, or FUGUE_DECK_SOCKET for isolated clients.
pub fn deck_socket_path(env: &Env) -> String {
    env.get("FUGUE_DECK_SOCKET")
        .filter(|s| !s.is_empty())
        .cloned()
        .unwrap_or_else(|| {
            #[cfg(windows)]
            {
                let user = std::env::var("USERNAME").unwrap_or_else(|_| "user".into());
                format!(r"\\.\pipe\fugue-{user}-deck")
            }
            #[cfg(not(windows))]
            format!("{}/deck.sock", crate::client::directory())
        })
}

pub fn parse(args: &[String]) -> Result<Options> {
    let mut url = None;
    let mut id = None;
    let mut fallback = true;
    let mut json_out = false;
    let mut i = 0;
    while i < args.len() {
        let a = &args[i];
        match a.as_str() {
            "--id" => {
                i += 1;
                match args.get(i) {
                    Some(v) if !v.is_empty() => id = Some(v.clone()),
                    _ => return Err(Failure::new("--id needs a value")),
                }
            }
            "--no-fallback" => fallback = false,
            "--json" => json_out = true,
            _ => {
                if url.is_some() || a.starts_with('-') {
                    return Err(Failure::new(format!("Unexpected argument: {a}")));
                }
                url = Some(web_url(a)?);
            }
        }
        i += 1;
    }
    let url = url.ok_or_else(|| Failure::new("Give the URL to open"))?;
    Ok(Options { url, id, fallback, json: json_out })
}

/// http, https and file URLs (as `absoluteString`); a bare absolute path is a file URL.
pub fn web_url(raw: &str) -> Result<String> {
    if raw.starts_with('/') {
        return Ok(file_url(raw));
    }
    let invalid = || Failure::new(format!("Not an http, https or file URL: {raw}"));
    let (scheme, _) = raw.split_once(':').ok_or_else(invalid)?;
    let valid_scheme = !scheme.is_empty()
        && scheme.chars().next().is_some_and(|c| c.is_ascii_alphabetic())
        && scheme.chars().all(|c| c.is_ascii_alphanumeric() || "+-.".contains(c));
    if !valid_scheme || !["http", "https", "file"].contains(&scheme.to_lowercase().as_str()) {
        return Err(invalid());
    }
    Ok(encode_invalid(raw))
}

/// What `URL(string:)` keeps of a string: characters a URL cannot hold are percent-encoded.
fn encode_invalid(raw: &str) -> String {
    let mut out = String::new();
    for c in raw.chars() {
        if c.is_ascii_graphic() && !"\"<>\\^`{|}".contains(c) {
            out.push(c);
        } else {
            let mut buf = [0u8; 4];
            for b in c.encode_utf8(&mut buf).bytes() {
                out.push_str(&format!("%{b:02X}"));
            }
        }
    }
    out
}

/// `URL(fileURLWithPath:).absoluteString`: `file://` and the percent-encoded path, with a
/// trailing `/` for a directory.
pub fn file_url(path: &str) -> String {
    let mut encoded = String::from("file://");
    for b in path.bytes() {
        let c = b as char;
        if c.is_ascii_alphanumeric() || "-._~!$&'()*+,;=:@/".contains(c) {
            encoded.push(c);
        } else {
            encoded.push_str(&format!("%{b:02X}"));
        }
    }
    if !path.ends_with('/') && std::path::Path::new(path).is_dir() {
        encoded.push('/');
    }
    encoded
}

pub enum Outcome {
    Deck { shown: bool },
    Browser { reason: String },
    Failed { reason: String },
}

pub fn run(args: &[String], env: &Env) -> i32 {
    if args.iter().any(|a| a == "--help") {
        println_out(OPEN_HELP);
        return 0;
    }
    let options = match parse(args) {
        Ok(o) => o,
        Err(e) => {
            err(&format!("fugue: {}\n", e.message));
            return 1;
        }
    };
    match open(&options, env, &deck_socket_path(env), open_in_browser) {
        Outcome::Deck { shown } => {
            report(
                &options,
                true,
                Some("deck"),
                if shown {
                    "Opened in the Fugue Agents side panel."
                } else {
                    "Opened in the Fugue Agents side panel of this conversation; it shows when the user switches to it."
                },
            );
            0
        }
        Outcome::Browser { reason } => {
            report(&options, true, Some("browser"), &format!("Opened in the default browser ({reason})."));
            0
        }
        Outcome::Failed { reason } => {
            if options.json {
                report(&options, false, None, &reason);
            }
            err(&format!("fugue: {reason}\n"));
            1
        }
    }
}

fn open_in_browser(url: &str) -> bool {
    #[cfg(target_os = "macos")]
    let status = std::process::Command::new("/usr/bin/open").arg(url).status();
    #[cfg(windows)]
    let status = std::process::Command::new("cmd").args(["/C", "start", "", url]).status();
    #[cfg(not(any(target_os = "macos", windows)))]
    let status = std::process::Command::new("xdg-open").arg(url).status();
    status.map(|s| s.success()).unwrap_or(false)
}

pub fn open(options: &Options, env: &Env, socket_path: &str, browser: impl Fn(&str) -> bool) -> Outcome {
    let reason = match ask_deck(options, env, socket_path) {
        Ok(shown) => return Outcome::Deck { shown },
        Err(r) => r,
    };
    if !options.fallback {
        return Outcome::Failed { reason };
    }
    if browser(&options.url) {
        Outcome::Browser { reason }
    } else {
        Outcome::Failed { reason: format!("{reason}; the default browser did not open it either") }
    }
}

fn ask_deck(options: &Options, env: &Env, socket_path: &str) -> std::result::Result<bool, String> {
    let mut request = Map::new();
    request.insert("op".into(), Value::from("open_url"));
    request.insert("url".into(), Value::from(options.url.clone()));
    if let Some(id) = &options.id {
        request.insert("id".into(), Value::from(id.clone()));
    }
    if let Some(s) = env.get("FUGUE_SESSION").filter(|s| !s.is_empty()) {
        request.insert("session_id".into(), Value::from(s.clone()));
    }
    if let Some(p) = env.get("FUGUE_PANE").filter(|s| !s.is_empty()) {
        request.insert("block_id".into(), Value::from(if p.starts_with("block:") { p.clone() } else { format!("block:{p}") }));
    }
    let mut line = json::to_string(&Value::Object(request), false, json::Style::Serialization).into_bytes();
    line.push(b'\n');
    let reply = exchange(&line, socket_path, Duration::from_secs(3)).ok_or_else(|| "Fugue Agents is not open".to_string())?;
    let object: Value = serde_json::from_slice(&reply).ok().filter(Value::is_object).ok_or_else(|| "Fugue Agents gave no answer".to_string())?;
    if object.get("ok").and_then(crate::failure::as_bool) == Some(true) {
        return Ok(object.get("shown").and_then(crate::failure::as_bool).unwrap_or(true));
    }
    Err(object
        .get("error")
        .and_then(Value::as_str)
        .map(|e| format!("Fugue Agents: {e}"))
        .unwrap_or_else(|| "Fugue Agents did not show it".into()))
}

#[cfg(windows)]
pub fn exchange(line: &[u8], path: &str, timeout: Duration) -> Option<Vec<u8>> {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    use tokio::net::windows::named_pipe::ClientOptions;
    let name = path.strip_prefix(r"\\.\pipe\")?;
    if name.is_empty() || name.contains(['/', '\\', '\0']) { return None; }
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().ok()?;
    runtime.block_on(async {
        tokio::time::timeout(timeout, async {
            let mut pipe = loop {
                match ClientOptions::new().open(path) {
                    Ok(pipe) => break pipe,
                    Err(e) if e.raw_os_error() == Some(231) => tokio::time::sleep(Duration::from_millis(25)).await,
                    Err(_) => return None,
                }
            };
            pipe.write_all(line).await.ok()?;
            let mut data = Vec::new();
            BufReader::new(pipe.take(8 * 1024 * 1024)).read_until(b'\n', &mut data).await.ok()?;
            (data.pop() == Some(b'\n')).then_some(data)
        }).await.ok().flatten()
    })
}

/// One line out, one line back; None when nothing (of this user's) listens there.
#[cfg(not(windows))]
pub fn exchange(line: &[u8], socket_path: &str, timeout: Duration) -> Option<Vec<u8>> {
    if !crate::client::owned(socket_path, crate::client::Kind::Socket, false) {
        return None;
    }
    let mut stream = connect_plain(socket_path, timeout)?;
    stream.write_all(line).ok()?;
    let mut reply = Vec::new();
    let mut buffer = [0u8; 4096];
    while reply.len() < 65_536 {
        let n = stream.read(&mut buffer).unwrap_or(0);
        if n == 0 {
            break;
        }
        reply.extend_from_slice(&buffer[..n]);
        if let Some(pos) = reply.iter().position(|b| *b == b'\n') {
            reply.truncate(pos);
            return Some(reply);
        }
    }
    (!reply.is_empty()).then_some(reply)
}

/// A connection without the control socket's peer check (Deck's socket is checked by owner).
#[cfg(not(windows))]
pub fn connect_plain(path: &str, timeout: Duration) -> Option<Box<dyn crate::client::Stream>> {
    #[cfg(unix)]
    {
        let stream = std::os::unix::net::UnixStream::connect(path).ok()?;
        let _ = stream.set_read_timeout(Some(timeout));
        let _ = stream.set_write_timeout(Some(timeout));
        Some(Box::new(stream))
    }
    #[cfg(not(unix))]
    {
        let _ = timeout;
        std::fs::OpenOptions::new().read(true).write(true).open(path).ok().map(|f| Box::new(f) as Box<dyn crate::client::Stream>)
    }
}

fn report(options: &Options, ok: bool, opened_in: Option<&str>, message: &str) {
    if options.json {
        let mut value = json!({"ok": ok, "url": options.url});
        match opened_in {
            Some(o) => value["opened_in"] = Value::from(o),
            None => value["error"] = Value::from(message),
        }
        out(&format!("{}\n", json::to_string(&value, false, json::Style::Serialization)));
    } else {
        println_out(message);
    }
}

#[cfg(all(windows, test))]
mod tests {
    use super::*;

    #[test]
    fn deck_endpoint_is_local_and_supports_an_isolated_instance() {
        let mut env = Env::default();
        let normal = deck_socket_path(&env);
        assert!(normal.starts_with(r"\\.\pipe\fugue-") && normal.ends_with("-deck"));
        let custom = r"\\.\pipe\fugue-isolated";
        env.insert("FUGUE_DECK_SOCKET".into(), custom.into());
        assert_eq!(deck_socket_path(&env), custom);
        for invalid in [r"\\host\pipe\deck", r"D:\file", r"\\.\pipe\folder\file"] {
            assert!(exchange(b"{}\n", invalid, Duration::from_secs(1)).is_none());
        }
    }
}
