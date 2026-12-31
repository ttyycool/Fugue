//! The permanent Web Shell's RPCs (`webshell.*`) and the `fugue web` CLI op. The link and its
//! sessions are served by the web terminal (`fugue_web::web_terminal`); its settings live in
//! `web-shell.json` in the persistent directory.
//!
//! - `webshell.status {block_id?}`: on/off, the permanent URL (through the relay when it is
//!   connected, else the LAN address when the HTTP listener takes LAN connections, else
//!   loopback), the relay's state and how many browsers have a terminal open.
//! - `webshell.set_enabled {enabled}`: on (with a new token if there is none) or off (open
//!   sessions are closed; the token is kept, so the same link works again when turned on).
//! - `webshell.rotate`: a new token; the old link and its sessions stop working.
//! - `webshell.adopt_token {token, enabled}`: the Mac app hands over the token it used before the
//!   server served Web Shell, once: only while the server has none.
//! - `webshell.set_appearance {themes, desktop_theme_id, defaults?}`: the Mac app's theme catalog
//!   for the page. Open pages hear a new desktop theme at once (a `theme` control message).
//!   `defaults` (dotted key -> value) are the Mac app's own settings as the page's `desktop`
//!   preferences; invalid or unknown keys are left out. Without it the desktop layer is kept.
//! - `webshell.get_prefs` -> `{rev, desktop, web}`: the page's preferences, the browser's values
//!   (`web`) over the Mac app's (`desktop`).
//! - `webshell.set_prefs {changes}` -> the same state: `changes` maps keys to a value or `null`
//!   (back to the desktop's). All or nothing: an invalid key or value fails the call. Every open
//!   page hears the new state (a `prefs` control message).
//!
//! Open owner pages also hear when the workspace changes (`nav`, see `spawn_nav_push`), so a
//! tab, a split or a zoom made in the app or another page shows without waiting for a poll.

use crate::state::{normalize_id, ServerState};
use fugue_web::web_terminal::page_id;
use serde_json::{json, Value};
use std::net::SocketAddr;
use std::sync::Arc;

pub fn handles(method: &str) -> bool {
    method.starts_with("webshell.")
}

pub fn dispatch(state: &Arc<ServerState>, method: &str, params: &Value) -> anyhow::Result<Value> {
    let web = state.feishu().web_terminal();
    let block = params.get("block_id").and_then(Value::as_str);
    match method {
        "webshell.status" => status_json(state, block),
        "webshell.set_enabled" => {
            let enabled = params
                .get("enabled")
                .and_then(Value::as_bool)
                .ok_or_else(|| anyhow::anyhow!("enabled required"))?;
            web.set_web_shell_enabled(enabled)?;
            status_json(state, block)
        }
        "webshell.rotate" => {
            web.rotate_web_shell()?;
            status_json(state, block)
        }
        "webshell.adopt_token" => {
            let token = params
                .get("token")
                .and_then(Value::as_str)
                .ok_or_else(|| anyhow::anyhow!("token required"))?;
            let enabled = params.get("enabled").and_then(Value::as_bool).unwrap_or(false);
            let adopted = web.adopt_web_shell_token(token, enabled)?;
            let mut status = status_json(state, block)?;
            status["adopted"] = json!(adopted);
            Ok(status)
        }
        "webshell.set_appearance" => {
            let themes = params.get("themes").cloned().unwrap_or_else(|| json!([]));
            let theme_id = params.get("desktop_theme_id").and_then(Value::as_str).unwrap_or("");
            let defaults = params.get("defaults").filter(|d| !d.is_null());
            web.set_web_shell_appearance(themes, theme_id, defaults)?;
            Ok(json!({ "ok": true }))
        }
        "webshell.get_prefs" => Ok(web.web_prefs()),
        "webshell.set_prefs" => {
            let changes = params.get("changes").ok_or_else(|| anyhow::anyhow!("changes required"))?;
            Ok(web.set_web_prefs(changes)?)
        }
        other => Err(anyhow::anyhow!("method_not_found: {other}")),
    }
}

