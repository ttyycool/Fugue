//! Relay to Agent from the Web Shell: the page's version of the app's palette page (`AgentRelay`
//! `.swift`, `performAgentRelay`). The handoff packet is the server's port of the app's builder
//! (`bridge::relay`, as the Feishu launcher's relay uses it): the source pane's terminal tail
//! and viewport, its agent's transcript (`dual_track`), the folder's git state, written to
//! `.fugue/relay/` in the pane's folder. The target agent then starts with the kickoff prompt
//! through `agent.launch`, in a split right of the source, a new tab, or (sibling pane) the
//! prompt is typed into another pane of the tab: an agent there gets the prompt, a shell the
//! agent's command line.
//!
//! Request: `{action: "relay", pane, target, disposition: splitRight|newTab|siblingPane,
//! sibling?, role?, instruction?, copy?}`. With `copy: true` nothing starts and the answer
//! carries the packet's Markdown (the app's Copy Handoff Packet).
//!
//! Each relay a page makes is kept, newest first, 20 at most, as the app keeps its
//! `agentRelayHistory` (in memory, per server here as per window there), and gives each pane its
//! relay partner (`relayPartnerPane`): the tree's `relays` (`{<pane>: <partner pane>}`). Then:
//! - `{action: "relayReturn", pane, instruction?}`: Return Findings to the partner
//!   (`returnRelayFindingsToPartner`): a partner in the same tab gets a sibling relay with the
//!   Continue role; one in another tab gets the prompt (an agent there) or the agent's command
//!   line (a shell), and the page opens it.
//! - `{action: "relayCompare", pane, role?, instruction?, secondNewTab?}`: Compare Claude Code &
//!   Codex Side-by-Side (`performParallelAgentComparison`): two relays split right of the source,
//!   the first to Claude Code (Codex when the source runs Claude Code), the second to Codex
//!   (Claude Code after Codex); the second below (`secondDirection: down`) or
//!   in a new tab (`secondNewTab`) when the page says a second split right would not fit (the
//!   app's `canSplit` / best fit). Both agents must be installed.
//!
//! The Mac app tells the server of the relays it starts in server-hosted panes (`relay.note`,
//! feature `relay.v1`): they join this history, so Return Findings, Focus Relay Partner and the
//! partner rows work on the web for panes the app relayed. Every relay kept, a page's or the
//! app's, goes to the server's clients as event `relay.noted`, and the app takes the pages' ones
//! into its own history. The history is in memory: the server's terminals end with it.

use super::{block_title, same_page_id, NavOutcome, WebTerminalState};
use fugue_conversations::agent_relay::{
    build_packet, relay_transcript_from_structured, AgentRelayDisposition, AgentRelayHarness, AgentRelayPacket,
    AgentRelayPreferences, AgentRelayRecord, AgentRelayRequest, AgentRelayRolePreset, AgentRelaySource, SystemGit,
    RELAY_CAPTURE_ROWS,
};
use fugue_protocol::{BlockSnapshot, SessionSnapshot, WindowSnapshot};
use serde_json::{json, Value};

/// The longest handoff instruction a page may send (the palette's query).
const MAX_INSTRUCTION: usize = 2000;
/// How many relays are kept (the app's `agentRelayHistory` cap).
const HISTORY: usize = 20;

type Located<'a> = (&'a SessionSnapshot, &'a WindowSnapshot, &'a BlockSnapshot);

fn find_live<'a>(sessions: &'a [SessionSnapshot], page: &str) -> Option<Located<'a>> {
    sessions.iter().find_map(|s| {
        s.windows.iter().find_map(|w| {
            w.blocks.iter().find(|b| same_page_id(&b.block_id, page) && b.exited.is_none()).map(|b| (s, w, b))
        })
    })
}

