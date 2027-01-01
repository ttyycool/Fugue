use crate::state::{normalize_id, ServerState, SERVER_FEATURES, SERVER_VERSION};
use fugue_conversations::folder_wait::within;
use fugue_protocol::{FeishuConfigDto, RpcRequest, RpcResponse};
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::Duration;

/// How long reading a terminal's folder may take once it has opened (`folder_wait`), and Git there.
const FOLDER_WAIT: Duration = Duration::from_secs(15);
const GIT_WAIT: Duration = Duration::from_secs(50);

/// `server.info` / `server.version` feature: `block.submit_prompt {block_id, text}`, a prompt typed
/// and submitted for a client (`fugue_conversations::agent_input::type_and_submit`): Fugue Agents' desktop.
pub const SUBMIT_PROMPT_FEATURE: &str = "block.submit_prompt";
/// The longest text `block.submit_prompt` takes, in characters (the web page's `deckSend` limit).
pub const SUBMIT_PROMPT_MAX: usize = 32_000;

pub fn handle_rpc(state: &Arc<ServerState>, req: RpcRequest) -> RpcResponse {
    match dispatch(state, &req.method, &req.params) {
        Ok(val) => {
            // `settings.changed` for the settings areas the call changed (`settings_events`).
            crate::settings_events::after_rpc(state, &req.method, &req.params);
            RpcResponse::ok(req.id, val)
        }
        Err(err) => {
            let own = err.downcast_ref::<fugue_conversations::own_command::OwnCommandError>();
            let error_data = own.and_then(|own| {
                let mut data = serde_json::to_value(own.details()).ok()?;
                data["code"] = json!(own.code());
                Some(data)
            });
            RpcResponse { error_data, ..RpcResponse::err(req.id, err.to_string()) }
        }
    }
}

/// `feishu.debug_inbound` exists only for tests that run their own server.
fn feishu_debug_inbound_enabled() -> bool {
    std::env::var("FUGUE_FEISHU_DEBUG_INBOUND").is_ok_and(|v| v == "1")
}

/// `feishu.debug_fake` exists only in debug builds started with `FUGUE_DEBUG_FAKE_FEISHU=1`
/// (web-parity.py's Feishu scenarios): a scratch server has no bot.
fn feishu_debug_fake_enabled() -> bool {
    cfg!(debug_assertions) && std::env::var("FUGUE_DEBUG_FAKE_FEISHU").is_ok_and(|v| v == "1")
}

fn str_arg<'a>(params: &'a Value, key: &str) -> Option<&'a str> {
    params.get(key).and_then(|v| v.as_str())
}

fn opt_str_arg<'a>(params: &'a Value, key: &str) -> anyhow::Result<Option<&'a str>> {
    match params.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.as_str())),
        Some(_) => Err(anyhow::anyhow!("bad_request: {key} must be a string")),
    }
}

fn i64_arg(params: &Value, key: &str) -> anyhow::Result<Option<i64>> {
    match params.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Number(n)) => {
            if let Some(i) = n.as_i64() {
                return Ok(Some(i));
            }
            if n.as_u64().is_some() {
                return Ok(Some(i64::MAX));
            }
            if let Some(f) = n.as_f64() {
                if f.is_finite() && f.fract() == 0.0 {
                    if f >= i64::MAX as f64 {
                        return Ok(Some(i64::MAX));
                    }
                    if f <= i64::MIN as f64 {
                        return Ok(Some(i64::MIN));
                    }
                    return Ok(Some(f as i64));
                }
            }
            Err(anyhow::anyhow!("bad_request: {key} must be an integer"))
        }
        Some(_) => Err(anyhow::anyhow!("bad_request: {key} must be an integer")),
    }
}

#[cfg(unix)]
fn restart_mode(params: &Value) -> anyhow::Result<crate::state::RestartMode> {
    let raw = str_arg(params, "mode").unwrap_or("auto");
    crate::state::RestartMode::parse(raw).ok_or_else(|| anyhow::anyhow!("mode must be handover, respawn or auto"))
}

fn bool_arg(params: &Value, key: &str) -> Option<bool> {
    params.get(key).and_then(|v| v.as_bool())
}

fn u16_arg(params: &Value, key: &str, default: u16) -> u16 {
    params
        .get(key)
        .and_then(|v| v.as_u64())
        .map(|n| n.min(u16::MAX as u64) as u16)
        .unwrap_or(default)
}

fn command_arg(params: &Value) -> Option<Vec<String>> {
    params.get("command").and_then(|v| v.as_array()).map(|arr| {
        arr.iter()
            .filter_map(|x| x.as_str().map(String::from))
            .collect()
    })
}

/// Notifies the Feishu bridge when a block is created by session restore (`restored: true` or
/// `restored_from_block_id`), migrating any flat group binding before any reconcile tick runs.
fn note_restored_feishu_block(state: &ServerState, params: &Value, block_id: &str) {
    let restored = bool_arg(params, "restored").unwrap_or(false);
    let restored_from = str_arg(params, "restored_from_block_id")
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if restored || restored_from.is_some() {
        state.feishu().note_restored_block(block_id, restored_from);
    }
}

fn string_list(params: &Value, key: &str) -> Option<Vec<String>> {
    params.get(key).and_then(|v| v.as_array()).map(|arr| {
        arr.iter()
            .filter_map(|x| x.as_str().map(String::from))
            .collect()
    })
}

