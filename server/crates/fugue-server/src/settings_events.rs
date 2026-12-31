//! Server-level settings changed (`settings_events.v1`): one event, `settings.changed
//! {area, revision}`, tells every client (the Terminal app, Fugue Agents, the menu-bar helper,
//! the Windows tray) that an area of the server's settings changed, whoever changed it. A client
//! reads the area again with the read RPC it already uses:
//!
//! | Area | Changed by | Read with |
//! |---|---|---|
//! | `server` | `server.set_config` (port, LAN, token, node name, activity) | `server.get_config` |
//! | `relay` | `server.set_config` (relay URL/on/token/tunnel), an older app's `feishu.set_config` | `server.get_config` |
//! | `webshell` | `webshell.set_enabled`, `webshell.rotate`, `webshell.adopt_token`, `fugue web` | `webshell.status` |
//! | `feishu` | `feishu.set_config`, `feishu.update_config`, registration (incl. a permission top-up), the bot recording its owner or pairing | `feishu.get_config`, `feishu.status` |
//! | `feishu_schedules` | `feishu.schedule.*`, `/schedule` in Feishu, runs | `feishu.schedule.state` |
//! | `feishu_grants` | `feishu.grants.*`, `/grant` and `/revoke` in Feishu, expiry | `feishu.grants.list` |
//! | `feishu_routes` | `feishu.route.*`, `feishu.session_route.*`, `fugue feishu route`, a tab opening with a route or closing, a routed tab's topic opening or moving, `/bind` and `/unbind` of a flat group | `feishu.routes.get` |
//! | `agent_integrations` | `agent.integrations.install` / `uninstall` | `agent.integrations.status` |
//! | `agent_commands` | `agent.commands.add` / `update` / `remove` | `agent.commands.list` |
//! | `remote_hosts` | `remote_hosts.*` (also announced by `remote_hosts.changed`) | `remote_hosts.list` |
//!
//! `revision` counts this area's changes since the server started (1 for the first); a client
//! only needs it to tell events apart. `settings.revisions` answers every area's current count.
//!
//! Every area but `agent_integrations` and `agent_commands` has a cheap fingerprint of its state. A settings RPC
//! checks the areas it may touch right after it succeeds and announces the ones whose
//! fingerprint moved, so a call that changes nothing announces nothing (a client that re-reads
//! on the event and writes back the same values cannot loop). Changes made without an RPC (a
//! `/schedule` typed in Feishu, the bot pairing itself, a grant expiring) are caught by a
//! watcher that checks the fingerprints every second (`spawn_watcher`). Agent integrations are
//! files the server does not watch: their install and uninstall always announce. The registered
//! agent commands change only by those requests, which always announce as well.

use crate::state::ServerState;
use parking_lot::Mutex;
use serde_json::{json, Value};
use std::collections::hash_map::DefaultHasher;
use std::collections::HashMap;
use std::hash::{Hash, Hasher};
use std::sync::Arc;
use std::time::Duration;

/// Advertised in `server.version` / `server.info` `features`.
pub const FEATURE: &str = "settings_events.v1";
pub const EVENT: &str = "settings.changed";

pub const SERVER: &str = "server";
pub const RELAY: &str = "relay";
pub const WEBSHELL: &str = "webshell";
pub const FEISHU: &str = "feishu";
pub const FEISHU_SCHEDULES: &str = "feishu_schedules";
pub const FEISHU_GRANTS: &str = "feishu_grants";
pub const FEISHU_ROUTES: &str = "feishu_routes";
pub const AGENT_INTEGRATIONS: &str = "agent_integrations";
pub const AGENT_COMMANDS: &str = "agent_commands";
pub const REMOTE_HOSTS: &str = "remote_hosts";

/// Every area, in the order `settings.revisions` lists them.
pub const AREAS: &[&str] = &[
    SERVER,
    RELAY,
    WEBSHELL,
    FEISHU,
    FEISHU_SCHEDULES,
    FEISHU_GRANTS,
    FEISHU_ROUTES,
    AGENT_INTEGRATIONS,
    AGENT_COMMANDS,
    REMOTE_HOSTS,
];

/// The areas with a fingerprint: what the watcher checks.
const WATCHED: &[&str] = &[SERVER, RELAY, WEBSHELL, FEISHU, FEISHU_SCHEDULES, FEISHU_GRANTS, FEISHU_ROUTES, REMOTE_HOSTS];

