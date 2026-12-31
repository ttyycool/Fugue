//! Prepare one handoff or both sides of Compare from a single live source.
//! This operation never launches a process in the terminal or records a delivery.
use super::*;
use anyhow::{ensure, Context, Result};
use fugue_conversations::agent_relay::{
    assemble_packet, capture_context, relay_transcript_from_structured, AgentRelayDisposition,
    AgentRelayHarness, AgentRelayPreferences, AgentRelayRequest, AgentRelayRolePreset,
    AgentRelaySource, AgentRelaySourceSnapshot, SystemGit, RELAY_CAPTURE_ROWS,
};
use serde::Deserialize;
use std::path::Path;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Target {
    target: AgentRelayHarness,
    disposition: AgentRelayDisposition,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Prepare {
    block_id: String,
    // A stale-selection guard only. Never use a client path for filesystem access.
    cwd: String,
    role: AgentRelayRolePreset,
    targets: Vec<Target>,
    #[serde(default)]
    instruction: String,
    #[serde(default)]
    copy: bool,
}

impl Prepare {
    fn parse(params: &Value) -> Result<Self> {
        let request: Self = serde_json::from_value(params.clone())?;
        ensure!(
            !request.block_id.is_empty() && !request.cwd.is_empty(),
            "Missing relay source"
        );
        ensure!(
            matches!(request.targets.len(), 1 | 2) && (!request.copy || request.targets.len() == 1),
            "Invalid relay targets"
        );
        ensure!(
            request.instruction.chars().count() <= 2000,
            "Handoff instruction too long"
        );
        Ok(request)
    }
}

pub(super) fn run(state: &Arc<ServerState>, params: &Value) -> Result<Value> {
    let req = Prepare::parse(params)?;
    let source = state
        .get_block(&req.block_id)
        .context("Source pane closed")?;
    let block = source.snapshot();
    ensure!(
        block.exited.is_none() && block.cwd == req.cwd,
        "Source pane changed"
    );
    let dir = Path::new(&block.cwd);
    ensure!(
        dir.is_absolute() && dir.is_dir(),
        "Workspace folder no longer exists"
    );
    let session = state
        .session_snapshot(&block.session_id)
        .context("Session closed")?;
    let plain = source.format_plain(true, false).unwrap_or_default();
    let mut tail: Vec<_> = plain.lines().rev().take(RELAY_CAPTURE_ROWS).collect();
    tail.reverse();
    let viewport = source.format_viewport(false).unwrap_or_default();
    let transcript = relay_transcript_from_structured(
        &fugue_conversations::dual_track::extract_structured_transcript(&block, &viewport),
    );
    let snapshot = AgentRelaySourceSnapshot::capture(
        AgentRelaySource {
            workspace_name: session.label,
            block_id: block.block_id,
            agent: block.agent,
            program_name: block.program_name,
            title: block.title,
            label: block.label,
            cwd: block.cwd,
            terminal_text: Some(tail.join("\n")),
            transcript,
        },
        &AgentRelayPreferences::standard(),
    );
    let git = SystemGit::default();
    let context = capture_context(&snapshot, &git);
    let mut packets = Vec::new();
    for target in req.targets {
        let current = state
            .get_block(&req.block_id)
            .context("Source pane closed")?
            .snapshot();
        ensure!(
            current.exited.is_none()
                && current.cwd == snapshot.cwd
                && current.session_id == block.session_id,
            "Source pane changed"
        );
        let packet = assemble_packet(
            &snapshot,
            &AgentRelayRequest {
                target: target.target,
                disposition: target.disposition,
                role: req.role,
                custom_instruction: req.instruction.clone(),
            },
            Some(context.clone()),
            &git,
        );
        let saved = packet.saved_archive_relative_path.is_some();
        ensure!(
            saved || req.copy,
            "Cannot write the handoff in this workspace"
        );
        packets.push(json!({
            "archive":saved.then(|| packet.archive_file_name()),
            "source_label":packet.source_agent_label(),
            "markdown":req.copy.then(|| packet.render_markdown()),
        }));
    }
    Ok(json!({"packets":packets}))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn accepts_single_or_paired_handoffs_without_arbitrary_paths() {
        let target = json!({"target":"antigravity","disposition":"splitRight"});
        let mut req = json!({"block_id":"block:a", "cwd":"project", "role":"reviewAndTest", "targets":[target]});
        assert!(Prepare::parse(&req).is_ok());
        req["targets"]
            .as_array_mut()
            .unwrap()
            .push(json!({"target":"codex", "disposition":"newTab"}));
        assert_eq!(Prepare::parse(&req).unwrap().targets.len(), 2);
        req["copy"] = json!(true);
        assert!(Prepare::parse(&req).is_err());
        req["copy"] = json!(false);
        req["archive"] = json!("custom.md");
        assert!(Prepare::parse(&req).is_err());
    }

    #[test]
    fn validates_every_target_before_writing() {
        let mut req =
            json!({"block_id":"block:b","cwd":"project","role":"continueTask","targets":[]});
        assert!(Prepare::parse(&req).is_err());
        req["targets"] = json!([{"target":"claude","disposition":"siblingPane"},{"target":"bad","disposition":"newTab"}]);
        assert!(Prepare::parse(&req).is_err());
        req["targets"][1]["target"] = json!("codex");
        req["instruction"] = json!("字".repeat(2001));
        assert!(Prepare::parse(&req).is_err());
    }
}
