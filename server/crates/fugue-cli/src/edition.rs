//! Commands of the fugue-server edition of the CLI (Linux and Windows devboxes, `fugue-server
//! ctl`), which the Swift CLI did not have:
//!
//! - `peers`: peers connected to this machine's server, usable with `--host`;
//! - `hosts`: the saved remote hosts usable with `--host`;
//! - `pairing`: the link and token another machine uses to connect to this server;
//! - `__internal agent-hook --agent A --event Stop`: what installed turn hooks run;
//! - outside a Fugue app bundle (no packaged guide), `__internal session-start`, `__internal skill`
//!   and `skill show` answer from this machine's server instead of the app's guide.

use crate::failure::{Failure, Result};
use crate::framed;
use crate::json;
use crate::runner::{err, error_json, out, println_out};
use crate::state_dir::{BundleInfo, Env};
use serde_json::{json, Value};

/// Runs `args` when they are one of these commands; None otherwise.
pub fn try_run(args: &[String], env: &Env, bundle: &BundleInfo) -> Option<i32> {
    let first = args.first().map(String::as_str)?;
    match first {
        "peers" | "hosts" | "pairing" => Some(server_command(first, &args[1..], env)),
        "__internal" => {
            let mut rest: Vec<String> = args[1..].to_vec();
            // A trailing `# marker` (how Fugue recognises its hook entries) is not an argument
            // where `#` is no comment (cmd.exe).
            if let Some(hash) = rest.iter().position(|a| a == "#" || a.starts_with("# ")) {
                rest.truncate(hash);
            }
            let command = rest.first().cloned().unwrap_or_default();
            let flags = &rest[rest.len().min(1)..];
            match command.as_str() {
                "agent-hook" => Some(agent_hook(flags, env)),
                "session-start" if bundle.resource_bundle.is_none() => Some(session_start(flags, env)),
                "skill" if bundle.resource_bundle.is_none() => Some(skill(flags)),
                _ => None,
            }
        }
        "skill" if bundle.resource_bundle.is_none() && args.get(1).map(String::as_str) == Some("show") => {
            let naming = args.iter().any(|a| a == "--session-naming" || a == "--session-naming=true");
            Some(skill(&[format!("--feature-session-naming={naming}")]))
        }
        _ => None,
    }
}

