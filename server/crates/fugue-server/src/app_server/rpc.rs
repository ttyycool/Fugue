//! RPCs of the hosted app-server (`codex_app_server.v1`). Clients (Deck, the Terminal, the
//! mobile page, Feishu through the bridge) read and act on the thread a block's CLI runs; the
//! actions are sent to the app-server on the CLI's own connection.
//!
//! | Method | Params | Result |
//! |---|---|---|
//! | `app_server.status` | `{}` | `{enabled, endpoints: [{provider, url, running, pid, connections, restarts, last_error, stderr_tail}], blocks: [{block_id, provider, thread_id, phase}]}` |
//! | `app_server.block` | `{block_id}` | `{block_id, attached, thread?: ThreadView}` (turns, items, pending requests, plan, usage) |
//! | `app_server.prompt` | `{block_id, text, images?: [path], mode?: auto\|start\|steer, plan?: bool, speed?: string, access_mode?: readOnly\|workspaceWrite\|fullAccess, expected_thread_id?: string}` | `{block_id, thread_id, turn_id?, mode}` |
//! | `app_server.respond` | `{block_id, request_id?, expected_thread_id?, expected_request_instance?, decision?: accept\|accept_for_session\|decline\|cancel, answers?: {question_id: [answer]}, result?: {...}}` | `{block_id, request_id, result}` |
//! | `app_server.interrupt` | `{block_id}` | `{block_id, thread_id, turn_id}` |
//! | `app_server.endpoint` | `{provider}` | `{provider, url, token_env, token?}` (the token only for local clients) |
//!
//! Events: `app_server.changed {block_id, provider, thread_id, phase, revision, attached}` when
//! what `app_server.block` returns changed; `app_server.status_changed` when an app-server exited.

use super::{AppServerHub, Provider, TokenSubject};
use crate::state::ServerState;
use anyhow::{anyhow, bail, Result};
use fugue_agents::app_server::{AccessMode, PendingRequest, RequestKind};
use serde_json::{json, Value};
use std::sync::Arc;

pub fn handles(method: &str) -> bool {
    method.starts_with("app_server.")
}

/// The methods that wait for the app-server (run off the async workers).
pub fn is_blocking(method: &str) -> bool {
    matches!(method, "app_server.prompt" | "app_server.respond" | "app_server.interrupt")
}

fn str_arg<'a>(params: &'a Value, key: &str) -> Option<&'a str> {
    params.get(key).and_then(Value::as_str)
}

fn block_arg(state: &Arc<ServerState>, params: &Value) -> Result<String> {
    let bid = str_arg(params, "block_id").ok_or_else(|| anyhow!("block_id required"))?;
    let block = state.get_block(bid).ok_or_else(|| anyhow!("block not found: {bid}"))?;
    Ok(block.id.clone())
}

pub fn dispatch(state: &Arc<ServerState>, method: &str, params: &Value, local: bool) -> Result<Value> {
    let hub = state.app_server();
    match method {
        "app_server.status" => Ok(hub.status_json()),
        "app_server.endpoint" => {
            let provider = str_arg(params, "provider")
                .and_then(Provider::parse)
                .ok_or_else(|| anyhow!("provider must be codex or traex"))?;
            let url = hub.url_for(provider, None).ok_or_else(|| anyhow!("the hosted app-server is off"))?;
            let mut out = json!({ "provider": provider.id(), "url": url, "token_env": super::TOKEN_ENV });
            if local {
                out["token"] = json!(hub.token_for(&TokenSubject::Client));
            }
            Ok(out)
        }
        "app_server.block" => {
            let block_id = block_arg(state, params)?;
            match hub.tracker(&block_id).filter(|t| t.thread_id().is_some()) {
                Some(t) => Ok(json!({ "block_id": block_id, "attached": true, "thread": t.view() })),
                None => Ok(json!({ "block_id": block_id, "attached": false })),
            }
        }
        "app_server.prompt" => {
            let block_id = block_arg(state, params)?;
            let text = str_arg(params, "text").unwrap_or("");
            let images: Vec<String> = params
                .get("images")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
                .unwrap_or_default();
            let mode = str_arg(params, "mode").unwrap_or("auto");
            let plan = params.get("plan").and_then(Value::as_bool).unwrap_or(false);
            let options = TurnOptions {
                plan,
                speed: str_arg(params, "speed"),
                access: access_override(params)?,
            };
            prompt_checked(&hub, &block_id, text, &images, mode, options, params.get("expected_thread_id"))
        }
        "app_server.respond" => {
            let block_id = block_arg(state, params)?;
            respond(&hub, &block_id, params)
        }
        "app_server.interrupt" => {
            let block_id = block_arg(state, params)?;
            interrupt_checked(&hub, &block_id, params.get("expected_thread_id"))
        }
        other => bail!("unknown method {other}"),
    }
}

