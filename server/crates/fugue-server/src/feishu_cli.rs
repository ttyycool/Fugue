//! `fugue feishu …` answered by the server (`fugue_feishu::bridge::proactive`): over the control
//! socket (`op: "feishu"`, the CLI inside a terminal the server hosts, or anywhere with the app
//! closed) and as the RPC `feishu.cli` (the Terminal app forwards its own `fugue feishu`
//! requests there). Both run on the async path: a send waits on Feishu.

use std::sync::Arc;

use serde_json::{json, Value};

use crate::state::ServerState;

/// `feishu.cli {subcommand, args, block_id?}` → `{"reply": {...}}` or
/// `{"failure": {message, code, details}}`.
pub const RPC_METHOD: &str = "feishu.cli";

pub fn handles(method: &str) -> bool {
    method == RPC_METHOD
}

pub async fn rpc(state: &Arc<ServerState>, params: &Value) -> anyhow::Result<Value> {
    let subcommand = params.get("subcommand").and_then(Value::as_str).unwrap_or("status");
    let args = params.get("args").cloned().unwrap_or_else(|| json!({}));
    let block_id = params.get("block_id").and_then(Value::as_str);
    if subcommand == "trigger_reply" && ["block", "chat", "chat_id", "open_id", "reply_to", "as_user"].iter().any(|key| params.get(key).is_some()) {
        anyhow::bail!("trigger-reply does not accept a destination");
    }
    let feishu = Arc::clone(state.feishu());
    Ok(match feishu.handle_feishu_cli(subcommand, &args, block_id).await {
        Ok(reply) => json!({ "reply": reply }),
        Err(failure) => failure.rpc_value(),
    })
}

/// The control socket's reply to `{op: "feishu", action, args, block}`.
pub async fn legacy_reply(state: &Arc<ServerState>, action: Option<&str>, args: Option<&Value>, block: Option<&str>) -> Value {
    let args = args.cloned().unwrap_or_else(|| json!({}));
    let feishu = Arc::clone(state.feishu());
    match feishu.handle_feishu_cli(action.unwrap_or("status"), &args, block).await {
        Ok(mut reply) => {
            if let Some(map) = reply.as_object_mut() {
                map.insert("ok".into(), json!(true));
                map.insert("protocol".into(), json!(1));
            }
            reply
        }
        Err(failure) => {
            let mut reply = failure.reply();
            reply["protocol"] = json!(1);
            reply
        }
    }
}