fn dispatch(state: &Arc<ServerState>, method: &str, params: &Value) -> anyhow::Result<Value> {
    // The hosted Codex/TRAE app-server (`app_server/rpc.rs`).
    if crate::app_server::rpc::handles(method) {
        return crate::app_server::rpc::dispatch(state, method, params, false);
    }
    // Agent catalog, launch and integrations (`agent_launch/rpc.rs`).
    if method.starts_with("agent.") {
        if let Some(result) = crate::agent_launch::rpc::dispatch(state, method, params) {
            return result;
        }
    }
    // Folders on this machine (`fs_rpc`).
    if crate::fs_rpc::handles(method) {
        return crate::fs_rpc::dispatch(state, method, params);
    }
    match method {
        "server.version" => {
            let mut version = json!({
                "protocol": 1,
                "server_pid": std::process::id(),
                "version": SERVER_VERSION,
                "features": SERVER_FEATURES,
            });
            crate::build_identity::current().write_into(&mut version);
            Ok(version)
        }
        "server.state" => Ok(serde_json::to_value(state.snapshot())?),
        "server.info" => Ok(state.info_json()),
        "server.ping" => Ok(json!({ "pong": true })),
        // One `fugue` CLI op request, as the CLI writes it to the control socket:
        // `{"request": {"op": "send", "block": "…", "text": "…"}}`. `fugue --host NAME` uses it.
        "control" => {
            let request = params
                .get("request")
                .cloned()
                .ok_or_else(|| anyhow::anyhow!("request required"))?;
            crate::legacy_control::run_request(state, request)
        }
        // Peers (`peers.rs`): `peer.register` and `peer.call` need the connection, so the
        // transport answers them; listing needs nothing more.
        "peer.list" => Ok(json!({ "peers": state.peers().names() })),
        "peer.register" | "peer.call" | "peer.reply" => Err(anyhow::anyhow!(
            "{method} is only available on a live connection"
        )),
        // The server's one configuration (`server-config.json`): HTTP port, LAN, token, relay.
        "server.get_config" => Ok(state.server_config_json()),
        "server.set_config" => state.update_server_config(params),
        "server.shutdown" => {
            if bool_arg(params, "only_if_empty") == Some(true) {
                state.prepare_empty_stop()?;
            }
            state.request_stop(crate::state::StopRequest::STOP);
            Ok(json!({ "ok": true, "shutting_down": true }))
        }
        // A restart (`pty_holders.v1`): `keep_terminals` (default true) hands the terminals to
        // the next server, their programs running on in their holders; `relaunch` (default false)
        // starts this binary again instead of exiting for whoever starts the next one
        // (`state/handoff.rs`).
        "server.restart" => {
            let keep = bool_arg(params, "keep_terminals").unwrap_or(true);
            let relaunch = bool_arg(params, "relaunch").unwrap_or(false);
            if relaunch && !cfg!(any(unix, windows)) {
                return Err(anyhow::anyhow!("automatic relaunch is not supported on this platform"));
            }
            if keep && !state.can_keep_terminals() {
                return Err(anyhow::anyhow!(
                    "this server starts its terminals itself (PTY holders are off): a restart would end them"
                ));
            }
            if !keep && bool_arg(params, "only_if_empty") == Some(true) {
                state.prepare_empty_stop()?;
            }
            #[cfg(windows)]
            let holders = if keep { state.prepare_held_restart()? } else { state.holders_info() };
            #[cfg(not(windows))]
            let holders = state.holders_info();
            state.request_stop(crate::state::StopRequest { restart: true, keep_terminals: keep, relaunch });
            Ok(json!({
                "ok": true,
                "restarting": true,
                "keep_terminals": keep,
                "relaunch": relaunch,
                "kept": if keep { holders["holder_blocks"].clone() } else { json!(0) },
                "ending": if keep { holders["direct_blocks"].clone() } else { json!(holders["holder_blocks"].as_u64().unwrap_or(0) + holders["direct_blocks"].as_u64().unwrap_or(0)) },
            }))
        }

        // Restarting holders under the server's control (`pty_holders.restart.v1`,
        // `state/holder_restart.rs`): `mode` "handover" (the program runs on), "respawn" (the
        // terminal starts again in the same block, its agent conversation resumed) or "auto".
        #[cfg(unix)]
        "block.restart_holder" => {
            let bid = str_arg(params, "block_id").ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let mode = restart_mode(params)?;
            state.restart_holder(bid, mode)
        }
        #[cfg(unix)]
        "server.restart_holders" => {
            let mode = restart_mode(params)?;
            let blocks = params.get("blocks").and_then(Value::as_array).map(|a| {
                a.iter().filter_map(|v| v.as_str().map(String::from)).collect::<Vec<_>>()
            });
            let only_outdated = bool_arg(params, "only_outdated").unwrap_or(false);
            Ok(state.restart_holders(blocks, mode, only_outdated))
        }

        // Sessions
        "session.list" => Ok(json!({ "sessions": state.snapshot().sessions })),
        "session.create" => {
            let label = str_arg(params, "label").map(String::from);
            // `require_cwd: true`: a missing folder is an error, not home (`fs_rpc`).
            let cwd = crate::fs_rpc::required_cwd(params)?;
            let command = command_arg(params);
            let cols = u16_arg(params, "cols", 80);
            let rows = u16_arg(params, "rows", 24);
            // `feishu_route` for the session's first tab and `feishu_default_route` for the
            // session: what a client hands back when it restores them (`feishu_routes`).
            let route = crate::feishu_routes::NewTabRoute::from_params(params)?;
            let session = state.create_session(label, cwd, command, cols, rows)?;
            // A default handed back is inherited like a restored tab's: nobody chose it now.
            let restored = crate::feishu_routes::apply_default_to_new_session(state, &session.session_id, params)
                || bool_arg(params, "restored").unwrap_or(false);
            let restored_from_session = str_arg(params, "restored_from_session_id")
                .map(str::trim)
                .filter(|s| !s.is_empty());
            if restored || restored_from_session.is_some() {
                state
                    .feishu()
                    .note_restored_session(&session.session_id, restored_from_session, &session.label);
            }
            if let Some(block) = session.windows.first().and_then(|w| w.blocks.first()) {
                note_restored_feishu_block(state, params, &block.block_id);
                crate::feishu_routes::apply_to_new_tab(state, block, &route, restored);
            }
            let snap = serde_json::to_value(session)?;
            crate::activity_rpc::mark_restored(state, params, &snap);
            Ok(snap)
        }
        "session.view" => {
            let sid = str_arg(params, "session_id")
                .ok_or_else(|| anyhow::anyhow!("session_id required"))?;
            let snap = state
                .session_snapshot(sid)
                .ok_or_else(|| anyhow::anyhow!("session not found: {sid}"))?;
            Ok(serde_json::to_value(snap)?)
        }
        "session.set_label" => {
            let sid = str_arg(params, "session_id")
                .ok_or_else(|| anyhow::anyhow!("session_id required"))?;
            let label = str_arg(params, "label").unwrap_or("").to_string();
            state.set_session_label(sid, label)?;
            Ok(json!({ "ok": true }))
        }
        "session.destroy" => {
            let sid = str_arg(params, "session_id")
                .ok_or_else(|| anyhow::anyhow!("session_id required"))?;
            state.destroy_session(sid)?;
            Ok(json!({ "ok": true }))
        }

        // Windows (Tabs)
        "window.new" | "session.new_window" => {
            let sid = str_arg(params, "session_id");
            let label = str_arg(params, "label")
                .or_else(|| str_arg(params, "window_label"))
                .map(String::from);
            let cwd = crate::fs_rpc::required_cwd(params)?;
            let command = command_arg(params);
            let focus = bool_arg(params, "focus").unwrap_or(true);
            let cols = u16_arg(params, "cols", 80);
            let rows = u16_arg(params, "rows", 24);
            // The tab inherits its session's default Feishu group; `feishu_route` opts out
            // (`"none"`) or names the group of a restored tab (`feishu_routes`).
            let route = crate::feishu_routes::NewTabRoute::from_params(params)?;
            let opened = state.new_window(sid, label, cwd, command, focus, cols, rows)?;
            note_restored_feishu_block(state, params, &opened.block_id);
            crate::feishu_routes::apply_to_new_tab(state, &opened, &route, bool_arg(params, "restored").unwrap_or(false));
            let block = serde_json::to_value(opened)?;
            crate::activity_rpc::mark_restored(state, params, &block);
            Ok(block)
        }
        "window.close" | "session.close_window" => {
            let wid = str_arg(params, "window_id")
                .ok_or_else(|| anyhow::anyhow!("window_id required"))?;
            state.close_window(wid)?;
            Ok(json!({ "ok": true }))
        }
        // The tab menu's Move Tab to: the window and its running blocks go to another session,
        // or to a new one made under `to_session_id` with `create`.
        "window.move" => {
            let wid = str_arg(params, "window_id")
                .ok_or_else(|| anyhow::anyhow!("window_id required"))?;
            let sid = str_arg(params, "to_session_id")
                .ok_or_else(|| anyhow::anyhow!("to_session_id required"))?;
            let create = bool_arg(params, "create").unwrap_or(false);
            let label = str_arg(params, "label").map(String::from);
            let index = params
                .get("index")
                .and_then(|v| v.as_u64())
                .map(|n| n as usize);
            let focus = bool_arg(params, "focus").unwrap_or(true);
            let snap = state.move_window(wid, sid, create, label, index, focus)?;
            Ok(serde_json::to_value(snap)?)
        }
        // Move Tab Up / Down and a tab dragged along the strip: the session's windows in the
        // order the client shows them.
        "session.reorder_windows" => {
            let sid = str_arg(params, "session_id")
                .ok_or_else(|| anyhow::anyhow!("session_id required"))?;
            let ids = string_list(params, "window_ids")
                .ok_or_else(|| anyhow::anyhow!("window_ids required"))?;
            let order = state.reorder_windows(sid, &ids)?;
            Ok(json!({ "session_id": normalize_id(sid, "session"), "window_ids": order }))
        }
        // Move Session Up / Down and a session dragged in the sidebar.
        "session.reorder" => {
            let ids = string_list(params, "session_ids")
                .ok_or_else(|| anyhow::anyhow!("session_ids required"))?;
            let order = state.reorder_sessions(&ids)?;
            Ok(json!({ "session_ids": order }))
        }
        // `fugue session move` / `fugue api call session.move`: move one session by `step`,
        // `before_session_id`, one-based `index`, or last when none is given.
        "session.move" => {
            let sid = opt_str_arg(params, "session_id")?;
            let bid = opt_str_arg(params, "block_id")?;
            let wid = opt_str_arg(params, "window_id")?;
            let before = opt_str_arg(params, "before_session_id")?;
            let index = i64_arg(params, "index")?;
            let step = i64_arg(params, "step")?;
            let placement_count =
                before.is_some() as usize + index.is_some() as usize + step.is_some() as usize;
            if placement_count > 1 {
                anyhow::bail!(
                    "bad_request: pass at most one of before_session_id, index or step"
                );
            }
            let target = if let Some(step) = step {
                crate::state::SessionMoveTarget::Step(step)
            } else if let Some(before) = before {
                crate::state::SessionMoveTarget::Before(before.to_string())
            } else if let Some(index) = index {
                crate::state::SessionMoveTarget::Index(index)
            } else {
                crate::state::SessionMoveTarget::Last
            };
            let outcome = state.move_session(sid, bid, wid, target)?;
            let mut out = json!({
                "session_id": outcome.session_id,
                "index": outcome.index,
            });
            if let Some(moved) = outcome.moved {
                out["moved"] = json!(moved);
            }
            Ok(out)
        }
        "window.rename" | "session.set_window_label" => {
            let wid = str_arg(params, "window_id")
                .ok_or_else(|| anyhow::anyhow!("window_id required"))?;
            let label = str_arg(params, "label").unwrap_or("").to_string();
            state.set_window_label(wid, label)?;
            Ok(json!({ "ok": true }))
        }
        // `agent_meta.v1`: a window's mute, for every client (`agent_meta.rs`).
        "window.set_muted" | "session.set_window_muted" => {
            let wid = str_arg(params, "window_id")
                .ok_or_else(|| anyhow::anyhow!("window_id required"))?;
            let muted = bool_arg(params, "muted")
                .ok_or_else(|| anyhow::anyhow!("muted must be true or false"))?;
            let muted = state.set_window_muted(wid, muted)?;
            Ok(json!({ "window_id": crate::state::normalize_id(wid, "window"), "muted": muted }))
        }
        // Divider ratios by split id, `{ratios: {<split_id>: <0…1>}}`: dragged in the Mac app or
        // the Web Shell. Unknown ids are skipped; `found` counts the others.
        "window.set_ratios" => {
            let ratios: Vec<(String, f64)> = params
                .get("ratios")
                .and_then(|v| v.as_object())
                .ok_or_else(|| anyhow::anyhow!("ratios required"))?
                .iter()
                .filter_map(|(id, r)| r.as_f64().map(|r| (id.clone(), r)))
                .collect();
            let found = state.set_split_ratios(&ratios)?;
            Ok(json!({ "ok": true, "found": found }))
        }
        "window.balance" => {
            let wid = str_arg(params, "window_id")
                .ok_or_else(|| anyhow::anyhow!("window_id required"))?;
            let changed = state.balance_window(wid)?;
            Ok(json!({ "ok": true, "changed": changed }))
        }
        // The Mac app's pane focus, for windows' focus order (`focus_order.v1`).
        "window.note_focus" => {
            let bid = str_arg(params, "block_id").ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            state.note_focus(bid)?;
            Ok(json!({ "ok": true }))
        }
        "window.focus" | "session.focus_window" => {
            let wid = str_arg(params, "window_id")
                .ok_or_else(|| anyhow::anyhow!("window_id required"))?;
            state.focus_window(wid)?;
            Ok(json!({ "ok": true }))
        }

        // Blocks (Panes)
        "block.split" | "session.new_split" => {
            let anchor = str_arg(params, "block_id")
                .or_else(|| str_arg(params, "anchor_id"))
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let direction = str_arg(params, "direction").unwrap_or("right");
            let ratio = params
                .get("ratio")
                .and_then(|v| v.as_f64())
                .map(|r| if r > 1.0 { r / 100.0 } else { r })
                .unwrap_or(0.5);
            let cwd = crate::fs_rpc::required_cwd(params)?;
            let command = command_arg(params);
            let label = str_arg(params, "label").map(String::from);
            let focus = bool_arg(params, "focus").unwrap_or(true);
            let split_id = str_arg(params, "split_id").map(String::from);
            let opened = state.split_block_with_id(anchor, direction, ratio, cwd, command, label, focus, split_id)?;
            note_restored_feishu_block(state, params, &opened.block_id);
            let block = serde_json::to_value(opened)?;
            crate::activity_rpc::mark_restored(state, params, &block);
            Ok(block)
        }
        "block.close" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let handoff = params.get("handoff").cloned().map(serde_json::from_value).transpose()?;
            state.close_block_checked(bid, handoff)?;
            Ok(json!({ "ok": true }))
        }
        "block.rename" | "session.set_block_label" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let label = str_arg(params, "label").unwrap_or("").to_string();
            state.set_block_label(bid, label)?;
            Ok(json!({ "ok": true }))
        }
        "block.focus" | "session.focus_block" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            state.focus_block(bid)?;
            Ok(json!({ "ok": true }))
        }
        "block.zoom" | "session.zoom_block" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let enabled = bool_arg(params, "zoom").or_else(|| bool_arg(params, "enabled"));
            let zoomed = state.zoom_block(bid, enabled)?;
            Ok(json!({ "zoomed": zoomed }))
        }
        "block.swap" | "session.swap_blocks" => {
            let a = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let b = str_arg(params, "other_block_id")
                .or_else(|| str_arg(params, "target_block_id"))
                .ok_or_else(|| anyhow::anyhow!("other_block_id required"))?;
            state.swap_blocks(a, b)?;
            // The session's revision now: the Mac app sets aside snapshots taken before.
            Ok(json!({ "ok": true, "revision": state.block_revision(a) }))
        }
        // A pane dragged onto an edge of another pane of its window (`direction`: left, right,
        // up, down): the Web Shell's pane drag, and the Mac app's when it keeps the server's
        // layout in step.
        "block.move" => {
            let a = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let b = str_arg(params, "target_block_id")
                .ok_or_else(|| anyhow::anyhow!("target_block_id required"))?;
            let direction = str_arg(params, "direction")
                .ok_or_else(|| anyhow::anyhow!("direction required"))?;
            state.move_block(a, b, direction)?;
            Ok(json!({ "ok": true }))
        }
        // Floating panes (`state_floating`). Frames are fractions of the window's floating canvas,
        // `{x, y, width, height}`.
        "block.float" | "session.float_block" => {
            let bid = str_arg(params, "block_id").ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let layer_id = state.float_block(bid, frame_arg(params.get("frame")))?;
            Ok(json!({ "ok": true, "layer_id": layer_id }))
        }
        "block.dock" => {
            let bid = str_arg(params, "block_id").ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            state.dock_block(bid, str_arg(params, "direction"))?;
            Ok(json!({ "ok": true }))
        }
        "block.new_floating" => {
            let anchor = str_arg(params, "block_id")
                .or_else(|| str_arg(params, "anchor_id"))
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let cwd = crate::fs_rpc::required_cwd(params)?;
            let command = command_arg(params);
            let label = str_arg(params, "label").map(String::from);
            let block = state.new_floating_block(anchor, frame_arg(params.get("frame")), cwd, command, label)?;
            Ok(serde_json::to_value(block)?)
        }
        // `{layers: [{layer_id, frame?, minimized?}]}`: all or nothing.
        "window.set_layers" => {
            let list = params
                .get("layers")
                .and_then(Value::as_array)
                .ok_or_else(|| anyhow::anyhow!("layers required"))?;
            let mut changes = Vec::new();
            for item in list {
                let layer_id = item
                    .get("layer_id")
                    .and_then(Value::as_str)
                    .ok_or_else(|| anyhow::anyhow!("layer_id required"))?;
                changes.push(crate::state::LayerChange {
                    layer_id: layer_id.to_string(),
                    frame: frame_arg(item.get("frame")),
                    minimized: item.get("minimized").and_then(Value::as_bool),
                });
            }
            state.set_layers(&changes)?;
            Ok(json!({ "ok": true }))
        }
        // The Mac app's tiled layout and floating layers for a window, as `session.view` has them.
        "window.set_floating" => {
            let wid = str_arg(params, "window_id").ok_or_else(|| anyhow::anyhow!("window_id required"))?;
            let layout: fugue_protocol::LayoutNode = serde_json::from_value(
                params.get("layout").cloned().ok_or_else(|| anyhow::anyhow!("layout required"))?,
            )?;
            let floating: Vec<fugue_protocol::FloatingLayerSnapshot> =
                serde_json::from_value(params.get("floating").cloned().unwrap_or_else(|| json!([])))?;
            state.set_floating(wid, layout, floating, str_arg(params, "focused_block_id"))?;
            // The session's revision now: the Mac app sets aside snapshots taken before.
            Ok(json!({ "ok": true, "revision": state.window_revision(wid) }))
        }
        // Move Pane to Tab (`window_id`) or Move Pane to New Tab (no `window_id`).
        // The Mac app sends the new tab's id (`new_window_id`) and the layouts it drew for the
        // windows the pane left and joined (`layouts`, as `window.set_floating` takes them).
        "block.move_to_window" => {
            let bid = str_arg(params, "block_id").ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let layouts = params
                .get("layouts")
                .and_then(Value::as_array)
                .map(|list| list.iter().map(crate::state::WindowLayoutSpec::from_json).collect::<anyhow::Result<Vec<_>>>())
                .transpose()?
                .unwrap_or_default();
            let (window_id, revision) =
                state.move_block_to_window_with(bid, str_arg(params, "window_id"), str_arg(params, "new_window_id"), &layouts)?;
            Ok(json!({ "ok": true, "window_id": window_id, "revision": revision }))
        }
        // Whether the block's Claude Code, Codex or TRAE is left to reopen by hand (`agent_launch::claude_setup`):
        // started by a launcher of its own, or with account, backend or config variables a new
        // terminal would not give it. Only the answer leaves the server, never a value.
        "agent.resume_by_hand" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let block = state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            // The registered command to reopen it with (`agent.launch {command_id, resume_id}`).
            let command_id = match block.runs_on(state) {
                crate::state::own_command_run::RunsOn::Command(command) => Some(command.id),
                _ => None,
            };
            Ok(json!({ "block_id": bid, "by_hand": block.resume_by_hand(), "command_id": command_id }))
        }
        "block.inspect" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let block = state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            Ok(serde_json::to_value(block.snapshot())?)
        }
        // `interrupt`: `data` is the key that stops the agent (Ctrl+C, Esc) from Fugue's own Stop. The
        // prompt Claude Code then puts back into its input box is deleted (`fugue_conversations::interrupt`).
        "block.write" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let data = str_arg(params, "data")
                .or_else(|| str_arg(params, "text"))
                .ok_or_else(|| anyhow::anyhow!("data required"))?;
            let block = state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            if bool_arg(params, "interrupt") == Some(true) {
                let bridge = Arc::new(crate::state::StateBridge(Arc::clone(state)));
                fugue_conversations::interrupt::interrupt(bridge, bid, data.as_bytes())?;
            } else {
                block.write_user_input(state, data.as_bytes())?;
            }
            Ok(json!({ "written": data.len() }))
        }
        // A prompt (or an agent's `/command`) typed into the terminal's agent and submitted:
        // the text, then one Enter once the text shows on this server's screen of the terminal
        // and the screen is still (`fugue_conversations::agent_input::submit_prompt_text`). Blocking, up
        // to the text's deadline (3 to 8 s). `text` goes as given, a trailing space included (it
        // closes Cursor's and Antigravity's `/` list); no Enter of its own. `bracketed`: omitted
        // (default) types it into Claude Code, and for other programs auto-detects the terminal's
        // live DEC mode 2004 state and uses Ghostty's paste encoder; `true` forces bracketed paste
        // framing; `false` writes raw bytes. `left_in_input` in the answer: the text still stood
        // in Claude Code's input box after the Enter, so it was probably not sent. `clear`: the
        // input box is emptied first; refused, with nothing typed, when it cannot be.
        "block.submit_prompt" => {
            use fugue_conversations::agent_input::{submit_prompt, SubmitTiming};
            let bid = str_arg(params, "block_id").ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let text = str_arg(params, "text").unwrap_or("");
            if text.trim().is_empty() {
                anyhow::bail!("text required");
            }
            if text.chars().count() > SUBMIT_PROMPT_MAX {
                anyhow::bail!("text too long (at most {SUBMIT_PROMPT_MAX} characters)");
            }
            let block = state.get_block(bid).ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            if block.snapshot().exited.is_some() {
                anyhow::bail!("the terminal's program has exited");
            }
            let bridge = crate::state::StateBridge(Arc::clone(state));
            let bracketed = params.get("bracketed").and_then(Value::as_bool);
            let clear = bool_arg(params, "clear") == Some(true);
            if let Some(expected) = params.get("expected_thread_id") {
                let connection = state.app_server_if_started().and_then(|h| h.connection(&block.id))
                    .ok_or_else(|| anyhow::anyhow!("the hosted conversation has ended"))?;
                let tracker = connection.tracker.lock();
                crate::app_server::rpc::check_thread(Some(expected), tracker.thread_id())?;
                if tracker.active_turn().is_some() || !tracker.pending_requests().is_empty() {
                    anyhow::bail!("the hosted conversation is not idle");
                }
            }
            let submitted = submit_prompt(&bridge, bid, text, bracketed, clear, &SubmitTiming::for_text(text))?;
            Ok(json!({ "submitted": true, "shown": submitted.shown, "left_in_input": submitted.left_in_input }))
        }
        // The prompts that wait in the queue of the terminal's agent (`fugue_conversations::agent_queue`).
        // `op`: `add`, `sendNow`, `edit`, `clear`; `{refused: code}` when that cannot be done. Blocking.
        "block.agent_queue" => {
            let bid = str_arg(params, "block_id").ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let bridge = crate::state::StateBridge(Arc::clone(state));
            let answer = fugue_conversations::agent_queue::request(&bridge, bid, str_arg(params, "op").unwrap_or(""), str_arg(params, "text").unwrap_or(""));
            Ok(answer.unwrap_or_else(|why| json!({ "refused": why })))
        }
        // The `/btw` side question or side chat of an agent's terminal, for a card beside its
        // conversation (`fugue_conversations::side_question`). `op`: `read`, `close {id?}`, `leave`,
        // `ask {text, id?}`; `refused` says why one was not done. Blocking.
        "block.side_question" => {
            let bid = str_arg(params, "block_id").ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let bridge = crate::state::StateBridge(Arc::clone(state));
            let arg = |name| str_arg(params, name).unwrap_or("");
            fugue_conversations::side_question::request(&bridge, bid, fugue_conversations::side_question::Request { op: arg("op"), id: arg("id"), text: arg("text") })
        }
        "block.resize" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let cols = u16_arg(params, "cols", 80);
            let rows = u16_arg(params, "rows", 24);
            let cw = params
                .get("cell_width")
                .and_then(|v| v.as_u64())
                .unwrap_or(9) as u32;
            let ch = params
                .get("cell_height")
                .and_then(|v| v.as_u64())
                .unwrap_or(20) as u32;
            let block = state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            block.resize(cols, rows, cw, ch)?;
            Ok(json!({ "cols": cols, "rows": rows }))
        }
        "block.reset" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let block = state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            block.reset();
            Ok(json!({ "ok": true }))
        }
        "block.format" | "block.capture" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let trim = bool_arg(params, "trim").unwrap_or(false);
            let unwrap = bool_arg(params, "unwrap").unwrap_or(false);
            let format = str_arg(params, "format").unwrap_or("text");
            let block = state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            match format {
                "vt" => {
                    // `screen`: without the scrollback (the cursor position counts from the screen's top).
                    let screen = bool_arg(params, "screen").unwrap_or(false);
                    let bytes = if screen { block.format_screen_vt()? } else { block.format_vt()? };
                    Ok(json!({ "output": String::from_utf8_lossy(&bytes) }))
                }
                "viewport" => {
                    let text = block.format_viewport(trim)?;
                    Ok(json!({ "output": text }))
                }
                _ => {
                    let text = block.format_plain(trim, unwrap)?;
                    Ok(json!({ "output": text }))
                }
            }
        }
        "block.program_status" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let block = state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            Ok(json!({ "statuses": block.snapshot().statuses }))
        }
        "block.mark_seen" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let block = state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            let changed = block.mark_statuses_seen(state);
            Ok(json!({ "block_id": bid, "changed": changed }))
        }
        // The permanent Web Shell (`web_shell_rpc`).
        m if crate::web_shell_rpc::handles(m) => crate::web_shell_rpc::dispatch(state, m, params),
        // The saved remote hosts (`remote_hosts/`). Without a transport to vouch for the caller
        // (the `control` method, the legacy control socket) answers carry no tokens; the local
        // socket's transport calls `remote_hosts::dispatch` itself.
        m if crate::remote_hosts::handles(m) => crate::remote_hosts::dispatch(state, m, params, false),
        // Each settings area's change count (`settings_events`).
        m if crate::settings_events::handles(m) => crate::settings_events::dispatch(state, m),
        // The system permissions this server's terminals get, and asking for them (`permissions_rpc`).
        m if crate::permissions_rpc::handles(m) => crate::permissions_rpc::dispatch(m, params),
        // A client asking the others' UI to show a terminal (`ui_rpc`, contract C4).
        m if crate::ui_rpc::handles(m) => crate::ui_rpc::dispatch(state, m, params),
        // Relays the Mac app started, kept with the Web Shell's (`relay_rpc`).
        m if crate::relay_rpc::handles(m) => crate::relay_rpc::dispatch(state, m, params),
        // Which terminals would lose work if the server stopped (`busy_rpc`).
        m if crate::busy_rpc::handles(m) => crate::busy_rpc::dispatch(state, m, params),
        // Hints clients send about a block's activity (`activity_rpc`).
        m if crate::activity_rpc::handles(m) => crate::activity_rpc::dispatch(state, m, params),
        // The agent's to-do list (`activity.todos`) and its items' status changes this session:
        // `{block_id, agent?, supported, todos?, history: [{at_ms, id?, text, from?, to?, turn}]}`.
        "block.todos" => {
            let bid =
                str_arg(params, "block_id").ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let block = state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            Ok(serde_json::to_value(block.todos())?)
        }
        // The block's activity as the server resolves it; `debug: true` adds the machine's
        // inputs and the rule that decided (a field diagnosis tool).
        "block.activity" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let block = state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            let (activity, inputs) = block.activity(bool_arg(params, "debug").unwrap_or(false));
            let mut out = json!({ "block_id": block.id, "activity": activity });
            if let Some(inputs) = inputs {
                out["inputs"] = inputs;
            }
            Ok(out)
        }
        // An agent's hook, e.g. Cursor's Stop hook (`{block_id, agent?, event}`; Fugue forwards its
        // `agent_hook` control call): a Cursor turn ends at once instead of after the idle settle.
        "block.agent_hook" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let event =
                str_arg(params, "event").ok_or_else(|| anyhow::anyhow!("event required"))?;
            let block = state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            let agent = str_arg(params, "agent");
            if event.eq_ignore_ascii_case("SessionStart") || event.eq_ignore_ascii_case("session_start") {
                return Ok(block.session_start_hook(state, agent, str_arg(params, "source"),
                    str_arg(params, "session_id"), bool_arg(params, "return_label").unwrap_or(false))
                    .unwrap_or_else(|| json!({"block_id": block.id, "handled": false})));
            }
            let handled = block.agent_hook(state, agent, event);
            // A turn that ended has no question open: its Ask card in Feishu is settled.
            if matches!(event.to_lowercase().as_str(), "stop" | "done") && block.is_hook_of_own_agent(agent) {
                state.feishu().ask_turn_stopped(&block.id);
            }
            Ok(json!({ "block_id": block.id, "handled": handled }))
        }
        "block.agent_session_label" => {
            let block = str_arg(params, "block_id").and_then(|id| state.get_block(id))
                .ok_or_else(|| anyhow::anyhow!("block not found"))?;
            let id = str_arg(params, "reply_id").ok_or_else(|| anyhow::anyhow!("reply_id required"))?;
            let label = str_arg(params, "window_label").unwrap_or("");
            Ok(json!({"handled": block.answer_session_label(id, label)}))
        }
        "block.transcript" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            // Single poll for the native Agents window. Older servers ignore "deck"
            // and return the summary steps with the same composer metadata.
            if bool_arg(params, "deck") == Some(true) {
                return deck_transcript(state, bid, &json!({"composer": bool_arg(params, "composer").unwrap_or(false)}));
            }
            block_transcript_with(state, bid, bool_arg(params, "composer").unwrap_or(false))
        }
        // Fugue Agents' own reading of the conversation (`deck_transcript.v1`,
        // `fugue_conversations::deck_log::deck_view`): tool outputs, diffs, to-dos; `before` for a page
        // of earlier records, `subagent` for a subagent's steps. With `have` (`deck_transcript.v2`,
        // `deck_changes`) the conversation comes as what changed since that reading ("": none);
        // `viewport` adds the end of the screen beside it, which changes far more often.
        "block.deck_transcript" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let read = deck_transcript(state, bid, params)?;
            let Some(have) = str_arg(params, "have") else { return Ok(read) };
            if params.get("before").is_some() || params.get("subagent").is_some() {
                return Ok(read);
            }
            // Whole readings of long conversations take megabytes: the last few only.
            static READINGS: fugue_conversations::deck_changes::Readings = fugue_conversations::deck_changes::Readings::new(6);
            let mut reply = READINGS.answer(read, Some(have));
            if bool_arg(params, "viewport") == Some(true) {
                let screen = state.get_block(bid).and_then(|b| b.format_plain(false, false).ok()).unwrap_or_default();
                reply["viewport_tail"] = json!(fugue_conversations::dual_track::viewport_tail(&screen));
            }
            Ok(reply)
        }
        // What the agent in a terminal runs (`agent_status.v1`): its model, reasoning level and
        // context, and the `service_tier` of a Codex (`fugue_conversations::agent_status`); `{}` for
        // an agent that does not read.
        "agent.status" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            agent_status(state, bid)
        }
        // History search for a Web Shell page's find bar (`history_search.v1`): the query in the
        // scrollback above the page's own `have` lines and, with `transcript`, in the agent's
        // transcript (`fugue_web::web_terminal::more::search_history`).
        "block.search_history" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let block = state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            let query = str_arg(params, "query").unwrap_or("");
            let have = params.get("have").and_then(Value::as_u64).unwrap_or(0) as usize;
            let transcript = params.get("transcript").and_then(Value::as_bool).unwrap_or(false);
            let limit = params
                .get("limit")
                .and_then(Value::as_u64)
                .map(|n| (n as usize).clamp(1, fugue_web::web_terminal::more::HISTORY_LIMIT))
                .unwrap_or(fugue_web::web_terminal::more::HISTORY_LIMIT);
            let plain = block.format_plain(true, false).unwrap_or_default();
            let viewport = block.format_viewport(false).unwrap_or_default();
            Ok(fugue_web::web_terminal::more::search_history(
                &block.snapshot(), &plain, &viewport, query, have, transcript, limit,
            ))
        }
        "block.turn_image" => {
            // One image a transcript of this server reported (by hash), for a client showing it.
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let hash = str_arg(params, "hash")
                .ok_or_else(|| anyhow::anyhow!("hash required"))?;
            state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            let (media_type, data) = fugue_conversations::turn_images::fetch_base64(hash)
                .ok_or_else(|| anyhow::anyhow!("image not found: {hash}"))?;
            Ok(json!({ "hash": hash, "media_type": media_type, "data": data }))
        }
        // A file for an agent of this machine, from a client on another one (`attachments.v1`).
        fugue_conversations::attachments::METHOD => fugue_conversations::attachments::answer(params),
        "block.git_status" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let block = state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            let cwd = resolve_effective_block_cwd(&block.snapshot());
            // Deck compares against HEAD. Preserve the working-tree-only
            // response for callers that do not request staged changes.
            let include_staged = params["include_staged"] == true;
            Ok(within(&place(&cwd), GIT_WAIT, move || collect_git_status(&cwd, include_staged))?)
        }
        "block.list_files" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let rel = str_arg(params, "rel_path").unwrap_or("");
            let block = state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            let cwd = resolve_effective_block_cwd(&block.snapshot());
            let rel = rel.to_string();
            within(&place(&cwd), FOLDER_WAIT, move || list_workspace_files(&cwd, &rel))?
        }
        "block.read_file" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let rel = str_arg(params, "rel_path")
                .ok_or_else(|| anyhow::anyhow!("rel_path required"))?;
            let block = state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            let cwd = resolve_effective_block_cwd(&block.snapshot());
            let rel = rel.to_string();
            within(&place(&cwd), FOLDER_WAIT, move || read_workspace_file(&cwd, &rel))?
        }

        "block.read_bytes" => {
            // Any file this server can read, in pieces, for a client showing or saving it (an
            // image or page a reply links to, a build to download). Not held to the terminal's
            // folder as `block.read_file` is: whoever holds the token can type into the
            // terminal, which reads anything this user can.
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let path = str_arg(params, "path")
                .ok_or_else(|| anyhow::anyhow!("path required"))?;
            let offset = params.get("offset").and_then(Value::as_u64).unwrap_or(0);
            let length = params.get("length").and_then(Value::as_u64);
            let block = state
                .get_block(bid)
                .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
            let cwd = resolve_effective_block_cwd(&block.snapshot());
            let path = path.to_string();
            // The folder of the file: an absolute path may lead anywhere.
            let file = std::path::Path::new(&cwd).join(&path);
            let folder = file.parent().unwrap_or(&file).to_path_buf();
            within(&folder, FOLDER_WAIT, move || read_file_bytes(&cwd, &path, offset, length))?
        }

        // Feishu Integration RPC (Server-owned)
        "feishu.get_config" => {
            // The relay is the server's (`server.get_config`); shown here for older Mac apps.
            let mut cfg = state.feishu().get_config();
            let server = state.server_config();
            if let Ok((host, port)) = fugue_web::relay_client::parse_relay_endpoint(&server.relay_url) {
                cfg.web_terminal_relay_enabled = server.relay_enabled;
                cfg.web_terminal_relay_host = host;
                cfg.web_terminal_relay_port = port;
            }
            let mut out = serde_json::to_value(cfg)?;
            // `saved: false`: these are the defaults of a server never given Feishu settings,
            // and a client may hand over its own (`settings_events.v1`).
            out["saved"] = json!(state.feishu().has_saved_config());
            Ok(out)
        }
        "feishu.set_config" => {
            let mut cfg: FeishuConfigDto = serde_json::from_value(params.clone())?;
            // Older Mac apps send their relay with the Feishu settings: it goes to the server's
            // configuration, and the Feishu settings keep none of their own.
            state.adopt_relay_from_feishu_settings(
                cfg.web_terminal_relay_enabled,
                &cfg.web_terminal_relay_host,
                cfg.web_terminal_relay_port,
            )?;
            let defaults = FeishuConfigDto::default();
            cfg.web_terminal_relay_enabled = defaults.web_terminal_relay_enabled;
            cfg.web_terminal_relay_host = defaults.web_terminal_relay_host;
            cfg.web_terminal_relay_port = defaults.web_terminal_relay_port;
            let status = state.feishu().set_config(cfg)?;
            Ok(serde_json::to_value(status)?)
        }
        // Only the fields named, merged into the settings as they are now
        // (`feishu_config_patch.v1`, `fugue_feishu::bridge::config_patch`).
        "feishu.update_config" => {
            let patch = params.get("patch").ok_or_else(|| anyhow::anyhow!("patch required"))?;
            let status = state.feishu().update_config(patch)?;
            Ok(serde_json::to_value(status)?)
        }
        "feishu.status" => Ok(serde_json::to_value(state.feishu().status())?),
        // The app's user OAuth vault, once (`fugue_feishu::bridge::user_oauth`).
        "feishu.oauth.import" => state.feishu().oauth_import(params),
        // The app's exit cache for the topics it handed over (`fugue_feishu::bridge::exit_cache`).
        "feishu.exit_cache.import" => state.feishu().exit_cache_import(params),
        "feishu.create_web_link" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let writable = bool_arg(params, "writable").unwrap_or(true);
            let base = state
                .http_base_url()
                .unwrap_or_else(|| "http://127.0.0.1:0".to_string());
            // Only for the owner's own use (the Mac app asks for its own links).
            let workspace = bool_arg(params, "workspace").unwrap_or(false);
            let link = state
                .feishu()
                .create_web_link(&normalize_id(bid, "block"), writable, workspace, &base)?;
            Ok(serde_json::to_value(link)?)
        }
        "feishu.bind_block" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            let chat_id = str_arg(params, "chat_id").unwrap_or("").to_string();
            let root_msg = str_arg(params, "root_message_id").unwrap_or("").to_string();
            let card_msg = str_arg(params, "card_message_id").map(String::from);
            let binding = state.feishu().bind_block(
                &normalize_id(bid, "block"),
                chat_id,
                root_msg,
                card_msg,
            )?;
            Ok(serde_json::to_value(binding)?)
        }
        m if fugue_feishu::bridge::topic_inbound::handles(m) => state.feishu().handle_grants_rpc(m, params),
        // Topic routing (`feishu_routes`): here only the methods that do not ask Feishu; the
        // transport answers all of them on its async path.
        m if crate::feishu_routes::handles(m) => crate::feishu_routes::dispatch_now(state, m, params),
        "feishu.set_topic_routes" => {
            // The Mac app's topics: which terminal a reply in each is typed into.
            let routes: Vec<fugue_protocol::FeishuTopicRouteDto> = serde_json::from_value(
                params.get("routes").cloned().unwrap_or_else(|| json!([])),
            )?;
            let routes = routes
                .into_iter()
                .map(|mut r| {
                    r.block_id = normalize_id(&r.block_id, "block");
                    r
                })
                .collect();
            let count = state.feishu().set_topic_routes(routes);
            // The groups the app binds to one tab: their messages stay the app's.
            if let Some(groups) = params.get("flat_groups") {
                let groups: Vec<String> = serde_json::from_value(groups.clone())?;
                state.feishu().set_app_flat_groups(groups);
            }
            Ok(json!({ "ok": true, "topic_route_count": count }))
        }
        "feishu.debug_inbound" if feishu_debug_inbound_enabled() => {
            // Tests only (`FUGUE_FEISHU_DEBUG_INBOUND=1`): a Feishu event as the long connection
            // would deliver it, handled the same way (passed to the app, or handled here).
            let payload = params
                .get("payload")
                .ok_or_else(|| anyhow::anyhow!("payload required"))?;
            let raw = serde_json::to_vec(payload)?;
            let feishu = Arc::clone(state.feishu());
            let handle = tokio::runtime::Handle::try_current()
                .map_err(|_| anyhow::anyhow!("no runtime to handle the event on"))?;
            handle.spawn(async move {
                feishu.handle_inbound_payload(&raw).await;
            });
            Ok(json!({ "queued": true }))
        }
        // Debug builds, tests only (`FUGUE_DEBUG_FAKE_FEISHU=1`): a bot that is configured for flat
        // group chats and posts nowhere (the bridge's recording messenger), in the bot's groups
        // `chats` (`[{chat_id, name, chat_mode?}]`, which topic routing can also check). Kept in
        // memory only; nothing reaches Feishu.
        "feishu.debug_fake" if feishu_debug_fake_enabled() => {
            use fugue_feishu::bridge::messenger::{FeishuMessenger, RecordingMessenger};
            let chats: Vec<fugue_feishu::im::FeishuDiscoveredChat> = params
                .get("chats")
                .and_then(Value::as_array)
                .map(|list| {
                    list.iter()
                        .map(|c| fugue_feishu::im::FeishuDiscoveredChat {
                            chat_id: c.get("chat_id").and_then(Value::as_str).unwrap_or("").to_string(),
                            name: c.get("name").and_then(Value::as_str).unwrap_or("").to_string(),
                            chat_mode: c.get("chat_mode").and_then(Value::as_str).unwrap_or("group").to_string(),
                        })
                        .collect()
                })
                .unwrap_or_default();
            let feishu = state.feishu();
            feishu.replace_config_quietly(FeishuConfigDto {
                enabled: true,
                app_id: "cli_debug_fake".into(),
                app_secret: "debug-fake".into(),
                receive_id: "ou_debug_fake_owner".into(),
                receive_id_type: "open_id".into(),
                owner_open_id: "ou_debug_fake_owner".into(),
                language: Some("en".into()),
                bridge: Some(json!({
                    "group_session_layout": "flat", "allow_inbound_control": true,
                    "auto_bind_agent_panes": bool_arg(params, "auto_bind_agent_panes").unwrap_or(true)
                })),
                ..FeishuConfigDto::default()
            });
            let recorder = RecordingMessenger::new();
            recorder.set_chats(Some(chats.clone()));
            {
                let mut recorded = recorder.chats.lock();
                for chat in &chats {
                    recorded.names.insert(chat.chat_id.clone(), chat.name.clone());
                    recorded.modes.insert(chat.chat_id.clone(), chat.chat_mode.clone());
                }
            }
            feishu.set_messenger(recorder as std::sync::Arc<dyn FeishuMessenger>);
            feishu.set_discovered_chats(chats);
            Ok(json!({ "ok": true }))
        }
        "feishu.topics.import" => state.feishu().import_app_topics(params),
        "feishu.unbind_block" => {
            let bid = str_arg(params, "block_id")
                .ok_or_else(|| anyhow::anyhow!("block_id required"))?;
            state.feishu().unbind_block(&normalize_id(bid, "block"));
            Ok(json!({ "ok": true }))
        }

        other => Err(anyhow::anyhow!("method_not_found: {other}")),
    }
}

