//! Remote hosts in the Web Shell: an owner page lists, opens and works in the saved remote
//! hosts' terminals as the Mac app's sidebar does, through this server (the browser never talks
//! to a host).
//!
//! The web terminal reaches terminals only through its `ServerBridge`; fugue-server gives it one
//! that also reaches the remote hosts (`remote_web.rs` there). A remote terminal's ids carry its
//! host: `block:<UUID>@<HOSTID>` (`<uuid>@<hostid>` in a page), and so do its session, tab and
//! split ids, so the tree, the terminal socket and the nav actions work on them unchanged.
//!
//! That bridge lists and resolves remote terminals only inside `scope(true, …)`, which the web
//! terminal enters for owner sessions of the permanent Web Shell alone (the tree, nav actions, the
//! page, its terminal socket and `/w?pane=`). Feishu links, single-pane or workspace, never enter
//! it: they cannot list, open or act on a remote terminal, and `validate_session` /
//! `redeem_ticket` refuse remote ids to any session that is not permanent.
//!
//! Nav actions (owner pages only; answers never carry a token):
//! - `remoteHosts` → `{hosts: [{id, name, address, kind, has_token, state, reason?, attempt?}]}`
//! - `addRemoteHost {address, name?, token?}`: connects first, saves the host once it answers
//!   (as the app's Add Remote Host), and opens its first session (one is made when it has none)
//! - `updateRemoteHost {id, name?, address?, token?}` (a new address without a token drops the
//!   old token), `removeRemoteHost {id}`
//! - `reconnectHost {id}`, `disconnectHost {id}`
//! - `newSession {host}`: a session on that host (`local` or absent: this Mac)
//!
//! A failure answers `{ok: false, error: <code>, key: <English text>}`; codes: `address`
//! (the registry's parse error), `duplicate`, `gone`, `unreachable`, `timeout`, `auth`, `ssh`
//! (an SSH host whose fugue-server is missing or whose ssh failed otherwise), `offline`,
//! `request`, `forbidden`. SSH hosts are dialled by fugue-server with the user's ssh, as the app
//! dials them.

use super::{Grant, NavOutcome, WebTerminalState};
use axum::http::StatusCode;
use serde_json::{json, Value};
use std::future::Future;

tokio::task_local! {
    static ALLOWED: bool;
}

/// Whether the code running now serves an owner Web Shell page (remote hosts reachable).
pub fn allowed() -> bool {
    ALLOWED.try_with(|a| *a).unwrap_or(false)
}

/// Runs `f` with remote hosts reachable (or not).
pub fn sync_scope<R>(allowed: bool, f: impl FnOnce() -> R) -> R {
    ALLOWED.sync_scope(allowed, f)
}

/// Runs the future with remote hosts reachable (or not).
pub async fn scope<F: Future>(allowed: bool, f: F) -> F::Output {
    ALLOWED.scope(allowed, f).await
}

/// A remote terminal's (or session's, tab's, split's) id: this server's never hold `@`.
pub fn is_remote_id(id: &str) -> bool {
    id.contains('@')
}

/// The host part of a remote id.
pub fn host_of(id: &str) -> Option<&str> {
    id.rsplit_once('@').map(|(_, host)| host).filter(|h| !h.is_empty())
}

/// Who reaches remote hosts: a writable owner session of the permanent Web Shell.
pub(super) fn owner(grant: &Grant) -> bool {
    grant.permanent && grant.workspace && grant.writable
}

/// Marks each remote session of a tree with its host (`host`, the page's form of its id).
/// Marks each remote session of a tree with its host, as `hosts[].id` names it.
pub(super) fn tag_tree(tree: &mut Value) {
    let ids: Vec<String> = tree
        .get("hosts")
        .and_then(Value::as_array)
        .map(|hosts| hosts.iter().filter_map(|h| h.get("id").and_then(Value::as_str).map(String::from)).collect())
        .unwrap_or_default();
    let Some(sessions) = tree.get_mut("sessions").and_then(Value::as_array_mut) else { return };
    for session in sessions {
        let host = session.get("id").and_then(Value::as_str).and_then(host_of).map(str::to_string);
        if let Some(host) = host {
            let named = ids.iter().find(|id| id.eq_ignore_ascii_case(&host)).cloned().unwrap_or(host);
            session["host"] = json!(named);
        }
    }
}