fn find_block<'a>(sessions: &'a [SessionSnapshot], block_id: &str) -> Option<Located<'a>> {
    sessions.iter().find_map(|s| {
        s.windows.iter().find_map(|w| w.blocks.iter().find(|b| b.block_id == block_id && b.exited.is_none()).map(|b| (s, w, b)))
    })
}

fn titles(block: &BlockSnapshot) -> Vec<&str> {
    [block.title.as_str(), block.label.as_deref().unwrap_or("")].into_iter().collect()
}

fn instruction_of(request: &Value) -> String {
    request.get("instruction").and_then(Value::as_str).unwrap_or("").trim().chars().take(MAX_INSTRUCTION).collect()
}

fn role_of(request: &Value, preferences: &AgentRelayPreferences) -> AgentRelayRolePreset {
    let raw = request.get("role").and_then(Value::as_str).unwrap_or("");
    AgentRelayRolePreset::ALL.into_iter().find(|r| r.raw() == raw).unwrap_or(preferences.default_role)
}

/// The handoff packet from `source` (`AgentRelayBuilder.buildPacket`).
fn packet_from(state: &WebTerminalState, at: Located, relay: AgentRelayRequest, preferences: &AgentRelayPreferences) -> AgentRelayPacket {
    let (session, _, block) = at;
    let plain = state.bridge.capture_plain(&block.block_id, true).unwrap_or_default();
    let lines: Vec<&str> = plain.lines().collect();
    let tail = lines[lines.len().saturating_sub(RELAY_CAPTURE_ROWS)..].join("\n");
    let viewport = state.bridge.capture_viewport(&block.block_id, false).unwrap_or_default();
    let transcript = relay_transcript_from_structured(&fugue_conversations::dual_track::extract_structured_transcript(block, &viewport));
    let source = AgentRelaySource {
        workspace_name: session.label.clone(),
        block_id: block.block_id.clone(),
        agent: block.agent.clone(),
        program_name: block.program_name.clone(),
        title: block.title.clone(),
        label: block.label.clone(),
        cwd: block.cwd.clone(),
        terminal_text: Some(tail),
        transcript,
    };
    build_packet(source, preferences, &relay, &SystemGit::default())
}

/// The agent's command line with the prompt (`agentLaunchCommandLine`).
fn launch_line(state: &WebTerminalState, target: AgentRelayHarness, kickoff: &str) -> Result<String, &'static str> {
    state
        .bridge
        .launch_agent(&json!({ "agent": target.agent_id(), "dry_run": true, "prompt": kickoff, "prompt_delivery": "inline" }))
        .ok()
        .and_then(|r| r.get("command_line").and_then(Value::as_str).map(String::from))
        .ok_or("agent")
}

/// `text` to the agent in `pane` (`deliverRelayInput`): Codex/TRAE's own queue, else typed with
/// Return once it shows (`agent_input`; 120 ms after it was too soon for Codex and TRAE).
fn type_into(state: &WebTerminalState, pane: &str, text: &str) -> Result<(), &'static str> {
    use fugue_conversations::agent_input::{deliver_prompt, type_and_submit, SubmitTiming};
    let sent = match state.bridge.get_block(pane) {
        Some(block) => deliver_prompt(state.bridge.as_ref(), &block, text).map(|_| ()),
        None => type_and_submit(state.bridge.as_ref(), pane, text, &SubmitTiming::for_text(text)).map(|_| ()),
    };
    sent.map_err(|_| "gone")
}

