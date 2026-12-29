use crate::activity::BlockActivity;
use crate::model::{AgentCommandRun, ProgramStatusRecord};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

/// The server understands PTY holders and the server.restart RPC.
pub const PTY_HOLDERS_FEATURE: &str = "pty_holders.v1";

/// A holder-aware server may still have direct terminals. Both conditions
/// must hold before a client can skip the destructive restart confirmation.
pub fn terminals_survive_restart(info: &Value) -> bool {
    info["features"]
        .as_array()
        .is_some_and(|features| features.iter().any(|f| f == PTY_HOLDERS_FEATURE))
        && info["pty_holders"]["terminals_survive_restart"] == true
}

/// After a failed handoff, only an explicit change on the same running
/// daemon warrants a new destructive restart warning. A failed read, older
/// server, or missing capability is inconclusive.
pub fn restart_would_end_terminals(info: &Value, pid: u64) -> bool {
    pid != 0 && info["server_pid"].as_u64() == Some(pid)
        && info["features"].as_array().is_some_and(|items| {
            items.iter().any(|f| f == PTY_HOLDERS_FEATURE)
        })
        && info["pty_holders"]["terminals_survive_restart"] == false
        && info["block_count"].as_u64().is_some_and(|count| count > 0)
}

#[test]
fn a_failed_handoff_requires_positive_evidence_before_offering_a_destructive_restart() {
    use serde_json::json;
    let mut v = json!({"server_pid": 7, "block_count": 1, "features": ["pty_holders.v1"]});
    assert!(!restart_would_end_terminals(&v, 7));
    v["pty_holders"] = json!({"terminals_survive_restart": false});
    assert!(restart_would_end_terminals(&v, 7));
    assert!(!restart_would_end_terminals(&v, 8));
    v["features"] = json!([]);
    assert!(!restart_would_end_terminals(&v, 7));
}

#[test]
fn holder_capability_requires_both_advertisement_and_current_state() {
    use serde_json::json;
    let mut info = json!({"pty_holders":{"terminals_survive_restart":true}});
    assert!(!terminals_survive_restart(&info));
    info["features"] = json!(["pty_holders.restart.v1"]);
    assert!(!terminals_survive_restart(&info));
    info["features"] = json!(["pty_holders.v1"]);
    assert!(terminals_survive_restart(&info));
    info["pty_holders"]["terminals_survive_restart"] = json!(false);
    assert!(!terminals_survive_restart(&info));
    info["pty_holders"]["terminals_survive_restart"] = json!("true");
    assert!(!terminals_survive_restart(&info));
    assert!(!terminals_survive_restart(&Value::Null));
}


#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RpcRequest {
    pub id: String,
    pub method: String,
    #[serde(default)]
    pub params: Value,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RpcResponse {
    pub id: String,
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// More of the error for a client that words it itself (`agent_command_*` errors: `code` and
    /// `AgentCommandDetails`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_data: Option<Value>,
}

impl RpcResponse {
    pub fn ok(id: impl Into<String>, result: Value) -> Self {
        Self {
            id: id.into(),
            ok: true,
            result: Some(result),
            error: None,
            error_data: None,
        }
    }

    pub fn err(id: impl Into<String>, error: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            ok: false,
            result: None,
            error: Some(error.into()),
            error_data: None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ServerEvent {
    pub seq: u64,
    pub event: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub window_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub block_id: Option<String>,
    pub payload: Value,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SnapshotFormat {
    Ghostsnp,
    Vt,
    /// Negotiated by vt_images.v1. Servers may still reply with plain Vt
    /// when there is no graphics state in the active screen.
    #[serde(rename = "vt_images")]
    VtImages,
}

impl Default for SnapshotFormat {
    fn default() -> Self {
        Self::Ghostsnp
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SubscribeBlockPayload {
    pub block_id: String,
    pub stream_id: u32,
    #[serde(default)]
    pub format: SnapshotFormat,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnsubscribeBlockPayload {
    pub block_id: String,
    pub stream_id: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PtyResizePayload {
    pub block_id: String,
    pub cols: u16,
    pub rows: u16,
    #[serde(default = "default_cell_width")]
    pub cell_width: u32,
    #[serde(default = "default_cell_height")]
    pub cell_height: u32,
}

fn default_cell_width() -> u32 {
    9
}
fn default_cell_height() -> u32 {
    20
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SnapshotBeginPayload {
    pub block_id: String,
    pub stream_id: u32,
    pub seq: u64,
    pub format: SnapshotFormat,
    pub cols: u16,
    pub rows: u16,
    pub total_bytes: usize,
    /// VT snapshots only: the rows where a shell prompt starts (OSC 133;A), counted from the top
    /// of the active screen (history rows are negative). The VT text carries no prompt marks, so
    /// a client's Jump to Prompt needs these. Absent from older servers.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompts: Option<Vec<i64>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SnapshotReadyPayload {
    pub block_id: String,
    pub stream_id: u32,
    pub seq: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BlockMetaPayload {
    pub block_id: String,
    pub title: String,
    pub label: Option<String>,
    pub program_name: String,
    pub cwd: String,
    pub pid: i32,
    pub foreground_group: i32,
    pub exited: Option<i32>,
    #[serde(default)]
    pub statuses: BTreeMap<String, ProgramStatusRecord>,
    /// Set only on the `BlockMeta` frame the server sends every subscriber each time a client
    /// asks to resize the PTY (including the client that asked). It is ordered with `PtyOutput`:
    /// output before it was drawn at the old size, output after it at this one. A client that
    /// renders the block resizes its own grid here, or the program's redraws for another
    /// client's size garble its screen until something resizes the PTY again.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pty_size: Option<PtySizePayload>,
    /// The block's activity as the server resolves it (`activity.v1`); absent from older servers.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub activity: Option<BlockActivity>,
    /// The block's canonical agent id (`agent_meta.v1`), as in `BlockSnapshot::agent`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    /// The agent conversation's title (`agent_meta.v1`), as in `BlockSnapshot::agent_title`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_title: Option<String>,
    /// Conversation verified by the agent store or hosted app-server.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_resume_id: Option<String>,
    /// As in `BlockSnapshot::agent_command` (`agent_commands.v1`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_command: Option<AgentCommandRun>,
    /// As in `BlockSnapshot::own_account` (`agent_commands.v1`).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub own_account: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct PtySizePayload {
    pub cols: u16,
    pub rows: u16,
    pub cell_width: u32,
    pub cell_height: u32,
}