/// `block.transcript`: the coding agent's conversation in a terminal, as Fugue Agents shows it (the
/// Web Shell page's Deck mode reads it too, through the bridge). Read-only; blocking (it reads the
/// agent's log).
pub(crate) fn block_transcript(state: &Arc<ServerState>, bid: &str) -> anyhow::Result<Value> {
    block_transcript_with(state, bid, false)
}

fn block_transcript_with(state: &Arc<ServerState>, bid: &str, composer: bool) -> anyhow::Result<Value> {
    let block = state
        .get_block(bid)
        .ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
    // A CLI on the hosted app-server: its thread as the app-server's events tell it.
    if let Some(tracker) = state.app_server_if_started().and_then(|h| h.tracker(&block.id)).filter(|t| t.thread_id().is_some()) {
        let mut result = serde_json::to_value(crate::app_server::transcript::structured_snapshot(&tracker))?;
        if composer {
            result["composer"] = crate::app_server::transcript::composer_snapshot(&tracker);
        }
        return Ok(result);
    }
    let snap = block.snapshot();
    let plain = block.format_plain(false, false).unwrap_or_default();
    let transcript = fugue_conversations::dual_track::extract_structured_transcript(&snap, &plain);
    let mut result = serde_json::to_value(&transcript)?;
    if composer {
        // The log and its source are selected by the server, never a client path.
        if let Some(path) = transcript.source_path.as_deref() {
            use fugue_conversations::dual_track::{logged_goal, merged_goal_state};
            if let Some(goal) = logged_goal(&transcript.source, std::path::Path::new(path)) {
                result["goal_state"] = json!(merged_goal_state(Some(goal), &plain));
            }
        }
        let log = transcript.source_path.as_deref().map(std::path::Path::new);
        let usage = log.and_then(|log| fugue_conversations::usage::read_usage(&transcript.source, log));
        let status = running(state, &snap, &plain, log);
        if usage.is_some() || status.is_some() {
            let (usage, status) = (usage.unwrap_or_default(), status.unwrap_or_default());
            result["composer"] = json!({
                "model": status.model.or(usage.model),
                "model_label": status.label,
                "reasoning_effort": status.effort,
                "used": usage.context_used_tokens,
                "window": usage.context_window_tokens,
            });
        }
    }
    if result["source"] == "track_a_claude" {
        let log = result["source_path"].as_str().map(std::path::PathBuf::from);
        if let Some(chat) = log.and_then(|log| fugue_conversations::deck_log::side_chat_of(&log)) {
            result["side_chat"] = json!(chat);
        }
    }
    Ok(result)
}