/// Starts `target` with the kickoff prompt in a split of `source` (on `direction`'s side), or a
/// new tab of its session; returns the new pane.
fn launch(state: &WebTerminalState, at: Located, target: AgentRelayHarness, kickoff: &str, badge: &str, new_tab: bool, direction: &str) -> Result<String, &'static str> {
    let (session, _, block) = at;
    let launcher = state.agent_launcher(target.agent_id()).ok_or("agent")?;
    let place = if new_tab {
        json!({ "kind": "new_window", "session_id": session.session_id })
    } else {
        json!({ "kind": "split", "block_id": block.block_id, "direction": direction })
    };
    let mut params = json!({ "agent": launcher.id, "target": place, "focus": true, "prompt": kickoff, "label": badge, "cwd": block.cwd });
    if block.cwd.trim().is_empty() {
        params.as_object_mut().map(|o| o.remove("cwd"));
    }
    let launched = state.bridge.launch_agent(&params).map_err(|_| "create")?;
    let new_block = launched.get("block_id").and_then(Value::as_str).ok_or("create")?.to_string();
    if new_tab {
        let _ = state.bridge.set_block_label(&new_block, badge);
    }
    Ok(new_block)
}

impl WebTerminalState {
    /// Keeps a relay that happened, newest first.
    fn note_relay(&self, source: &str, target: &str, packet: &AgentRelayPacket, relay: &AgentRelayRequest) {
        let record = AgentRelayRecord::new(
            source.to_string(),
            target.to_string(),
            packet.source_agent_label(),
            relay.target,
            relay.role,
            relay.disposition,
            relay.custom_instruction.clone(),
            packet.preferred_relative_packet_path().or_else(|| packet.saved_file_path.clone()),
        );
        self.remember_relay(record);
    }

    /// Keeps `record` (a page's relay, or one a client told of with `relay.note`), newest first,
    /// in place of an earlier copy with its id; owner pages redraw their relay partners and the
    /// server's clients hear `relay.noted`.
    pub fn remember_relay(&self, record: AgentRelayRecord) {
        {
            let mut relays = self.relays.lock();
            relays.retain(|r| r.id != record.id);
            relays.insert(0, record.clone());
            relays.truncate(HISTORY);
        }
        self.notify_nav_changed();
        self.bridge.relay_noted(&record);
    }

    /// The relays kept, newest first (`relay.list`).
    pub fn relays(&self) -> Vec<AgentRelayRecord> {
        self.relays.lock().clone()
    }

    /// `relayPartnerPane`: the newest relay `block` took part in whose other pane still runs.
    fn relay_partner<'a>(&self, sessions: &'a [SessionSnapshot], block: &str) -> Option<(Located<'a>, AgentRelayRecord)> {
        let relays = self.relays.lock();
        relays.iter().find_map(|record| {
            let other = if record.target_block_id == block {
                &record.source_block_id
            } else if record.source_block_id == block {
                &record.target_block_id
            } else {
                return None;
            };
            find_block(sessions, other).map(|at| (at, record.clone()))
        })
    }
}

/// The tree's `relays`: each live pane's relay partner, as the page names panes.
pub(super) fn partners(state: &WebTerminalState, sessions: &[SessionSnapshot]) -> Value {
    let mut out = serde_json::Map::new();
    if state.relays.lock().is_empty() {
        return Value::Object(out);
    }
    for block in sessions.iter().flat_map(|s| s.windows.iter()).flat_map(|w| w.blocks.iter()).filter(|b| b.exited.is_none()) {
        if let Some(((_, _, partner), _)) = state.relay_partner(sessions, &block.block_id) {
            out.insert(super::page_id(&block.block_id), json!(super::page_id(&partner.block_id)));
        }
    }
    Value::Object(out)
}