#[derive(Default)]
struct AreaState {
    /// The fingerprint last announced (or seen by the watcher's first look); None: never seen.
    fingerprint: Option<u64>,
    revision: u64,
}

/// Per-server bookkeeping: each area's last fingerprint and revision.
#[derive(Default)]
pub struct SettingsEvents {
    areas: Mutex<HashMap<&'static str, AreaState>>,
}

impl SettingsEvents {
    /// The area's revision now (0: unchanged since the server started).
    pub fn revision(&self, area: &str) -> u64 {
        self.areas.lock().get(area).map(|a| a.revision).unwrap_or(0)
    }

    /// Whether a fingerprint of `area` was recorded.
    fn knows(&self, area: &str) -> bool {
        self.areas.lock().get(area).is_some_and(|a| a.fingerprint.is_some())
    }

    /// Records `fingerprint` for `area`; returns the new revision when it is a change to
    /// announce. `force` announces even an unchanged (or missing) fingerprint; `baseline`
    /// records a first fingerprint without announcing it.
    fn record(&self, area: &'static str, fingerprint: Option<u64>, force: bool, baseline: bool) -> Option<u64> {
        let mut areas = self.areas.lock();
        let entry = areas.entry(area).or_default();
        if baseline {
            if fingerprint.is_some() {
                entry.fingerprint = fingerprint;
            }
            return None;
        }
        let changed = match (entry.fingerprint, fingerprint) {
            (_, None) => false,
            (None, Some(_)) => true,
            (Some(old), Some(new)) => old != new,
        };
        if fingerprint.is_some() {
            entry.fingerprint = fingerprint;
        }
        if !(changed || force) {
            return None;
        }
        entry.revision += 1;
        Some(entry.revision)
    }
}

fn hash_of(value: &impl Hash) -> u64 {
    let mut hasher = DefaultHasher::new();
    value.hash(&mut hasher);
    hasher.finish()
}

fn hash_json(value: &impl serde::Serialize) -> u64 {
    hash_of(&serde_json::to_string(value).unwrap_or_default())
}

/// A cheap fingerprint of `area`'s state; None for an area without one.
fn fingerprint(state: &ServerState, area: &str) -> Option<u64> {
    match area {
        SERVER => {
            let saved = state.server_config();
            Some(hash_json(&json!({
                "http_port": saved.http_port,
                "allow_lan": saved.allow_lan,
                "auth_token": saved.auth_token,
                "node_name": saved.node_name,
                "activity": saved.activity,
            })))
        }
        RELAY => {
            let saved = state.server_config();
            Some(hash_of(&(
                saved.relay_enabled,
                saved.relay_url.clone(),
                saved.relay_auth_token.clone(),
                saved.tunnel_id.clone(),
            )))
        }
        WEBSHELL => {
            let web = state.feishu().web_terminal().web_shell_state();
            Some(hash_of(&(web.enabled, web.has_token, web.active_token)))
        }
        FEISHU => Some(hash_json(&(
            state.feishu().get_config(), state.feishu().user_oauth().revision(), state.feishu().personal_trigger_revision(),
        ))),
        FEISHU_SCHEDULES => Some(state.feishu().schedule_revision()),
        FEISHU_GRANTS => Some(state.feishu().grants_revision()),
        // The routes with their states, the flat group bindings and the session defaults.
        FEISHU_ROUTES => Some(hash_json(&crate::feishu_routes::fingerprint_source(state))),
        // Not opened yet (it loads on first use): nothing to compare.
        REMOTE_HOSTS => state.remote_hosts.get().map(|r| r.revision()),
        _ => None,
    }
}

fn announce(state: &ServerState, area: &'static str, revision: u64) {
    state.emit_event(EVENT, None, None, None, json!({ "area": area, "revision": revision }));
}

/// Checks `area` now and announces it if it changed (or `force`).
pub fn note(state: &ServerState, area: &'static str, force: bool) {
    let fp = fingerprint(state, area);
    if let Some(revision) = state.settings_events().record(area, fp, force, false) {
        announce(state, area, revision);
    }
}