/// `agent.status`: what the agent in a terminal runs (`fugue_conversations::agent_status`).
/// Read-only; blocking (it reads the agent's log).
pub(crate) fn agent_status(state: &Arc<ServerState>, bid: &str) -> anyhow::Result<Value> {
    let block = state.get_block(bid).ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
    let snap = block.snapshot();
    let screen = block.format_viewport(false).unwrap_or_default();
    let log = fugue_conversations::agent_status::agent_log(&snap).or_else(|| {
        let claude = fugue_conversations::agent_status::agent_of(&snap) == Some("claude");
        let read = claude.then(|| fugue_conversations::dual_track::extract_structured_transcript(&snap, &screen))?;
        read.source_path.map(std::path::PathBuf::from)
    });
    Ok(running(state, &snap, &screen, log.as_deref()).map_or_else(|| json!({}), |status| status.to_json()))
}

fn running(
    state: &Arc<ServerState>,
    snap: &fugue_protocol::BlockSnapshot,
    screen: &str,
    log: Option<&std::path::Path>,
) -> Option<fugue_conversations::agent_status::AgentStatus> {
    let now_ms = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0);
    fugue_conversations::agent_status::status(Some(&state.statusline_dir), snap, screen, log, now_ms)
}

/// `block.deck_transcript`: Fugue Agents' own reading of a tab's conversation (the Web Shell's Deck
/// mode reads it through the bridge). A CLI on the hosted app-server: its thread from the
/// app-server's events. Otherwise the agent's log (`deck_log::deck_view`), with what the agent
/// runs apart from its turn (`activity.background`) for Deck's background strip.
pub(crate) fn deck_transcript(state: &Arc<ServerState>, bid: &str, params: &Value) -> anyhow::Result<Value> {
    let block = state.get_block(bid).ok_or_else(|| anyhow::anyhow!("block not found: {bid}"))?;
    if let Some(tracker) = state.app_server_if_started().and_then(|h| h.tracker(&block.id)).filter(|t| t.thread_id().is_some()) {
        // The app-server holds the whole thread: nothing earlier, no subagent logs.
        if params.get("subagent").is_some() {
            return Ok(json!({ "steps": [], "found": false }));
        }
        if params.get("before").is_some() {
            return Ok(json!({ "turns": [], "earlier_offset": null }));
        }
        let mut result = crate::app_server::transcript::deck_snapshot(&tracker);
        if bool_arg(params, "composer") == Some(true) {
            result["composer"] = crate::app_server::transcript::composer_snapshot(&tracker);
        }
        return Ok(result);
    }
    let background = block.snapshot().activity.and_then(|a| a.background);
    let mut summary = block_transcript_with(state, bid, bool_arg(params, "composer").unwrap_or(false))?;
    if let (Some(bg), Some(o)) = (background, summary.as_object_mut()) {
        o.insert("background".into(), serde_json::to_value(bg)?);
    }
    fugue_conversations::deck_log::deck_view(summary, params)
}