// Shared by local RPC, Deck and Web Deck, including steer and approval responses.
fn note_input(hub: &AppServerHub, block_id: &str) -> Result<()> {
    hub.state().ok_or_else(|| anyhow!("server stopped"))?.note_client_input(block_id)
}

fn attached(hub: &AppServerHub, block_id: &str) -> Result<(Arc<super::proxy::Connection>, String)> {
    let conn = hub
        .connection(block_id)
        .ok_or_else(|| anyhow!("the block's Codex/TRAE does not run on the server's app-server"))?;
    let thread = conn
        .tracker
        .lock()
        .thread_id()
        .map(String::from)
        .ok_or_else(|| anyhow!("the block's CLI has no thread yet"))?;
    Ok((conn, thread))
}

/// The app-server's input items for a prompt and its images.
fn input_items(text: &str, images: &[String]) -> Vec<Value> {
    let mut items = Vec::new();
    if !text.is_empty() {
        items.push(json!({ "type": "text", "text": text, "text_elements": [] }));
    }
    for path in images {
        items.push(json!({ "type": "localImage", "path": path }));
    }
    items
}

/// Sends a prompt: `turn/start`, or `turn/steer` into the running turn (`mode: auto` steers when
/// a turn runs, as typing into the CLI does).
pub fn prompt(hub: &AppServerHub, block_id: &str, text: &str, images: &[String], mode: &str) -> Result<Value> {
    prompt_with(hub, block_id, text, images, mode, false, None)
}

/// `prompt`, a new turn in Plan mode when `plan` (Fugue Agents' Plan toggle: `collaborationMode`
/// with the thread's model and effort; a thread whose model is not known yet starts as usual),
/// and on the service tier `speed` when given (the model picker's speed: `default` or a tier the
/// model offers, Codex's Fast is `priority`), as `serviceTier`. A steer carries no tier: it goes
/// into the turn already running.
pub fn prompt_with(
    hub: &AppServerHub,
    block_id: &str,
    text: &str,
    images: &[String],
    mode: &str,
    plan: bool,
    speed: Option<&str>,
) -> Result<Value> {
    prompt_checked(hub, block_id, text, images, mode, TurnOptions { plan, speed, access: None }, None)
}

struct TurnOptions<'a> {
    plan: bool,
    speed: Option<&'a str>,
    access: Option<AccessMode>,
}

fn access_override(params: &Value) -> Result<Option<AccessMode>> {
    let Some(value) = params.get("access_mode") else { return Ok(None) };
    if str_arg(params, "expected_thread_id").is_none_or(|id| id.trim().is_empty()) {
        bail!("expected_thread_id required for a permission change");
    }
    let mode = serde_json::from_value(value.clone()).map_err(|_| anyhow!("unknown access mode"))?;
    Ok(Some(mode))
}

// A steer continues under the running turn's policy. Never pass through
// arbitrary sandbox objects or overwrite the CLI's defaults on omission.
fn start_params(thread: &str, input: Vec<Value>, access: Option<AccessMode>) -> Value {
    let mut params = json!({ "threadId": thread, "input": input });
    if let Some(mode) = access {
        params["approvalPolicy"] = json!(mode.policy());
        params["sandboxPolicy"] = json!({ "type": mode.sandbox() });
    }
    params
}