/// The areas a successful call of `method` may have changed, and whether it always announces.
fn areas_for(method: &str, params: &Value) -> (&'static [&'static str], bool) {
    match method {
        // Reads.
        "remote_hosts.list" | "remote_hosts.resolve" | "feishu.schedule.state" => (&[], false),
        "feishu.route.check" | "feishu.route.status" | "feishu.routes.get" | "feishu.routes.refresh_chats" => (&[], false),
        "feishu.groups.list" => (&[], false),
        "server.set_config" => (&[SERVER, RELAY], false),
        // An older app's relay travels with its Feishu settings.
        "feishu.set_config" => (&[FEISHU, RELAY], false),
        "feishu.update_config" => (&[FEISHU], false),
        "webshell.rotate" => (&[WEBSHELL], true),
        "webshell.set_enabled" | "webshell.adopt_token" => (&[WEBSHELL], false),
        m if m.starts_with("feishu.registration.") => (&[FEISHU], false),
        m if m.starts_with("feishu.schedule.") => (&[FEISHU_SCHEDULES], false),
        m if m.starts_with("feishu.grants.") => (&[FEISHU_GRANTS], false),
        m if m.starts_with("feishu.route.") || m.starts_with("feishu.session_route.") || m.starts_with("feishu.groups.") => (&[FEISHU_ROUTES], false),
        // `fugue feishu route` forwarded by the app, a tab that opens with a route (its
        // session's default group, or the one a client hands back), or a restored split that
        // migrates a flat group binding.
        "feishu.cli" | "window.new" | "session.new_window" | "session.create" | "block.split" | "session.new_split" | "agent.launch" => (&[FEISHU_ROUTES], false),
        "agent.integrations.install" | "agent.integrations.uninstall" => {
            if params.get("dry_run").and_then(Value::as_bool) == Some(true) {
                (&[], false)
            } else {
                (&[AGENT_INTEGRATIONS], true)
            }
        }
        "agent.commands.add" | "agent.commands.update" | "agent.commands.remove" => (&[AGENT_COMMANDS], true),
        m if m.starts_with("remote_hosts.") => (&[REMOTE_HOSTS], false),
        // A `fugue` CLI op (`fugue web on`, `fugue remote add`, …): whatever it touched.
        "control" => (WATCHED, false),
        _ => (&[], false),
    }
}

/// After `method` succeeded: announces the settings areas it changed.
pub fn after_rpc(state: &ServerState, method: &str, params: &Value) {
    let (areas, force) = areas_for(method, params);
    for area in areas {
        note(state, area, force);
    }
}

pub fn handles(method: &str) -> bool {
    method == "settings.revisions"
}

/// `settings.revisions` → `{areas: {server: n, …}}`.
pub fn dispatch(state: &ServerState, method: &str) -> anyhow::Result<Value> {
    match method {
        "settings.revisions" => {
            let events = state.settings_events();
            let areas: serde_json::Map<String, Value> = AREAS
                .iter()
                .map(|a| (a.to_string(), json!(events.revision(a))))
                .collect();
            Ok(json!({ "areas": areas }))
        }
        other => Err(anyhow::anyhow!("method_not_found: {other}")),
    }
}

/// Records every area's fingerprint as it is now, without announcing. Done when the server state
/// is made and again when the watcher starts (after `server-config.json` was loaded).
pub fn baseline(state: &ServerState) {
    for area in WATCHED {
        let fp = fingerprint(state, area);
        state.settings_events().record(area, fp, false, true);
    }
}