pub(super) fn perform(state: &WebTerminalState, request: &Value) -> Result<NavOutcome, &'static str> {
    let field = |k: &str| request.get(k).and_then(Value::as_str).unwrap_or("");
    let sessions = state.bridge.list_sessions();
    let at = find_live(&sessions, field("pane")).ok_or("gone")?;
    let (_, window, block) = at;
    let target = AgentRelayHarness::parse(field("target")).ok_or("target")?;
    let preferences = AgentRelayPreferences::standard();
    let role = role_of(request, &preferences);
    let disposition = match field("disposition") {
        "newTab" => AgentRelayDisposition::NewTab,
        "siblingPane" => AgentRelayDisposition::SiblingPane,
        _ => AgentRelayDisposition::SplitRight,
    };
    let copy_only = request.get("copy").and_then(Value::as_bool) == Some(true);
    // A sibling: the one asked for, else the tab's first other running pane.
    let sibling = (disposition == AgentRelayDisposition::SiblingPane)
        .then(|| {
            let others = || window.blocks.iter().filter(|b| b.block_id != block.block_id && b.exited.is_none());
            let asked = field("sibling");
            others().find(|b| !asked.is_empty() && same_page_id(&b.block_id, asked)).or_else(|| others().next())
        })
        .flatten();
    // Starting an agent needs it installed (the page lists only those).
    if !copy_only && sibling.is_none() && state.agent_launcher(target.agent_id()).is_none() {
        return Err("agent");
    }
    let relay = AgentRelayRequest { target, disposition, role, custom_instruction: instruction_of(request) };
    let packet = packet_from(state, at, relay.clone(), &preferences);
    if copy_only {
        return Ok(NavOutcome::with(json!({ "markdown": packet.render_markdown() })));
    }
    let kickoff = packet.build_kickoff_prompt(packet.preferred_relative_packet_path().as_deref());
    let badge = format!("{} · {}", target.label(), role.badge());

    if let Some(sibling) = sibling {
        deliver_to_sibling(state, sibling, target, &kickoff, &badge)?;
        state.note_relay(&block.block_id, &sibling.block_id, &packet, &relay);
        return Ok(NavOutcome::focus(sibling.block_id.clone()));
    }
    let new_tab = disposition == AgentRelayDisposition::NewTab;
    let new_block = launch(state, at, target, &kickoff, &badge, new_tab, "right")?;
    state.note_relay(&block.block_id, &new_block, &packet, &relay);
    Ok(if new_tab { NavOutcome::open(new_block) } else { NavOutcome::focus(new_block) })
}

/// An agent in the sibling takes the prompt; a shell takes the agent's command line and the
/// pane takes the relay's badge (`completeAgentRelay`).
fn deliver_to_sibling(state: &WebTerminalState, sibling: &BlockSnapshot, target: AgentRelayHarness, kickoff: &str, badge: &str) -> Result<(), &'static str> {
    let direct = AgentRelayHarness::detect(&sibling.program_name, &titles(sibling)).is_some();
    let text = if direct {
        kickoff.to_string()
    } else {
        let line = launch_line(state, target, kickoff)?;
        let _ = state.bridge.set_block_label(&sibling.block_id, badge);
        line
    };
    type_into(state, &sibling.block_id, &text)
}

/// Return Findings to the pane's relay partner (`returnRelayFindingsToPartner`).
pub(super) fn perform_return(state: &WebTerminalState, request: &Value) -> Result<NavOutcome, &'static str> {
    let sessions = state.bridge.list_sessions();
    let at = find_live(&sessions, request.get("pane").and_then(Value::as_str).unwrap_or("")).ok_or("gone")?;
    let (_, window, block) = at;
    let (partner_at, record) = state.relay_partner(&sessions, &block.block_id).ok_or("partner")?;
    let partner = partner_at.2;
    let preferences = AgentRelayPreferences::standard();
    let target = AgentRelayHarness::detect(&partner.program_name, &titles(partner))
        .or_else(|| AgentRelayHarness::parse(&record.source_agent_label))
        .unwrap_or(preferences.default_target);
    let given = instruction_of(request);
    let note = if given.is_empty() {
        format!("Apply the review findings and verification feedback from {}.", block_title(block, state.prefers_generated_titles()))
    } else {
        given
    };
    let role = AgentRelayRolePreset::ContinueTask;
    let relay = AgentRelayRequest { target, disposition: AgentRelayDisposition::SiblingPane, role, custom_instruction: note };
    let packet = packet_from(state, at, relay.clone(), &preferences);
    let kickoff = packet.build_kickoff_prompt(packet.preferred_relative_packet_path().as_deref());
    let same_tab = window.blocks.iter().any(|b| b.block_id == partner.block_id);
    if same_tab {
        let badge = format!("{} · {}", target.label(), role.badge());
        deliver_to_sibling(state, partner, target, &kickoff, &badge)?;
    } else {
        // `completeReturnRelayToPartner`: the partner keeps its label.
        let running = AgentRelayHarness::detect(&partner.program_name, &titles(partner)).is_some();
        let text = if running { kickoff } else { launch_line(state, target, &kickoff)? };
        type_into(state, &partner.block_id, &text)?;
    }
    state.note_relay(&block.block_id, &partner.block_id, &packet, &relay);
    Ok(if same_tab { NavOutcome::focus(partner.block_id.clone()) } else { NavOutcome::open(partner.block_id.clone()) })
}