/// `webshell.status`. `block` names a terminal the URL opens (`pane=`).
pub fn status_json(state: &Arc<ServerState>, block: Option<&str>) -> anyhow::Result<Value> {
    let pane = match block.map(str::trim).filter(|b| !b.is_empty()) {
        Some(raw) => {
            let id = normalize_id(raw, "block");
            let found = state
                .get_block(&id)
                .or_else(|| state.get_block(&normalize_id(&raw.to_uppercase(), "block")))
                .ok_or_else(|| anyhow::anyhow!("block not found: {raw}"))?;
            Some(page_id(&found.id))
        }
        None => None,
    };
    let web = state.feishu().web_terminal().web_shell_state();
    let feishu = state.feishu();
    let relay_configured = feishu.relay_target().is_some();
    let relay_state = if relay_configured { feishu.relay_state() } else { "off".to_string() };
    let relay_url = feishu.relay_public_url().filter(|_| relay_configured);
    let (base, via) = shell_base(
        &relay_state,
        relay_url.as_deref(),
        state.http_base_url().as_deref(),
        fugue_web::relay_client::detect_primary_lan_ip,
    );
    let (url, display_url) = match (&base, &web.active_token) {
        (Some(base), Some(token)) => (Some(shell_url(base, Some(token), pane.as_deref())), Some(shell_url(base, None, pane.as_deref()))),
        _ => (None, None),
    };
    Ok(json!({
        "enabled": web.enabled,
        "has_token": web.has_token,
        "url": url,
        "display_url": display_url,
        "via": via,
        "relay_state": relay_state,
        "relay_public_url": relay_url,
        "active_sessions": web.active_sessions,
    }))
}

/// Where the link points: the relay when it is connected, else this Mac's LAN address when the
/// HTTP listener takes LAN connections, else loopback (a browser on this Mac only).
fn shell_base(
    relay_state: &str,
    relay_public_url: Option<&str>,
    http_base_url: Option<&str>,
    lan_ip: impl FnOnce() -> Option<String>,
) -> (Option<String>, &'static str) {
    if let (Some(relay), "connected") = (relay_public_url.map(str::trim).filter(|u| !u.is_empty()), relay_state) {
        return (Some(relay.trim_end_matches('/').to_string()), "relay");
    }
    let Some(addr) = http_base_url
        .and_then(|u| u.trim().strip_prefix("http://"))
        .and_then(|hostport| hostport.trim_end_matches('/').parse::<SocketAddr>().ok())
    else {
        return (None, "none");
    };
    if addr.ip().is_loopback() {
        return (Some(format!("http://{addr}")), "loopback");
    }
    if addr.ip().is_unspecified() {
        return match lan_ip() {
            Some(ip) if ip.contains(':') => (Some(format!("http://[{ip}]:{}", addr.port())), "lan"),
            Some(ip) => (Some(format!("http://{ip}:{}", addr.port())), "lan"),
            None => (Some(format!("http://127.0.0.1:{}", addr.port())), "loopback"),
        };
    }
    (Some(format!("http://{addr}")), "lan")
}

fn shell_url(base: &str, token: Option<&str>, pane: Option<&str>) -> String {
    let mut query = Vec::new();
    if let Some(token) = token {
        query.push(format!("token={token}"));
    }
    if let Some(pane) = pane {
        query.push(format!("pane={pane}"));
    }
    if query.is_empty() {
        format!("{base}/w")
    } else {
        format!("{base}/w?{}", query.join("&"))
    }
}