/// A delayed action belongs to the conversation that was showing when the
/// user invoked it. Older callers do not supply the optional precondition.
pub(crate) fn check_thread(expected: Option<&Value>, actual: Option<&str>) -> Result<()> {
    if let Some(value) = expected {
        let id = value.as_str().filter(|s| !s.is_empty()).ok_or_else(|| anyhow!("thread id required"))?;
        if actual != Some(id) {
            bail!("the active conversation changed");
        }
    }
    Ok(())
}

fn prompt_checked(
    hub: &AppServerHub,
    block_id: &str,
    text: &str,
    images: &[String],
    mode: &str,
    options: TurnOptions<'_>,
    expected: Option<&Value>,
) -> Result<Value> {
    let TurnOptions { plan, speed, access } = options;
    if text.trim().is_empty() && images.is_empty() {
        bail!("text required");
    }
    let speed = speed.map(str::trim).filter(|s| !s.is_empty());
    if let Some(s) = speed.filter(|s| !crate::agent_launch::models::is_safe_speed(s)) {
        bail!("not a service tier: {s}");
    }
    let (conn, thread) = attached(hub, block_id)?;
    check_thread(expected, Some(&thread))?;
    let active = conn.tracker.lock().active_turn().map(String::from);
    let steer = match mode {
        "start" => false,
        "steer" => true,
        _ => active.is_some(),
    };
    let input = input_items(text, images);
    let (method, params) = match (steer, &active) {
        (true, Some(turn)) => ("turn/steer", json!({ "threadId": thread, "expectedTurnId": turn, "input": input })),
        (true, None) => bail!("no turn runs to steer"),
        (false, _) => {
            let mut params = start_params(&thread, input, access);
            if let Some(speed) = speed {
                params["serviceTier"] = json!(speed);
            }
            if plan {
                let (model, effort) = {
                    let tracker = conn.tracker.lock();
                    let view = tracker.view();
                    (view.model.clone(), view.reasoning_effort.clone())
                };
                if let Some(model) = model.filter(|m| !m.is_empty()) {
                    let mut settings = json!({ "model": model });
                    if let Some(effort) = effort.filter(|e| !e.is_empty()) {
                        settings["reasoning_effort"] = json!(effort);
                    }
                    params["collaborationMode"] = json!({ "mode": "plan", "settings": settings });
                }
            }
            ("turn/start", params)
        }
    };
    note_input(hub, block_id)?;
    let result = conn.request(method, params)?;
    let turn_id = result
        .get("turn")
        .and_then(|t| t.get("id"))
        .and_then(Value::as_str)
        .or_else(|| result.get("turnId").and_then(Value::as_str))
        .map(String::from)
        .or(active.filter(|_| steer));
    Ok(json!({
        "block_id": block_id,
        "thread_id": thread,
        "turn_id": turn_id,
        "mode": if steer { "steer" } else { "start" },
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn guarded_replies_never_fall_back_to_the_first_request_or_a_reused_id() {
        use fugue_agents::app_server::{AppServerTracker, Direction};
        let mut tracker = AppServerTracker::new("codex");
        tracker.observe(Direction::ClientToServer, &json!({"id":1,"method":"thread/start","params":{}}));
        tracker.observe(Direction::ServerToClient, &json!({"id":1,"result":{"thread":{"id":"current"}}}));
        let ask = json!({"id":3,"method":"item/commandExecution/requestApproval","params":{"threadId":"current","command":"pwd"}});
        tracker.observe(Direction::ServerToClient, &ask);
        let r = &tracker.pending_requests()[0];
        let mut params = json!({"request_id":3,"expected_request_instance":r.instance});
        assert!(pending_request(tracker.pending_requests(), &params).is_ok());
        params["request_id"] = json!("3");
        assert!(pending_request(tracker.pending_requests(), &params).is_err());
        assert!(pending_request(tracker.pending_requests(), &json!({"request_id":"3"})).is_ok());
        params["request_id"] = json!(3);
        tracker.observe(Direction::ServerToClient, &ask);
        assert!(pending_request(tracker.pending_requests(), &params).is_err());
        assert!(pending_request(tracker.pending_requests(), &json!({"expected_request_instance":null})).is_err());
    }

    #[test]
    fn access_overrides_are_typed_and_only_applied_to_the_selected_thread() {
        assert_eq!(access_override(&json!({})).unwrap(), None);
        assert_eq!(start_params("a", vec![], None), json!({"threadId":"a","input":[]}));
        assert!(access_override(&json!({"access_mode":"fullAccess"})).is_err());
        for invalid in [json!("unknown"), json!({"type":"dangerFullAccess"}), Value::Null] {
            assert!(access_override(&json!({"expected_thread_id":"a","access_mode":invalid})).is_err());
        }
        for (wire, policy, sandbox) in [
            ("readOnly", "on-request", "readOnly"),
            ("workspaceWrite", "on-request", "workspaceWrite"),
            ("fullAccess", "never", "dangerFullAccess"),
        ] {
            let access = access_override(&json!({"access_mode":wire,"expected_thread_id":"a"})).unwrap();
            let params = start_params("a", vec![], access);
            assert_eq!(params["approvalPolicy"], policy);
            assert_eq!(params["sandboxPolicy"], json!({"type":sandbox}));
        }
    }

    #[test]
    fn a_prompt_for_an_old_thread_cannot_reach_a_reused_block() {
        assert!(check_thread(None, None).is_ok());
        assert!(check_thread(Some(&json!("t1")), Some("t1")).is_ok());
        assert!(check_thread(Some(&json!("t1")), Some("t2")).is_err());
        assert!(check_thread(Some(&json!("t1")), None).is_err());
        assert!(check_thread(Some(&json!("")), Some("")).is_err());
        assert!(check_thread(Some(&Value::Null), None).is_err());
    }
}

/// The result the app-server expects for `request` and a decision (`accept`,
/// `accept_for_session`, `decline`, `cancel`) or answers.
pub fn response_for(request: &PendingRequest, decision: Option<&str>, answers: Option<&Value>) -> Result<Value> {
    let decision = decision.map(|d| d.trim().to_ascii_lowercase().replace(['-', ' '], "_"));
    let legacy = matches!(request.method.as_str(), "execCommandApproval" | "applyPatchApproval");
    match request.kind {
        RequestKind::Command | RequestKind::FileChange => {
            let d = decision.ok_or_else(|| anyhow!("decision required"))?;
            let word = match (d.as_str(), legacy) {
                ("accept" | "approve" | "yes", false) => "accept",
                ("accept_for_session" | "acceptforsession" | "always", false) => "acceptForSession",
                ("decline" | "deny" | "no", false) => "decline",
                ("cancel" | "abort", false) => "cancel",
                ("accept" | "approve" | "yes", true) => "approved",
                ("accept_for_session" | "acceptforsession" | "always", true) => "approved_for_session",
                ("decline" | "deny" | "no", true) => "denied",
                ("cancel" | "abort", true) => "abort",
                (other, _) => bail!("unknown decision: {other}"),
            };
            Ok(json!({ "decision": offered_decision(request, word) }))
        }
        RequestKind::Permissions => {
            let d = decision.ok_or_else(|| anyhow!("decision required"))?;
            match d.as_str() {
                "accept" | "approve" | "yes" => Ok(json!({ "permissions": request.permissions.clone().unwrap_or(json!({})), "scope": "turn" })),
                "accept_for_session" | "always" => Ok(json!({ "permissions": request.permissions.clone().unwrap_or(json!({})), "scope": "session" })),
                "decline" | "deny" | "no" | "cancel" => Ok(json!({ "permissions": {} })),
                other => bail!("unknown decision: {other}"),
            }
        }
        RequestKind::UserInput => {
            let answers = answers.and_then(Value::as_object).ok_or_else(|| anyhow!("answers required"))?;
            let mut out = serde_json::Map::new();
            for (qid, value) in answers {
                let list: Vec<Value> = match value {
                    Value::String(s) => vec![json!(s)],
                    Value::Array(a) => a.iter().filter(|v| v.is_string()).cloned().collect(),
                    Value::Object(o) => o.get("answers").and_then(Value::as_array).cloned().unwrap_or_default(),
                    _ => Vec::new(),
                };
                out.insert(qid.clone(), json!({ "answers": list }));
            }
            Ok(json!({ "answers": out }))
        }
        RequestKind::Elicitation => {
            let action = match decision.as_deref() {
                Some("accept" | "approve" | "yes") => "accept",
                Some("cancel") => "cancel",
                _ => "decline",
            };
            Ok(json!({ "action": action, "content": answers.cloned() }))
        }
    }
}

/// A JSON-RPC id as text (`7` and `"7"` match: clients may send either).
fn id_text(id: &Value) -> String {
    id.as_str().map(String::from).unwrap_or_else(|| id.to_string())
}

/// `word` as the request offers it: a request that lists its decisions may offer `cancel` and no
/// `decline` (Codex 0.175's command approvals), or a policy amendment in place of "for the
/// session"; the nearest offered one is sent.
fn offered_decision(request: &PendingRequest, word: &str) -> Value {
    let offered = &request.available_decisions;
    let has = |w: &str| offered.iter().any(|d| d.as_str() == Some(w));
    if offered.is_empty() || has(word) {
        return json!(word);
    }
    match word {
        "decline" if has("cancel") => json!("cancel"),
        "denied" if has("abort") => json!("abort"),
        "acceptForSession" => offered
            .iter()
            .find(|d| d.get("acceptWithExecpolicyAmendment").is_some())
            .cloned()
            .unwrap_or_else(|| json!(if has("accept") { "accept" } else { word })),
        _ => json!(word),
    }
}

/// Select exactly the displayed request when a caller supplies an instance.
fn pending_request<'a>(pending: &'a [PendingRequest], params: &Value) -> Result<&'a PendingRequest> {
    let wanted = params.get("request_id").filter(|v| !v.is_null());
    if let Some(instance) = params.get("expected_request_instance") {
        let exact = instance.as_str().and_then(|s| uuid::Uuid::parse_str(s).ok());
        return pending.iter()
            .find(|r| Some(r.instance) == exact && Some(&r.id) == wanted)
            .ok_or_else(|| anyhow!("the request has changed"));
    }
    match wanted {
        Some(id) => pending.iter().find(|p| &p.id == id)
            .or_else(|| pending.iter().find(|p| id_text(&p.id) == id_text(id)))
            .ok_or_else(|| anyhow!("no such request is waiting: {id}")),
        None => pending.first().ok_or_else(|| anyhow!("nothing is waiting for an answer")),
    }
}

/// Answers the request the block's thread waits on (`request_id`, else the first one).
pub fn respond(hub: &AppServerHub, block_id: &str, params: &Value) -> Result<Value> {
    let (conn, thread) = attached(hub, block_id)?;
    check_thread(params.get("expected_thread_id"), Some(&thread))?;
    let request = pending_request(conn.tracker.lock().pending_requests(), params)?.clone();
    let result = match params.get("result").filter(|v| v.is_object()) {
        Some(raw) => raw.clone(),
        None => response_for(&request, str_arg(params, "decision"), params.get("answers"))?,
    };
    note_input(hub, block_id)?;
    conn.respond(&thread, request.instance, request.id.clone(), result.clone())?;
    Ok(json!({ "block_id": block_id, "request_id": request.id, "result": result }))
}

/// Interrupts the running turn.
pub fn interrupt(hub: &AppServerHub, block_id: &str) -> Result<Value> {
    interrupt_checked(hub, block_id, None)
}

fn interrupt_checked(hub: &AppServerHub, block_id: &str, expected: Option<&Value>) -> Result<Value> {
    let (conn, thread) = attached(hub, block_id)?;
    check_thread(expected, Some(&thread))?;
    let turn = conn.tracker.lock().active_turn().map(String::from).ok_or_else(|| anyhow!("no turn runs"))?;
    note_input(hub, block_id)?;
    conn.request("turn/interrupt", json!({ "threadId": thread, "turnId": turn }))?;
    Ok(json!({ "block_id": block_id, "thread_id": thread, "turn_id": turn }))
}