/// Where reading in `cwd` waits (`folder_wait`).
fn place(cwd: &str) -> std::path::PathBuf {
    std::path::PathBuf::from(cwd)
}

fn resolve_effective_block_cwd(snap: &fugue_protocol::BlockSnapshot) -> String {
    if let Some(codex_cwd) = fugue_conversations::codex_lookup::effective_codex_cwd(snap) {
        return codex_cwd;
    }
    snap.cwd.clone()
}

fn workspace_git(cwd: &str) -> std::process::Command {
    let mut cmd = std::process::Command::new("git");
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(windows_sys::Win32::System::Threading::CREATE_NO_WINDOW);
    }
    cmd.args(["--no-optional-locks", "-C", cwd]);
    cmd
}

fn collect_git_status(cwd: &str, include_staged: bool) -> Value {
    use parking_lot::Mutex;
    use std::collections::HashMap;
    use std::sync::OnceLock;
    use std::time::{Duration, Instant};

    if cwd.trim().is_empty() {
        return json!({ "is_repo": false, "branch": "", "files": [], "diff": "" });
    }

    type GitCache = HashMap<(String, bool), (Instant, Value)>;
    static GIT_CACHE: OnceLock<Mutex<GitCache>> = OnceLock::new();
    let cache = GIT_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    let key = (cwd.to_owned(), include_staged);
    if let Some((ts, cached)) = cache.lock().get(&key) {
        if ts.elapsed() < Duration::from_millis(1500) {
            return cached.clone();
        }
    }

    // One single `git status --porcelain=v1 -b` replaces separate `rev-parse` + `status` forks.
    let status_out = workspace_git(cwd)
        .args(["status", "--porcelain=v1", "-b"])
        .output();
    let Ok(status_out) = status_out else {
        return json!({ "is_repo": false, "branch": "", "files": [], "diff": "" });
    };
    if !status_out.status.success() {
        return json!({ "is_repo": false, "branch": "", "files": [], "diff": "" });
    }
    let text = String::from_utf8_lossy(&status_out.stdout);
    let mut branch = String::new();
    let mut files = Vec::new();
    let mut has_tracked_changes = false;

    for (idx, line) in text.lines().enumerate() {
        if idx == 0 && line.starts_with("## ") {
            let header = &line[3..];
            if let Some(rest) = header.strip_prefix("No commits yet on ") {
                branch = rest.trim().to_string();
            } else if header.starts_with("HEAD (no branch)") {
                branch = "HEAD".to_string();
            } else {
                branch = header.split("...").next().unwrap_or(header).trim().to_string();
            }
            continue;
        }
        if files.len() >= 80 || line.len() < 4 {
            continue;
        }
        let code = line[..2].trim().to_string();
        if code != "??" && !code.is_empty() {
            has_tracked_changes = true;
        }
        let path = line[3..].trim().to_string();
        files.push(json!({ "status": code, "path": path }));
    }

    // Only spawn `git diff` when there are tracked modifications to diff.
    let diff = if has_tracked_changes {
        let read = |head: bool| {
            let mut git = workspace_git(cwd);
            git.args(["diff", "--no-color", "--no-ext-diff", "--no-textconv"]);
            if head {
                git.arg("HEAD");
            }
            git.arg("--").output().ok()
                .filter(|o| o.status.success() && !o.stdout.is_empty())
                .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
        };
        // Unborn branches have no HEAD. Deck also falls back to the index
        // when staged and unstaged edits cancel one another.
        let diff_raw = if include_staged { read(true) } else { None }
            .or_else(|| read(false)).unwrap_or_default();

        const MAX_DIFF_BYTES: usize = 48 * 1024;
        if diff_raw.len() > MAX_DIFF_BYTES {
            let mut end = MAX_DIFF_BYTES;
            while !diff_raw.is_char_boundary(end) && end > 0 {
                end -= 1;
            }
            format!("{}\n… (diff truncated)", &diff_raw[..end])
        } else {
            diff_raw
        }
    } else {
        String::new()
    };

    let result = json!({
        "is_repo": true,
        "branch": branch,
        "files": files,
        "diff": diff,
    });
    let mut guard = cache.lock();
    if guard.len() >= 32 {
        guard.clear();
    }
    guard.insert(key, (Instant::now(), result.clone()));
    result
}