/// The `fugue web [url|status|rotate|on|off] [-b BLOCK]` op on the server's control socket (and
/// through `control`, `fugue --host NAME web …`). `qr` is drawn by the Mac app: refused here, so
/// the CLI asks the app.
pub fn cli_op(state: &Arc<ServerState>, action: Option<&str>, block: Option<&str>) -> anyhow::Result<Value> {
    let action = action.unwrap_or("url").trim().to_lowercase();
    let web = state.feishu().web_terminal();
    match action.as_str() {
        "status" | "url" | "rotate" | "on" | "off" => {}
        "qr" => anyhow::bail!("unsupported op on server: web qr"),
        _ => anyhow::bail!("Use fugue web url|qr|status|rotate|on|off"),
    }
    match action.as_str() {
        "on" => web.set_web_shell_enabled(true)?,
        "off" => web.set_web_shell_enabled(false)?,
        "rotate" | "url" if !web.web_shell_state().enabled => {
            anyhow::bail!("Web Shell is disabled. Enable it in Settings › Integrations › Web Shell or run `fugue web on`.")
        }
        "rotate" => web.rotate_web_shell()?,
        _ => {}
    }
    let status = status_json(state, block)?;
    if action == "url" && status["url"].is_null() {
        anyhow::bail!("Web Shell has no address yet: the server has no HTTP listener");
    }
    let mut reply = json!({
        "enabled": status["enabled"],
        "url": status["url"],
        "display_url": status["display_url"],
        "relay_state": status["relay_state"],
        "active_sessions": status["active_sessions"],
    });
    if let Some(block) = block {
        reply["block_id"] = json!(normalize_id(block, "block"));
    }
    Ok(reply)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_link_prefers_a_connected_relay_then_the_lan_then_loopback() {
        let relay = Some("http://10.0.0.1:8765/t/mac-1/");
        assert_eq!(
            shell_base("connected", relay, Some("http://127.0.0.1:5000"), || panic!("no LAN lookup")),
            (Some("http://10.0.0.1:8765/t/mac-1".to_string()), "relay")
        );
        assert_eq!(
            shell_base("connecting", relay, Some("http://127.0.0.1:5000"), || None),
            (Some("http://127.0.0.1:5000".to_string()), "loopback")
        );
        assert_eq!(
            shell_base("off", None, Some("http://0.0.0.0:5000"), || Some("192.168.1.5".into())),
            (Some("http://192.168.1.5:5000".to_string()), "lan")
        );
        assert_eq!(shell_base("off", None, None, || None), (None, "none"));
        assert_eq!(shell_url("http://h/t/x", Some("tok"), Some("ab-cd")), "http://h/t/x/w?token=tok&pane=ab-cd");
        assert_eq!(shell_url("http://h", None, None), "http://h/w");
    }
}

/// Server events that change what a page's pane picker shows (`nav_tree`).
fn changes_nav(event: &str) -> bool {
    matches!(
        event.split_once('.').map(|(area, _)| area),
        Some("session" | "window")
    ) || matches!(
        event,
        "block.created" | "block.closed" | "block.focused" | "block.meta_changed" | "block.activity_changed"
            | "terminal.child_exited"
    )
}

/// How long events gather before pages are told: one `nav` for a burst (a split is a created
/// block and a layout change; a busy agent changes its title often).
const NAV_PUSH_COALESCE: std::time::Duration = std::time::Duration::from_millis(40);

/// A program's notification (event `terminal.notification`, OSC 9 / 777): owner pages raise it.
fn forward_notification(state: &std::sync::Weak<ServerState>, event: &fugue_protocol::ServerEvent) {
    if event.event != "terminal.notification" {
        return;
    }
    if let (Some(state), Some(block)) = (state.upgrade(), event.block_id.as_deref()) {
        let text = |k: &str| event.payload.get(k).and_then(Value::as_str).unwrap_or("").to_string();
        state.feishu().web_terminal().notify_terminal(block, &text("title"), &text("body"));
    }
}

/// Tells open owner pages when the workspace changes. Started once, with the HTTP listener.
pub fn spawn_nav_push(state: &Arc<ServerState>) {
    let mut events = state.subscribe_events();
    let weak = Arc::downgrade(state);
    tokio::spawn(async move {
        use tokio::sync::broadcast::error::RecvError;
        loop {
            match events.recv().await {
                // A program's notification (OSC 9 / 777): pages raise it.
                Ok(event) if event.event == "terminal.notification" => {
                    forward_notification(&weak, &event);
                    continue;
                }
                Ok(event) if changes_nav(&event.event) => {}
                Ok(_) => continue,
                Err(RecvError::Lagged(_)) => {}
                Err(RecvError::Closed) => break,
            }
            tokio::time::sleep(NAV_PUSH_COALESCE).await;
            // Whatever came meanwhile is covered by this one.
            loop {
                match events.try_recv() {
                    Ok(event) => forward_notification(&weak, &event),
                    Err(tokio::sync::broadcast::error::TryRecvError::Lagged(_)) => continue,
                    Err(_) => break,
                }
            }
            let Some(state) = weak.upgrade() else { break };
            state.feishu().web_terminal().notify_nav_changed();
        }
    });
}

#[cfg(test)]
mod nav_push_tests {
    use super::changes_nav;

    #[test]
    fn structural_and_title_events_reach_pages() {
        for event in ["window.layout_changed", "window.created", "session.label_changed", "block.created",
            "block.closed", "block.meta_changed", "terminal.child_exited"] {
            assert!(changes_nav(event), "{event}");
        }
        for event in ["terminal.bell", "terminal.progress_report", "app_server.changed", "ui.focus", "settings.changed"] {
            assert!(!changes_nav(event), "{event}");
        }
    }
}