fn server_command(command: &str, rest: &[String], env: &Env) -> i32 {
    let json_out = rest.iter().any(|a| a == "--json");
    let result = (|| -> Result<()> {
        if let Some(extra) = rest.iter().find(|a| *a != "--json") {
            return Err(Failure::new(format!("Unexpected argument: {extra}")));
        }
        match command {
            "hosts" => list_hosts(env, json_out),
            "peers" => {
                let value = framed::local_call(env, "peer.list", json!({}))?.ok_or_else(|| Failure::new("fugue-server is not running"))?;
                if json_out {
                    let mut v = value.clone();
                    if let Some(m) = v.as_object_mut() {
                        m.insert("ok".into(), Value::Bool(true));
                    }
                    out(&json::line(&v, true));
                } else {
                    for name in value.get("peers").and_then(Value::as_array).into_iter().flatten() {
                        println_out(name.as_str().unwrap_or_default());
                    }
                }
                Ok(())
            }
            _ => {
                let value = framed::local_call(env, "server.get_config", json!({}))?.ok_or_else(|| Failure::new("fugue-server is not running"))?;
                if json_out {
                    let reply = json!({
                        "ok": true,
                        "mobile_pairing": value["mobile_pairing"],
                        "token": value["effective"]["auth_token"],
                        "relay": value["relay"],
                    });
                    out(&json::line(&reply, true));
                } else {
                    for line in format_pairing(&value) {
                        println_out(&line);
                    }
                }
                Ok(())
            }
        }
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

fn list_hosts(env: &Env, json_out: bool) -> Result<()> {
    let mut rows: Vec<Value> = Vec::new();
    if let Ok(Some(list)) = framed::local_call(env, "remote_hosts.list", json!({})) {
        for h in list.get("hosts").and_then(Value::as_array).into_iter().flatten() {
            rows.push(json!({
                "name": h["cli_name"], "label": h["name"], "address": h["address"],
                "kind": h["kind"], "has_token": h["has_token"], "source": "server",
            }));
        }
    } else {
        for h in crate::remote::load_hosts(env)? {
            rows.push(json!({
                "name": h.name, "label": h.name, "address": h.url, "kind": "http",
                "has_token": !h.token.is_empty(), "source": "remotes.json",
            }));
        }
    }
    if json_out {
        out(&json::line(&json!({ "ok": true, "hosts": rows }), true));
    } else {
        for r in rows {
            let name = r["name"].as_str().unwrap_or_default();
            let label = r["label"].as_str().unwrap_or_default();
            let mut line = format!("{name}  {}", r["address"].as_str().unwrap_or_default());
            if label != name {
                line.push_str(&format!("  ({label})"));
            }
            println_out(&line);
        }
    }
    Ok(())
}

/// What `pairing` prints from a `server.get_config` reply.
pub fn format_pairing(value: &Value) -> Vec<String> {
    let text = |v: &Value| v.as_str().map(str::trim).filter(|s| !s.is_empty()).map(String::from);
    let pairing = &value["mobile_pairing"];
    let token = text(&value["effective"]["auth_token"]).or_else(|| text(&value["config"]["auth_token"]));
    let mut lines = Vec::new();
    match text(&pairing["url"]) {
        Some(url) => {
            let via = text(&pairing["via"]).unwrap_or_default();
            lines.push(format!("Link:  {url}"));
            lines.push(format!("Via:   {}", if via == "relay" { "relay" } else { "LAN" }));
        }
        None => {
            let why = match pairing["reason"].as_str().unwrap_or_default() {
                "loopback_only" => "the server listens on 127.0.0.1 only: connect it to a relay (--relay URL --relay-auth-token TOKEN) or allow LAN access (\"allow_lan\": true in server-config.json)",
                "no_lan_address" => "LAN access is on, but this machine has no LAN address",
                "no_listener" => "the server runs without its HTTP listener (--http-bind none)",
                _ => "the server reported no reachable address",
            };
            lines.push(format!("No link another machine can reach: {why}."));
        }
    }
    if let Some(token) = token {
        lines.push(format!("Token: {token}"));
    }
    let relay = &value["relay"];
    if let Some(state) = text(&relay["state"]).filter(|s| s != "disconnected") {
        let mut line = format!("Relay: {state}");
        if let Some(url) = text(&relay["public_url"]) {
            line.push_str(&format!(" ({url})"));
        }
        if let Some(e) = text(&relay["error"]) {
            line.push_str(&format!(": {e}"));
        }
        lines.push(line);
    }
    lines
}

fn drain_stdin() {
    use std::io::{IsTerminal, Read};
    let mut stdin = std::io::stdin();
    if stdin.is_terminal() {
        return;
    }
    let mut sink = Vec::new();
    let _ = stdin.by_ref().take(16 * 1024 * 1024).read_to_end(&mut sink);
}

fn flag_value<'a>(flags: &'a [String], name: &str) -> Option<&'a str> {
    flags
        .iter()
        .position(|f| f == name)
        .and_then(|i| flags.get(i + 1))
        .map(String::as_str)
        .or_else(|| flags.iter().find_map(|f| f.strip_prefix(&format!("{name}="))))
}

/// The canonical agent id (`Agent::parse` of the server, which also knows Deck's names, and
/// "Grok Build", the name Cursor's CLI gives itself).
pub fn parse_agent(raw: &str) -> Option<&'static str> {
    match raw.trim().to_lowercase().as_str() {
        "claude" | "claude-code" | "claudecode" | "claude code" => Some("claude"),
        "codex" | "openai-codex" => Some("codex"),
        "traex" | "trae" | "trae-cli" | "trae-agent" | "trae cli" | "trae (traex)" => Some("traex"),
        "agy" | "antigravity" | "antigravity (agy)" => Some("agy"),
        "cursor" | "cursor-agent" | "cursor agent" | "cursor (cursor-agent)" | "grok build" | "grok-build" => Some("cursor"),
        _ => None,
    }
}

/// What agy and Cursor read from a Stop hook; nothing for the others.
pub fn agent_hook_reply(agent: Option<&str>) -> Option<&'static str> {
    match agent {
        Some("agy") => Some("{\"decision\":\"stop\"}"),
        Some("cursor") => Some("{}"),
        _ => None,
    }
}

fn current_block(env: &Env) -> Option<String> {
    ["FUGUE_BLOCK", "FUGUE_PANE"].iter().find_map(|k| env.get(*k).filter(|v| !v.trim().is_empty()).cloned())
}

/// One RPC to the server whose terminal this runs in (`FUGUE_SERVER_SOCKET`), given up after a
/// few seconds so a hook never holds the agent.
fn hook_rpc(env: &Env, method: &str, params: Value) -> Option<Value> {
    let endpoint = env.get("FUGUE_SERVER_SOCKET").filter(|s| !s.trim().is_empty())?;
    let mut socket = framed::FramedSocket::open(endpoint, std::time::Duration::from_secs(3))?;
    socket.rpc(method, params).ok()
}