fn resolve_workspace_path(cwd: &str, rel: &str) -> anyhow::Result<(std::path::PathBuf, std::path::PathBuf)> {
    use std::path::PathBuf;

    if cwd.trim().is_empty() {
        anyhow::bail!("block cwd is empty");
    }
    let root = std::fs::canonicalize(PathBuf::from(cwd))?;
    let trimmed = rel.trim().trim_start_matches('/');
    let target = if trimmed.is_empty() {
        root.clone()
    } else {
        std::fs::canonicalize(root.join(trimmed))?
    };
    if !target.starts_with(&root) {
        anyhow::bail!("path escapes workspace root");
    }
    Ok((root, target))
}

fn list_workspace_files(cwd: &str, rel: &str) -> anyhow::Result<Value> {
    let (root, dir) = resolve_workspace_path(cwd, rel)?;
    if !dir.is_dir() {
        anyhow::bail!("not a directory");
    }
    let mut entries = Vec::new();
    for entry in std::fs::read_dir(&dir)?.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if matches!(name.as_str(), ".git" | "node_modules" | "target" | ".build" | ".DS_Store") {
            continue;
        }
        let path = entry.path();
        let meta = entry.metadata().ok();
        let is_dir = meta.as_ref().map(|m| m.is_dir()).unwrap_or(false);
        let size = meta.as_ref().map(|m| m.len()).unwrap_or(0);
        let rel_path = path
            .strip_prefix(&root)
            .unwrap_or(&path)
            .to_string_lossy()
            .into_owned();
        entries.push((is_dir, name.to_lowercase(), json!({
            "name": name,
            "rel_path": rel_path,
            "is_dir": is_dir,
            "size": size,
        })));
    }
    entries.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
    let items: Vec<Value> = entries.into_iter().take(200).map(|(_, _, v)| v).collect();
    let current_rel = dir
        .strip_prefix(&root)
        .unwrap_or(&dir)
        .to_string_lossy()
        .into_owned();
    Ok(json!({
        "root": root.display().to_string(),
        "rel_path": current_rel,
        "entries": items,
    }))
}

