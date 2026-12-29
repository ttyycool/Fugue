//! Which terminals would lose work if this server stopped: what a client asks before it stops or
//! restarts the server (the Terminal app's Stop/Restart Server, the Windows tray's "stop and
//! quit"). Closing a client no longer ends any terminal, so this is the one place the question
//! is worth asking. Nothing here depends on the platform.
//!
//! | Method | Params | Result |
//! |---|---|---|
//! | `server.busy_terminals` | `{}` | `{terminals: [{block_id, window_id, session_id, agent?, name, reason}], count}` |
//!
//! `reason`, from the block's activity: `working` (the agent works, or work it started still runs
//! in the background), `blocked` (it waits for the user), `unseen` (a finished turn or an error
//! nobody has looked at yet). Idle terminals and plain shells are not listed.

use crate::state::ServerState;
use fugue_protocol::activity::{BlockActivity, Phase};
use fugue_protocol::model::{BlockSnapshot, ServerStateSnapshot};
use serde_json::{json, Value};
use std::sync::Arc;

/// Advertised in `server.version` / `server.info` `features`.
pub const FEATURE: &str = "busy_terminals.v1";

pub fn handles(method: &str) -> bool {
    method == "server.busy_terminals"
}

pub fn dispatch(state: &Arc<ServerState>, method: &str, _params: &Value) -> anyhow::Result<Value> {
    match method {
        "server.busy_terminals" => Ok(busy_terminals_json(&state.snapshot())),
        other => Err(anyhow::anyhow!("method_not_found: {other}")),
    }
}

/// Why a block would lose work, or None when it would not.
pub fn busy_reason(activity: Option<&BlockActivity>) -> Option<&'static str> {
    let activity = activity?;
    match activity.phase {
        Phase::Working => Some("working"),
        Phase::Blocked => Some("blocked"),
        Phase::Done | Phase::Error if !activity.seen => Some("unseen"),
        _ if activity.background.is_some() => Some("working"),
        _ => None,
    }
}

/// The name a person recognises: the conversation's title, else the tab's label, else its title.
fn display_name(block: &BlockSnapshot) -> String {
    [block.agent_title.as_deref(), block.label.as_deref(), Some(block.title.as_str())]
        .into_iter()
        .flatten()
        .map(str::trim)
        .find(|s| !s.is_empty())
        .unwrap_or("Terminal")
        .to_string()
}

pub fn busy_terminals_json(snapshot: &ServerStateSnapshot) -> Value {
    let mut terminals = Vec::new();
    for session in &snapshot.sessions {
        for window in &session.windows {
            for block in &window.blocks {
                if block.exited.is_some() {
                    continue;
                }
                let Some(reason) = busy_reason(block.activity.as_ref()) else { continue };
                terminals.push(json!({
                    "block_id": block.block_id,
                    "window_id": block.window_id,
                    "session_id": block.session_id,
                    "agent": block.agent,
                    "name": display_name(block),
                    "reason": reason,
                }));
            }
        }
    }
    json!({ "count": terminals.len(), "terminals": terminals })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn activity(phase: Phase, seen: bool, background: bool) -> BlockActivity {
        let mut a = BlockActivity::idle(0);
        a.phase = phase;
        a.seen = seen;
        if background {
            a.background = Some(serde_json::from_value(json!({
                "phase": "turn_ended", "own_turn_over": true, "agents": 1, "shells": 0, "other": 0, "tasks": []
            })).expect("background"));
        }
        a
    }

    #[test]
    fn working_blocked_and_unseen_count_idle_and_seen_do_not() {
        assert_eq!(busy_reason(Some(&activity(Phase::Working, true, false))), Some("working"));
        assert_eq!(busy_reason(Some(&activity(Phase::Blocked, true, false))), Some("blocked"));
        assert_eq!(busy_reason(Some(&activity(Phase::Done, false, false))), Some("unseen"));
        assert_eq!(busy_reason(Some(&activity(Phase::Error, false, false))), Some("unseen"));
        assert_eq!(busy_reason(Some(&activity(Phase::Done, true, false))), None);
        assert_eq!(busy_reason(Some(&activity(Phase::Idle, true, false))), None);
        assert_eq!(busy_reason(Some(&activity(Phase::Idle, true, true))), Some("working"), "background work still runs");
        assert_eq!(busy_reason(None), None, "a shell with no activity");
    }
}
