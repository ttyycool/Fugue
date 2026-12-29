//! Hint RPCs for the server-owned activity (server-state design 3.2, rollout step 6): what only
//! clients know, told to the server so every client shows the same state.
//!
//! | Method | Params | Result |
//! |---|---|---|
//! | `block.acknowledge` | `{block_id}` | `{block_id, changed}` |
//! | `block.prompt_sent` | `{block_id, prompt_id?, text_sha256? \| text?, client?}` | `{block_id, accepted}` |
//! | `block.interrupted` | `{block_id}` | `{block_id, changed}` |
//! | `block.report_activity` | `{block_id, source: "app_server", provider, thread_id, turn_id?, phase, blocked_kind?, error?, lease_ms?}` | `{block_id, accepted, lease_ms}` |
//!
//! And `restored: true` on `session.create`, `window.new` and `block.split` marks the blocks they
//! create as reopened by a session restore ([`mark_restored`]).

use crate::state::ServerState;
use fugue_agents::facts::AppServerReport;
use fugue_agents::logs::claude::prompt_sha256;
use fugue_agents::machine::{APP_SERVER_LEASE_MAX_MS, APP_SERVER_LEASE_MIN_MS};
use fugue_protocol::{BlockedKind, Phase};
use serde_json::{json, Value};
use std::sync::Arc;

/// How long an app-server report holds when the client gives no lease (it refreshes every 10 s).
pub const DEFAULT_LEASE_MS: i64 = 30_000;

pub fn handles(method: &str) -> bool {
    matches!(
        method,
        "block.acknowledge" | "block.prompt_sent" | "block.interrupted" | "block.report_activity"
    )
}

fn str_arg<'a>(params: &'a Value, key: &str) -> Option<&'a str> {
    params.get(key).and_then(|v| v.as_str())
}

pub fn dispatch(state: &Arc<ServerState>, method: &str, params: &Value) -> anyhow::Result<Value> {
    let bid = str_arg(params, "block_id").ok_or_else(|| anyhow::anyhow!("block_id required"))?;
    let block = state
        .get_block(bid)
        .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
    let block_id = block.id.clone();
    match method {
        "block.acknowledge" => {
            let changed = block.acknowledge(state);
            Ok(json!({ "block_id": block_id, "changed": changed }))
        }
        "block.interrupted" => {
            let changed = block.interrupted(state);
            Ok(json!({ "block_id": block_id, "changed": changed }))
        }
        "block.prompt_sent" => {
            let prompt_id = str_arg(params, "prompt_id")
                .filter(|s| !s.is_empty())
                .map(String::from)
                .unwrap_or_else(|| uuid::Uuid::new_v4().simple().to_string());
            let client = str_arg(params, "client").unwrap_or("unknown").to_string();
            let text_sha256 = str_arg(params, "text_sha256")
                .filter(|h| h.len() == 64 && h.chars().all(|c| c.is_ascii_hexdigit()))
                .map(|h| h.to_ascii_lowercase())
                .or_else(|| str_arg(params, "text").map(prompt_sha256));
            let accepted = block.prompt_sent(state, prompt_id.clone(), client, text_sha256);
            Ok(json!({ "block_id": block_id, "prompt_id": prompt_id, "accepted": accepted }))
        }
        "block.report_activity" => {
            let source = str_arg(params, "source").unwrap_or("app_server");
            if source != "app_server" {
                anyhow::bail!("unsupported source: {source}");
            }
            let phase: Phase =
                serde_json::from_value(params.get("phase").cloned().unwrap_or(Value::Null))
                    .map_err(|_| {
                        anyhow::anyhow!("phase must be idle, working, blocked, done or error")
                    })?;
            let blocked_kind = match params.get("blocked_kind") {
                None | Some(Value::Null) => None,
                Some(v) => Some(
                    serde_json::from_value::<BlockedKind>(v.clone())
                        .unwrap_or(BlockedKind::Approval),
                ),
            };
            let lease_ms = params
                .get("lease_ms")
                .and_then(|v| v.as_i64())
                .unwrap_or(DEFAULT_LEASE_MS)
                .clamp(APP_SERVER_LEASE_MIN_MS, APP_SERVER_LEASE_MAX_MS);
            let report = AppServerReport {
                provider: str_arg(params, "provider").unwrap_or("").to_string(),
                thread_id: str_arg(params, "thread_id")
                    .ok_or_else(|| anyhow::anyhow!("thread_id required"))?
                    .to_string(),
                turn_id: str_arg(params, "turn_id").map(String::from),
                phase,
                blocked_kind,
                error: str_arg(params, "error").map(String::from),
                lease_ms,
                message: str_arg(params, "message").map(String::from),
            };
            block.report_activity(state, report);
            Ok(json!({ "block_id": block_id, "accepted": true, "lease_ms": lease_ms }))
        }
        other => anyhow::bail!("unknown method {other}"),
    }
}

/// With `restored: true`, marks every block a creation result names (`block_id` anywhere in it:
/// a block, or a session's windows' blocks) as reopened by a session restore.
pub fn mark_restored(state: &ServerState, params: &Value, result: &Value) {
    if params.get("restored").and_then(|v| v.as_bool()) != Some(true) {
        return;
    }
    fn walk(state: &ServerState, v: &Value) {
        match v {
            Value::Object(map) => {
                if let Some(id) = map.get("block_id").and_then(|b| b.as_str()) {
                    if let Some(block) = state.get_block(id) {
                        block.mark_restored();
                    }
                }
                map.values().for_each(|x| walk(state, x));
            }
            Value::Array(items) => items.iter().for_each(|x| walk(state, x)),
            _ => {}
        }
    }
    walk(state, result);
}
