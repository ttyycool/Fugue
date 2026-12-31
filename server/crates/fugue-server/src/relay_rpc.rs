//! Relays between agent panes that clients other than the Web Shell start (the Mac app's Relay
//! to Agent, Return Findings and Compare). The server keeps them with the Web Shell's own relays
//! (`fugue_feishu::web_terminal::relay`, 20, newest first, in memory), so each pane's relay
//! partner is the same for every client.
//!
//! | Method | Params | Result |
//! |---|---|---|
//! | `relay.prepare` | {block_id, cwd, role, instruction?, targets: [{target, disposition}], copy?} | host-generated archives, Markdown only for copy |
//! | `relay.note` | an `AgentRelayRecord`: `{id?, timestamp?, sourceBlockId, targetBlockId, sourceAgentLabel, targetHarness, role, disposition, customInstruction?, packetPath?}` | the record as kept |
//! | `relay.list` | `{session_id?}` | `{relays: [record]}`, newest first |
//!
//! Both panes must be this server's (not a remote host's); their ids are kept as the server names
//! them. A record with the id of one already kept replaces it. Every relay kept, a page's or a
//! client's, is broadcast as event `relay.noted` (the record, with the source pane's session).

use crate::state::ServerState;
use fugue_conversations::agent_relay::AgentRelayRecord;
use serde_json::{json, Value};
use std::sync::Arc;

/// Advertised in `server.version` / `server.info` `features`.
pub const FEATURE: &str = "relay.v1";
pub const PREPARE: &str = "relay.prepare";
mod prepare;

pub fn handles(method: &str) -> bool {
    method.starts_with("relay.")
}

pub fn dispatch(state: &Arc<ServerState>, method: &str, params: &Value) -> anyhow::Result<Value> {
    let web = state.feishu().web_terminal();
    match method {
        PREPARE => prepare::run(state, params),
        "relay.note" => {
            let mut record: AgentRelayRecord = serde_json::from_value(params.clone())
                .map_err(|e| anyhow::anyhow!("invalid relay record: {e}"))?;
            for id in [&mut record.source_block_id, &mut record.target_block_id] {
                let block = state.get_block(id).ok_or_else(|| anyhow::anyhow!("block not found: {id}"))?;
                *id = block.id.clone();
            }
            web.remember_relay(record.clone());
            Ok(serde_json::to_value(record)?)
        }
        "relay.list" => {
            let session = params.get("session_id").and_then(Value::as_str).filter(|s| !s.is_empty());
            let relays: Vec<AgentRelayRecord> = match session {
                None => web.relays(),
                Some(session) => {
                    let session = crate::state::normalize_id(session, "session");
                    web.relays()
                        .into_iter()
                        .filter(|r| session_of(state, &r.source_block_id).as_deref() == Some(session.as_str()))
                        .collect()
                }
            };
            Ok(json!({ "relays": relays }))
        }
        other => Err(anyhow::anyhow!("method_not_found: {other}")),
    }
}

/// Event `relay.noted` for `record` (the bridge's `relay_noted`).
pub fn emit_noted(state: &ServerState, record: &AgentRelayRecord) {
    let Ok(payload) = serde_json::to_value(record) else { return };
    let session = session_of(state, &record.source_block_id);
    state.emit_event("relay.noted", session, None, Some(record.source_block_id.clone()), payload);
}

/// The session `block` is in now.
fn session_of(state: &ServerState, block: &str) -> Option<String> {
    state.get_block(block).map(|b| b.snapshot().session_id)
}