/// Catches the changes no settings RPC made (Feishu commands, pairing, expiry, another process
/// writing a file the server re-reads): every `interval`, each watched area is checked.
pub fn spawn_watcher(state: &Arc<ServerState>, interval: Duration) -> tokio::task::JoinHandle<()> {
    baseline(state);
    let weak = Arc::downgrade(state);
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(interval);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        tick.tick().await;
        loop {
            tick.tick().await;
            let Some(state) = weak.upgrade() else { return };
            for area in WATCHED {
                // An area seen for the first time (the remote hosts, loaded on first use) is a
                // baseline: only an RPC that changed it says so.
                if state.settings_events().knows(area) {
                    note(&state, area, false);
                } else {
                    let fp = fingerprint(&state, area);
                    state.settings_events().record(area, fp, false, true);
                }
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_fingerprint_announces_only_when_it_moves() {
        let events = SettingsEvents::default();
        assert_eq!(events.record(SERVER, Some(1), false, true), None, "a baseline is silent");
        assert_eq!(events.record(SERVER, Some(5), false, true), None, "a new baseline too");
        assert_eq!(events.record(SERVER, Some(1), false, true), None);
        assert_eq!(events.record(SERVER, Some(1), false, false), None, "unchanged");
        assert_eq!(events.record(SERVER, Some(2), false, false), Some(1));
        assert_eq!(events.record(SERVER, Some(2), false, false), None);
        assert_eq!(events.record(SERVER, Some(2), true, false), Some(2), "forced");
        assert_eq!(events.revision(SERVER), 2);
        assert_eq!(events.revision(RELAY), 0);
        // Without a baseline the first look is a change: the RPC that ran did something.
        assert_eq!(events.record(RELAY, Some(9), false, false), Some(1));
        // An area without a fingerprint announces only when forced.
        assert_eq!(events.record(AGENT_INTEGRATIONS, None, false, false), None);
        assert_eq!(events.record(AGENT_INTEGRATIONS, None, true, false), Some(1));
    }

    #[test]
    fn methods_map_to_their_areas() {
        let none = json!({});
        assert_eq!(areas_for("server.set_config", &none), (&[SERVER, RELAY][..], false));
        assert_eq!(areas_for("feishu.set_config", &none).0, &[FEISHU, RELAY][..]);
        assert_eq!(areas_for("feishu.update_config", &none), (&[FEISHU][..], false));
        assert_eq!(areas_for("feishu.permissions.audit", &none).0.len(), 0);
        assert_eq!(areas_for("feishu.card_footer.test", &none).0.len(), 0);
        assert_eq!(areas_for("webshell.rotate", &none), (&[WEBSHELL][..], true));
        assert_eq!(areas_for("webshell.set_appearance", &none).0.len(), 0);
        assert_eq!(areas_for("feishu.schedule.add", &none).0, &[FEISHU_SCHEDULES][..]);
        assert_eq!(areas_for("feishu.grants.apply", &none).0, &[FEISHU_GRANTS][..]);
        assert_eq!(areas_for("agent.integrations.install", &none), (&[AGENT_INTEGRATIONS][..], true));
        assert_eq!(areas_for("agent.integrations.install", &json!({"dry_run": true})).0.len(), 0);
        assert_eq!(areas_for("agent.integrations.status", &none).0.len(), 0);
        assert_eq!(areas_for("agent.commands.add", &none), (&[AGENT_COMMANDS][..], true));
        assert_eq!(areas_for("agent.commands.check", &none).0.len(), 0);
        assert_eq!(areas_for("remote_hosts.add", &none).0, &[REMOTE_HOSTS][..]);
        assert_eq!(areas_for("feishu.registration.poll", &none).0, &[FEISHU][..]);
        assert_eq!(areas_for("session.create", &none).0, &[FEISHU_ROUTES][..]);
        assert_eq!(areas_for("window.new", &none).0, &[FEISHU_ROUTES][..]);
        assert_eq!(areas_for("block.split", &none).0, &[FEISHU_ROUTES][..]);
        assert_eq!(areas_for("session.new_split", &none).0, &[FEISHU_ROUTES][..]);
        assert_eq!(areas_for("feishu.route.set", &none).0, &[FEISHU_ROUTES][..]);
        assert_eq!(areas_for("feishu.groups.bind", &none).0, &[FEISHU_ROUTES][..]);
        assert_eq!(areas_for("feishu.groups.unbind", &none).0, &[FEISHU_ROUTES][..]);
        assert_eq!(areas_for("feishu.groups.create_and_bind", &none).0, &[FEISHU_ROUTES][..]);
        assert_eq!(areas_for("feishu.groups.list", &none).0.len(), 0);
        assert_eq!(areas_for("feishu.session_route.clear", &none).0, &[FEISHU_ROUTES][..]);
        assert_eq!(areas_for("feishu.cli", &none).0, &[FEISHU_ROUTES][..]);
        assert_eq!(areas_for("feishu.routes.get", &none).0.len(), 0);
        assert_eq!(areas_for("feishu.route.status", &none).0.len(), 0);
        assert_eq!(areas_for("session.close", &none).0.len(), 0);
        assert_eq!(areas_for("remote_hosts.list", &none).0.len(), 0);
        assert_eq!(areas_for("feishu.schedule.state", &none).0.len(), 0);
    }
}