fn read_workspace_file(cwd: &str, rel: &str) -> anyhow::Result<Value> {
    use std::io::Read;

    let (_root, path) = resolve_workspace_path(cwd, rel)?;
    let meta = std::fs::metadata(&path)?;
    if !meta.is_file() {
        anyhow::bail!("not a file");
    }
    const MAX_PREVIEW_BYTES: usize = 64 * 1024;
    let total_size = meta.len() as usize;
    let file = std::fs::File::open(&path)?;
    let mut buf = Vec::with_capacity(total_size.min(MAX_PREVIEW_BYTES + 1));
    file.take((MAX_PREVIEW_BYTES + 1) as u64)
        .read_to_end(&mut buf)?;
    let truncated = buf.len() > MAX_PREVIEW_BYTES || total_size > MAX_PREVIEW_BYTES;
    let slice = if buf.len() > MAX_PREVIEW_BYTES {
        &buf[..MAX_PREVIEW_BYTES]
    } else {
        &buf
    };
    let content = String::from_utf8_lossy(slice).into_owned();
    Ok(json!({
        "rel_path": rel,
        "content": content,
        "truncated": truncated,
        "size": total_size,
    }))
}

/// The most `block.read_bytes` sends at once: with base64 and JSON around it the reply stays under
/// the relay's 1 MiB WebSocket message limit.
pub(crate) const READ_BYTES_MAX_CHUNK: u64 = 512 * 1024;