fn agent_hook(flags: &[String], env: &Env) -> i32 {
    drain_stdin();
    let agent = flag_value(flags, "--agent").and_then(parse_agent);
    let event = flag_value(flags, "--event").unwrap_or("Stop").to_string();
    if let (Some(block), Some(a)) = (current_block(env), agent) {
        let _ = hook_rpc(env, "block.agent_hook", json!({ "block_id": block, "agent": a, "event": event }));
    }
    if let Some(reply) = agent_hook_reply(agent) {
        println_out(reply);
    }
    0
}

fn session_start(flags: &[String], env: &Env) -> i32 {
    // The server edition receives the same SessionStart JSON as the app
    // edition, including aliases used by Cursor and Codex. Never block a
    // terminal waiting for stdin or forward the rest of the hook document.
    let input = crate::session_start::parse_hook_input(&crate::hook_stdin::read_waiting(
        64 * 1024, std::time::Duration::from_millis(50),
    ));
    let agent = flag_value(flags, "--agent").and_then(parse_agent);
    let naming = flags.iter().any(|f| f == "--feature-session-naming=true");
    let whoami = current_block(env).and_then(|block| {
        let endpoint = env.get("FUGUE_SERVER_SOCKET").filter(|s| !s.trim().is_empty())?;
        let mut socket = framed::FramedSocket::open(endpoint, std::time::Duration::from_secs(3))?;
        let mut identity = socket.rpc("control", json!({ "request": { "op": "whoami", "block": block } })).ok()?;
        if let (Some(agent), Some(id)) = (agent, identity["block_id"].as_str().filter(|id| !id.is_empty())) {
            let mut params = json!({"block_id": id, "event": "SessionStart", "agent": agent});
            if let Some(source) = input.source {
                params["source"] = Value::String(source);
            }
            if let Some(session) = input.session_id {
                params["session_id"] = Value::String(session);
            }
            // Keep returning the validated terminal context on older servers.
            params["return_label"] = Value::Bool(true);
            if let Ok(reply) = socket.rpc("block.agent_hook", params) {
                if let Some(label) = reply.get("window_label") {
                    identity["window_label"] = label.clone();
                }
            }
        }
        Some(identity)
    });
    let json_agent = matches!(agent, Some("agy") | Some("cursor"));
    let Some(whoami) = whoami.filter(|w| w.get("block_id").and_then(Value::as_str).is_some()) else {
        if json_agent {
            println_out("{}");
        }
        return 0;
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
    lines.push(crate::parser::session_naming_instructions(naming).to_string());
    lines.push("This machine runs fugue-server without the Fugue app: run `fugue help` for the commands it offers.".to_string());
    let text = lines.join("\n");
    let output = match agent {
        Some("cursor") => json!({ "additional_context": text }).to_string(),
        Some("agy") => json!({ "injectSteps": [{ "systemMessage": { "systemMessage": text } }] }).to_string(),
        _ => text,
    };
    println_out(&output);
    0
}

fn skill(flags: &[String]) -> i32 {
    let naming = flags.iter().any(|f| f == "--feature-session-naming=true");
    println_out(crate::help::HELP);
    println_out("");
    println_out(crate::parser::session_naming_instructions(naming));
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hook_replies_match_what_agents_parse() {
        assert_eq!(agent_hook_reply(parse_agent("antigravity")), Some("{\"decision\":\"stop\"}"));
        assert_eq!(agent_hook_reply(parse_agent("cursor-agent")), Some("{}"));
        assert_eq!(parse_agent("Grok Build"), Some("cursor"));
        assert_eq!(parse_agent("grok"), None);
        assert_eq!(agent_hook_reply(parse_agent("claude")), None);
        let f = |v: &[&str]| v.iter().map(|x| x.to_string()).collect::<Vec<_>>();
        assert_eq!(flag_value(&f(&["--agent", "codex"]), "--agent"), Some("codex"));
        assert_eq!(flag_value(&f(&["--agent=agy"]), "--agent"), Some("agy"));
    }

    #[test]
    fn pairing_prints_the_link_and_token_or_why_there_is_none() {
        let reachable = json!({
            "effective": {"auth_token": "tok123"},
            "mobile_pairing": {"url": "http://relay:8765/t/lin-0123456789ab/mobile?token=tok123", "via": "relay", "reason": null},
            "relay": {"state": "connected", "public_url": "http://relay:8765/t/lin-0123456789ab", "error": null},
        });
        assert_eq!(
            format_pairing(&reachable),
            vec![
                "Link:  http://relay:8765/t/lin-0123456789ab/mobile?token=tok123",
                "Via:   relay",
                "Token: tok123",
                "Relay: connected (http://relay:8765/t/lin-0123456789ab)",
            ]
        );
    }
}