/// The comparison's two agents for a source running `current` (`performParallelAgentComparison`
/// with Claude Code and Codex).
pub(super) fn compare_targets(current: Option<AgentRelayHarness>) -> (AgentRelayHarness, AgentRelayHarness) {
    let (primary, secondary) = (AgentRelayHarness::Claude, AgentRelayHarness::Codex);
    let first = if current == Some(primary) { secondary } else { primary };
    let second = match first {
        AgentRelayHarness::Claude => AgentRelayHarness::Codex,
        _ => AgentRelayHarness::Claude,
    };
    (first, second)
}

/// Compare Claude Code & Codex Side-by-Side.
pub(super) fn perform_compare(state: &WebTerminalState, request: &Value) -> Result<NavOutcome, &'static str> {
    let sessions = state.bridge.list_sessions();
    let at = find_live(&sessions, request.get("pane").and_then(Value::as_str).unwrap_or("")).ok_or("gone")?;
    let block = at.2;
    let (first, second) = compare_targets(AgentRelayHarness::detect(&block.program_name, &titles(block)));
    // Both agents first: nothing starts unless both can.
    if state.agent_launcher(first.agent_id()).is_none() || state.agent_launcher(second.agent_id()).is_none() {
        return Err("agent");
    }
    let preferences = AgentRelayPreferences::standard();
    let role = role_of(request, &preferences);
    let second_new_tab = request.get("secondNewTab").and_then(Value::as_bool) == Some(true);
    let second_direction = if request.get("secondDirection").and_then(Value::as_str) == Some("down") { "down" } else { "right" };
    let mut last = (String::new(), false);
    for (target, new_tab, direction) in [(first, false, "right"), (second, second_new_tab, second_direction)] {
        let disposition = if new_tab { AgentRelayDisposition::NewTab } else { AgentRelayDisposition::SplitRight };
        let relay = AgentRelayRequest { target, disposition, role, custom_instruction: instruction_of(request) };
        let packet = packet_from(state, at, relay.clone(), &preferences);
        let kickoff = packet.build_kickoff_prompt(packet.preferred_relative_packet_path().as_deref());
        let badge = format!("{} · {}", target.label(), role.badge());
        let new_block = launch(state, at, target, &kickoff, &badge, new_tab, direction)?;
        state.note_relay(&block.block_id, &new_block, &packet, &relay);
        last = (new_block, new_tab);
    }
    Ok(if last.1 { NavOutcome::open(last.0) } else { NavOutcome::focus(last.0) })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// `performParallelAgentComparison(primary: .claude, secondary: .codex)`'s two targets.
    #[test]
    fn the_comparison_picks_the_apps_two_agents() {
        use AgentRelayHarness::*;
        assert_eq!(compare_targets(None), (Claude, Codex));
        assert_eq!(compare_targets(Some(Codex)), (Claude, Codex));
        assert_eq!(compare_targets(Some(Claude)), (Codex, Claude));
        assert_eq!(compare_targets(Some(Cursor)), (Claude, Codex));
    }
}