/// `path` absolute, or relative to the terminal's folder `cwd`.
fn resolve_any_path(cwd: &str, path: &str) -> anyhow::Result<std::path::PathBuf> {
    use std::path::PathBuf;

    let raw = path.trim();
    if raw.is_empty() {
        anyhow::bail!("path is empty");
    }
    let given = PathBuf::from(raw);
    let joined = if given.is_absolute() {
        given
    } else {
        if cwd.trim().is_empty() {
            anyhow::bail!("block cwd is empty");
        }
        PathBuf::from(cwd).join(given)
    };
    Ok(std::fs::canonicalize(&joined).map_err(|e| anyhow::anyhow!("{}: {e}", joined.display()))?)
}

/// A piece of a file: `length` bytes (at most `READ_BYTES_MAX_CHUNK`) from `offset`, base64.
fn read_file_bytes(cwd: &str, path: &str, offset: u64, length: Option<u64>) -> anyhow::Result<Value> {
    use base64::Engine as _;
    use std::io::{Read, Seek, SeekFrom};

    let resolved = resolve_any_path(cwd, path)?;
    let meta = std::fs::metadata(&resolved)?;
    if meta.is_dir() {
        anyhow::bail!("is a directory: {}", resolved.display());
    }
    let size = meta.len();
    let want = length.unwrap_or(READ_BYTES_MAX_CHUNK).min(READ_BYTES_MAX_CHUNK);
    let mut file = std::fs::File::open(&resolved)?;
    let start = offset.min(size);
    file.seek(SeekFrom::Start(start))?;
    let mut buf = Vec::with_capacity(want.min(size - start) as usize);
    file.take(want).read_to_end(&mut buf)?;
    let end = start + buf.len() as u64;
    let shown = resolved.to_string_lossy();
    // Windows' canonical form is the verbatim `\\?\D:\…`; clients want the path as typed.
    let shown = shown.strip_prefix(r"\\?\").unwrap_or(&shown).to_string();
    Ok(json!({
        "path": shown,
        "size": size,
        "offset": start,
        "data": base64::engine::general_purpose::STANDARD.encode(&buf),
        "eof": end >= size,
    }))
}

#[cfg(test)]
mod workspace_rpc_tests {
    use super::*;

    #[test]
    fn deck_diff_includes_staged_edits_without_changing_legacy_cache() {
        let dir = std::env::temp_dir().join(format!("fugue-diff-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&dir).unwrap();
        let cwd = dir.to_str().unwrap();
        let git = |args: &[&str]| {
            let output = workspace_git(cwd).args(args).output().unwrap();
            assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
        };
        git(&["init", "-q", "-b", "topic/agent"]);
        git(&["-c", "user.name=Fugue", "-c", "user.email=test@example.invalid",
              "-c", "core.hooksPath=disabled", "commit", "--no-gpg-sign", "--allow-empty", "-qm", "base"]);
        std::fs::write(dir.join("note.txt"), "staged\n").unwrap();
        git(&["add", "--", "note.txt"]);
        assert_eq!(collect_git_status(cwd, false)["diff"], "");
        let status = collect_git_status(cwd, true);
        assert_eq!(status["branch"], "topic/agent");
        assert!(status["diff"].as_str().unwrap().contains("+staged"));
        assert_eq!(collect_git_status(cwd, false)["diff"], "");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn workspace_file_listing_and_escape_guard() {
        let dir = std::env::temp_dir().join(format!("fugue-ws-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("src")).unwrap();
        std::fs::write(dir.join("src/main.rs"), "fn main() {}\n").unwrap();
        let cwd = dir.to_string_lossy().into_owned();

        let listed = list_workspace_files(&cwd, "").unwrap();
        assert_eq!(listed["entries"].as_array().unwrap().len(), 1);
        assert_eq!(listed["entries"][0]["name"], "src");
        assert_eq!(listed["entries"][0]["is_dir"], true);

        let read = read_workspace_file(&cwd, "src/main.rs").unwrap();
        assert_eq!(read["content"], "fn main() {}\n");

        assert!(read_workspace_file(&cwd, "../etc/passwd").is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn read_bytes_reads_any_path_in_pieces() {
        use base64::Engine as _;
        let dir = std::env::temp_dir().join(format!("fugue-bytes-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("ws/docs")).unwrap();
        std::fs::create_dir_all(dir.join("outside")).unwrap();
        let bytes: Vec<u8> = (0..=255u8).cycle().take(1000).collect();
        std::fs::write(dir.join("ws/docs/shot.png"), &bytes).unwrap();
        std::fs::write(dir.join("outside/build.zip"), b"PK\x03\x04zip").unwrap();
        let cwd = dir.join("ws").to_string_lossy().into_owned();
        let decode = |v: &Value| base64::engine::general_purpose::STANDARD.decode(v["data"].as_str().unwrap()).unwrap();

        // Relative to the terminal's folder, whole.
        let whole = read_file_bytes(&cwd, "docs/shot.png", 0, None).unwrap();
        assert_eq!(decode(&whole), bytes);
        assert_eq!(whole["size"], 1000);
        assert_eq!(whole["eof"], true);

        // In pieces: offset and length, and the end.
        let piece = read_file_bytes(&cwd, "docs/shot.png", 990, Some(64)).unwrap();
        assert_eq!(decode(&piece), bytes[990..].to_vec());
        assert_eq!(piece["offset"], 990);
        assert_eq!(piece["eof"], true);
        let first = read_file_bytes(&cwd, "docs/shot.png", 0, Some(10)).unwrap();
        assert_eq!(decode(&first), bytes[..10].to_vec());
        assert_eq!(first["eof"], false);

        // Outside the folder, by absolute path and by `..`.
        let abs = dir.join("outside/build.zip").to_string_lossy().into_owned();
        assert_eq!(decode(&read_file_bytes(&cwd, &abs, 0, None).unwrap()), b"PK\x03\x04zip");
        assert_eq!(decode(&read_file_bytes(&cwd, "../outside/build.zip", 0, None).unwrap()), b"PK\x03\x04zip");

        // Never more than one piece's worth.
        assert!(read_file_bytes(&cwd, "docs/shot.png", 0, Some(u64::MAX)).is_ok());
        assert!(read_file_bytes(&cwd, "docs", 0, None).is_err());
        assert!(read_file_bytes(&cwd, "docs/missing.png", 0, None).is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }
}

/// A floating frame, `{x, y, width, height}` in fractions of the canvas.
fn frame_arg(v: Option<&Value>) -> Option<(f64, f64, f64, f64)> {
    let v = v?;
    let f = |k: &str| v.get(k).and_then(Value::as_f64);
    Some((f("x")?, f("y")?, f("width").or_else(|| f("w"))?, f("height").or_else(|| f("h"))?))
}