/// The remote host actions; `None` for any other request (`nav_perform` takes it).
pub(super) fn perform(state: &WebTerminalState, session: &Grant, request: &Value) -> Option<NavOutcome> {
    let action = request.get("action").and_then(Value::as_str)?;
    let host = request.get("host").and_then(Value::as_str).map(str::trim).unwrap_or("");
    let mapped = match action {
        "remoteHosts" => "list",
        "addRemoteHost" => "add",
        "updateRemoteHost" => "update",
        "removeRemoteHost" => "remove",
        "reconnectHost" => "reconnect",
        "disconnectHost" => "disconnect",
        "newSession" if !host.is_empty() && host != "local" => "new_session",
        _ => return None,
    };
    if !owner(session) {
        return Some(NavOutcome::failure("forbidden", StatusCode::FORBIDDEN));
    }
    Some(match state.bridge.remote_host_action(mapped, request) {
        Ok(answer) => match answer.get("open").and_then(Value::as_str) {
            Some(block) => NavOutcome::open(block.to_string()),
            None => NavOutcome::with(answer),
        },
        Err(err) => failure(&err.to_string()),
    })
}

/// `<code>: <text>` from the bridge as the page's answer.
fn failure(message: &str) -> NavOutcome {
    let (code, text) = message.split_once(':').map(|(c, t)| (c.trim(), t.trim())).unwrap_or(("", message));
    let (error, status) = match code {
        "invalid_address" => ("address", StatusCode::BAD_REQUEST),
        "bad_request" => ("request", StatusCode::BAD_REQUEST),
        "duplicate_host" => ("duplicate", StatusCode::CONFLICT),
        "not_found" => ("gone", StatusCode::CONFLICT),
        "unreachable" => ("unreachable", StatusCode::BAD_GATEWAY),
        "timeout" => ("timeout", StatusCode::GATEWAY_TIMEOUT),
        "auth" => ("auth", StatusCode::BAD_GATEWAY),
        "ssh" => ("ssh", StatusCode::CONFLICT),
        "offline" => ("offline", StatusCode::CONFLICT),
        _ => ("create", StatusCode::CONFLICT),
    };
    NavOutcome { key: Some(text.to_string()), ..NavOutcome::failure(error, status) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_scope_is_off_unless_entered() {
        assert!(!allowed());
        assert!(sync_scope(true, allowed));
        assert!(!sync_scope(false, allowed));
        assert!(!allowed());
    }

    #[test]
    fn remote_ids_carry_their_host() {
        assert!(is_remote_id("block:AB-CD@1234"));
        assert!(!is_remote_id("block:AB-CD"));
        assert_eq!(host_of("ab-cd@12-34"), Some("12-34"));
        assert_eq!(host_of("ab-cd"), None);
        let mut tree = json!({ "hosts": [{ "id": "H-1" }], "sessions": [{ "id": "a" }, { "id": "b@h-1" }] });
        tag_tree(&mut tree);
        assert!(tree["sessions"][0].get("host").is_none());
        assert_eq!(tree["sessions"][1]["host"], "H-1");
    }

    #[test]
    fn bridge_errors_become_page_codes_with_their_text() {
        let out = failure("invalid_address: enter a valid SSH address, such as ssh://user@host");
        assert_eq!(out.error, Some("address"));
        assert_eq!(out.key.as_deref(), Some("enter a valid SSH address, such as ssh://user@host"));
        assert_eq!(failure("timeout: The request timed out.").status, StatusCode::GATEWAY_TIMEOUT);
    }
}
