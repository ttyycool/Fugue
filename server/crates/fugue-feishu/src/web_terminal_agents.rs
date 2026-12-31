//! The web terminal's coding-agent launchers (feature `web_terminal_agents.v1`): the pane
//! picker's "new tab" and "new session" offer a shell and every coding agent installed on the
//! server's machine, as the Mac app's own web terminal did (`WebTerminalWorkspace.launchOptions`).
//! An agent starts with the server's `agent.launch` (contract C3), always in its default
//! permission mode: an agent started from the web terminal asks before it acts. (The Feishu
//! bridge setting `web_terminal_agents_skip_permissions` once started it in its `bypass` mode;
//! the key is still accepted in the settings and never read, see
//! `bridge::settings::RETIRED_KEYS`. The launch list keeps its `yolo` field, always false, for
//! the page.)
//!
//! The installed agents come from `agent.catalog` (without models), which can take seconds: they
//! are kept for [`LAUNCHERS_TTL`] and read again on a background thread, so the tree never waits
//! for it (the first one may list only the shell). A launch of an agent the cache does not know
//! reads the catalog once before refusing it.

use super::WebTerminalState;
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::{Duration, Instant};

pub const FEATURE: &str = "web_terminal_agents.v1";

/// How long the installed agents are trusted before they are read again.
pub const LAUNCHERS_TTL: Duration = Duration::from_secs(20);

/// The agents offered, in the Mac app's order (`WebTerminalWorkspace.launchableAgents`), by their
/// `agent.launch` ids.
pub const LAUNCHABLE_AGENTS: &[&str] = &["claude", "codex", "agy", "cursor", "traex"];

/// One installed agent the launcher offers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgentLauncher {
    pub id: String,
    pub title: String,
}

#[derive(Default)]
pub(super) struct LauncherCache {
    agents: Vec<AgentLauncher>,
    fetched: Option<Instant>,
    refreshing: bool,
}

/// The installed agents in an `agent.catalog` answer, in [`LAUNCHABLE_AGENTS`] order.
pub fn launchers_from_catalog(catalog: &Value) -> Vec<AgentLauncher> {
    let entries = catalog.get("agents").and_then(Value::as_array).cloned().unwrap_or_default();
    LAUNCHABLE_AGENTS
        .iter()
        .filter_map(|id| {
            let entry = entries.iter().find(|e| e.get("id").and_then(Value::as_str) == Some(id))?;
            if entry.get("installed").and_then(Value::as_bool) != Some(true) {
                return None;
            }
            let title = entry
                .get("display_name")
                .and_then(Value::as_str)
                .filter(|t| !t.trim().is_empty())
                .unwrap_or(id)
                .to_string();
            Some(AgentLauncher { id: id.to_string(), title })
        })
        .collect()
}

impl WebTerminalState {
    /// Reads the installed agents now (blocking; may take seconds).
    pub fn refresh_agent_launchers_now(&self) {
        let catalog = self.bridge.agent_catalog(&json!({ "agents": LAUNCHABLE_AGENTS, "models": false }));
        let mut cache = self.launchers.lock();
        cache.refreshing = false;
        match catalog {
            Ok(catalog) => {
                cache.agents = launchers_from_catalog(&catalog);
                cache.fetched = Some(Instant::now());
            }
            Err(err) => {
                // Asked again after the TTL; the last list stays.
                tracing::debug!("agent catalog for the web terminal: {err}");
                cache.fetched = Some(Instant::now());
            }
        }
    }

    fn launchers_stale(&self) -> bool {
        self.launchers.lock().fetched.is_none_or(|at| at.elapsed() >= LAUNCHERS_TTL)
    }

    /// The agents known now; a stale list is read again on a background thread.
    fn cached_launchers(self: &Arc<Self>) -> Vec<AgentLauncher> {
        let mut cache = self.launchers.lock();
        let stale = cache.fetched.is_none_or(|at| at.elapsed() >= LAUNCHERS_TTL);
        if stale && !cache.refreshing {
            cache.refreshing = true;
            let state = Arc::clone(self);
            let spawned = std::thread::Builder::new()
                .name("fugue-web-agents".into())
                .spawn(move || state.refresh_agent_launchers_now());
            if spawned.is_err() {
                cache.refreshing = false;
            }
        }
        cache.agents.clone()
    }

    /// The tree's `launch` list: the shell, then the installed agents, each
    /// `{id, title, yolo, icon}`. `yolo` (the agent starts without permission prompts) is always
    /// false.
    pub fn launch_list(self: &Arc<Self>) -> Value {
        let mut list = vec![json!({ "id": "shell", "title": "Shell", "yolo": false, "icon": "terminal" })];
        list.extend(self.cached_launchers().into_iter().map(|a| {
            json!({ "id": a.id, "title": a.title, "yolo": false, "icon": super::icons::icon_for_launch(&a.id) })
        }));
        Value::Array(list)
    }

    /// The installed agent `id`; a stale or unknown one reads the catalog first (the caller is
    /// off the async runtime).
    pub(super) fn agent_launcher(&self, id: &str) -> Option<AgentLauncher> {
        let find = |state: &Self| state.launchers.lock().agents.iter().find(|a| a.id == id).cloned();
        if let Some(found) = find(self) {
            return Some(found);
        }
        if !LAUNCHABLE_AGENTS.contains(&id) {
            return None;
        }
        if self.launchers_stale() || self.launchers.lock().agents.is_empty() {
            self.refresh_agent_launchers_now();
        }
        find(self)
    }

    /// Starts `agent` with `agent.launch` at `target`; the new terminal's block id. No
    /// `permission_mode` is sent: the agent starts in its default mode, with its prompts.
    pub(super) fn launch_agent_terminal(&self, agent: &AgentLauncher, cwd: Option<&str>, target: Value) -> anyhow::Result<String> {
        let mut params = json!({ "agent": agent.id, "target": target, "focus": false });
        if let Some(cwd) = cwd.filter(|c| !c.trim().is_empty()) {
            params["cwd"] = json!(cwd);
        }
        let launched = self.bridge.launch_agent(&params)?;
        launched
            .get("block_id")
            .and_then(Value::as_str)
            .map(String::from)
            .ok_or_else(|| anyhow::anyhow!("agent.launch gave no block"))
    }
}

#[cfg(test)]
mod tests {
    use super::super::{nav_perform, Grant};
    use super::*;
    use anyhow::{anyhow, Result};
    use fugue_conversations::ServerBridge;
    use fugue_protocol::{BlockSnapshot, LayoutNode, SessionSnapshot, WindowSnapshot};
    use parking_lot::Mutex;
    use tokio::sync::broadcast;

    struct Bridge {
        launches: Mutex<Vec<Value>>,
        catalog_calls: Mutex<usize>,
    }

    fn block(id: &str) -> BlockSnapshot {
        serde_json::from_value(json!({
            "block_id": id, "window_id": format!("window:{id}"), "session_id": "session:s", "title": "zsh",
            "label": null, "program_name": "zsh", "cwd": "/work", "cols": 80, "rows": 24, "cell_width": 8,
            "cell_height": 16, "pid": 1, "foreground_group": 1, "starting": false, "exited": null,
            "output_seq": 0, "statuses": {}
        }))
        .unwrap()
    }

    impl ServerBridge for Bridge {
        fn list_sessions(&self) -> Vec<SessionSnapshot> {
            let b = block("block:a");
            vec![SessionSnapshot {
                session_id: "session:s".into(),
                label: "Work".into(),
                cwd: "/work".into(),
                active_window_id: Some(b.window_id.clone()),
                revision: 0,
                windows: vec![WindowSnapshot {
                    window_id: b.window_id.clone(),
                    session_id: "session:s".into(),
                    label: String::new(),
                    focused_block_id: b.block_id.clone(),
                    layout: LayoutNode::Terminal { block_id: b.block_id.clone() },
                    floating: Vec::new(),
                    zoomed_block_id: None,
                    blocks: vec![b],
                    activity: None,
                    muted: false,
                    recent_focus: Vec::new(),
                }],
            }]
        }
        fn get_block(&self, id: &str) -> Option<BlockSnapshot> {
            (id == "block:a").then(|| block(id))
        }
        fn create_block(&self, _: Option<&str>, _: Option<&str>, _: Option<Vec<String>>, _: Option<String>) -> Result<BlockSnapshot> {
            Err(anyhow!("not here"))
        }
        fn write_block(&self, _: &str, _: &[u8]) -> Result<()> {
            Ok(())
        }
        fn resize_block(&self, _: &str, _: u16, _: u16) -> Result<()> {
            Ok(())
        }
        fn capture_plain(&self, _: &str, _: bool) -> Result<String> {
            Ok(String::new())
        }
        fn capture_viewport(&self, _: &str, _: bool) -> Result<String> {
            Ok(String::new())
        }
        fn capture_vt(&self, _: &str) -> Result<Vec<u8>> {
            Ok(Vec::new())
        }
        fn subscribe_raw_output(&self, _: &str) -> Result<broadcast::Receiver<Vec<u8>>> {
            Err(anyhow!("not here"))
        }
        fn new_tab(&self, _: &str, _: Option<&str>) -> Result<BlockSnapshot> {
            Ok(block("block:shell-tab"))
        }
        fn launch_agent(&self, params: &Value) -> Result<Value> {
            self.launches.lock().push(params.clone());
            Ok(json!({ "session_id": "session:s", "window_id": "window:new", "block_id": "block:agent" }))
        }
        fn agent_catalog(&self, params: &Value) -> Result<Value> {
            *self.catalog_calls.lock() += 1;
            assert_eq!(params["models"], json!(false), "the launcher needs no models");
            Ok(json!({ "agents": [
                { "id": "codex", "display_name": "Codex", "installed": true,
                  "permission_modes": [{ "id": "default" }, { "id": "bypass" }] },
                { "id": "claude", "display_name": "Claude Code", "installed": true,
                  "permission_modes": [{ "id": "default" }, { "id": "bypass" }, { "id": "plan" }] },
                { "id": "agy", "display_name": "Antigravity", "installed": true, "permission_modes": [{ "id": "default" }] },
                { "id": "cursor", "display_name": "Cursor", "installed": false,
                  "permission_modes": [{ "id": "bypass" }] },
                { "id": "opencode", "display_name": "OpenCode", "installed": true, "permission_modes": [{ "id": "default" }] },
                { "id": "grok", "display_name": "Grok", "installed": true, "permission_modes": [] }
            ]}))
        }
    }

    fn state() -> (Arc<WebTerminalState>, Arc<Bridge>) {
        let bridge = Arc::new(Bridge { launches: Mutex::new(Vec::new()), catalog_calls: Mutex::new(0) });
        (WebTerminalState::new(bridge.clone() as Arc<dyn ServerBridge>), bridge)
    }

    fn owner() -> Grant {
        Grant {
            token: "t".into(),
            block_id: "block:a".into(),
            writable: true,
            workspace: true,
            one_time: false,
            permanent: true,
            session_token: None,
            expires_at: i64::MAX,
        }
    }

    #[test]
    fn the_launch_list_is_the_shell_then_the_installed_agents() {
        let (state, bridge) = state();
        // The first tree does not wait for the catalog: it is read on a background thread.
        let first = state.launch_list();
        assert_eq!(first[0], json!({ "id": "shell", "title": "Shell", "yolo": false, "icon": "terminal" }));
        let deadline = Instant::now() + Duration::from_secs(5);
        while (*bridge.catalog_calls.lock() == 0 || state.launchers.lock().refreshing) && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
        let calls = *bridge.catalog_calls.lock();
        assert_eq!(calls, 1);
        let list = state.launch_list();
        let ids: Vec<&str> = list.as_array().unwrap().iter().map(|o| o["id"].as_str().unwrap()).collect();
        assert_eq!(ids, ["shell", "claude", "codex", "agy"], "installed only, in the app's order, none the app does not start");
        assert_eq!(list[1], json!({ "id": "claude", "title": "Claude Code", "yolo": false, "icon": "claude" }));
        assert_eq!(*bridge.catalog_calls.lock(), calls, "a fresh list is not read again");
        for entry in list.as_array().unwrap() {
            assert_eq!(entry["yolo"], json!(false), "no agent is offered without its prompts: {entry}");
        }
    }

    /// "Skip permission prompts for agents started from the web terminal" is gone and fixed off:
    /// with the old setting stored on (an older client's patch, an older settings file read at
    /// start), an agent with a bypass mode is still started with its prompts and offered as such.
    #[test]
    fn a_stored_skip_permissions_setting_starts_no_agent_without_its_prompts() {
        let dir = std::env::temp_dir().join(format!("fugue-web-agents-{}", uuid::Uuid::new_v4().simple()));
        let bridge = Arc::new(Bridge { launches: Mutex::new(Vec::new()), catalog_calls: Mutex::new(0) });
        let start = || crate::FeishuService::new(dir.join("state"), bridge.clone() as Arc<dyn ServerBridge>);
        let svc = start();
        svc.update_config(&json!({ "bridge": { "web_terminal_agents_skip_permissions": true } })).unwrap();
        assert_eq!(svc.get_config().bridge.unwrap()["web_terminal_agents_skip_permissions"], json!(true));

        // The same after a restart, which reads the saved settings.
        for svc in [svc, start()] {
            let state = svc.web_terminal();
            let before = bridge.launches.lock().len();
            let opened = nav_perform(state, "block:a", &owner(), &json!({ "action": "newSession", "launch": "claude" }));
            assert_eq!(opened.open.as_deref(), Some("block:agent"));
            let launch = bridge.launches.lock()[before].clone();
            assert_eq!(launch["agent"], json!("claude"));
            assert!(launch.get("permission_mode").is_none(), "{launch}");
            let list = state.launch_list();
            assert!(list.as_array().unwrap().iter().any(|e| e["id"] == json!("claude")), "{list}");
            assert!(list.as_array().unwrap().iter().all(|e| e["yolo"] == json!(false)), "{list}");
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Relay to Agent from the page: the packet the app builds, then the target agent started
    /// with its kickoff prompt beside the source (or in a new tab), labelled as the app labels it.
    #[test]
    fn a_relay_starts_the_target_agent_with_the_handoff_prompt() {
        let (state, bridge) = state();
        let relay = |extra: Value| {
            let mut req = json!({ "action": "relay", "pane": "a", "target": "claude", "role": "reviewAndTest", "instruction": "check the tests" });
            for (k, v) in extra.as_object().unwrap() {
                req[k] = v.clone();
            }
            nav_perform(&state, "block:a", &owner(), &req)
        };
        let copied = relay(json!({ "copy": true }));
        let markdown = copied.extra.as_ref().and_then(|e| e["markdown"].as_str()).unwrap_or("").to_string();
        assert!(markdown.starts_with("# Fugue Multi-Agent Relay Packet"), "{markdown}");
        assert!(markdown.contains("check the tests"));
        assert!(bridge.launches.lock().is_empty(), "copying starts nothing");

        let split = relay(json!({}));
        assert_eq!((split.error, split.focus.as_deref()), (None, Some("block:agent")));
        let launch = bridge.launches.lock()[0].clone();
        assert_eq!(launch["agent"], json!("claude"));
        assert_eq!(launch["target"], json!({ "kind": "split", "block_id": "block:a", "direction": "right" }));
        let prompt = launch["prompt"].as_str().unwrap();
        assert!(prompt.starts_with("[Fugue Agent Relay from "), "{prompt}");
        assert!(prompt.contains("Handoff instruction: check the tests"), "{prompt}");
        assert!(launch["label"].as_str().unwrap().starts_with("Claude Code · "), "{launch}");

        let tab = relay(json!({ "disposition": "newTab", "target": "codex" }));
        assert_eq!(tab.open.as_deref(), Some("block:agent"));
        assert_eq!(bridge.launches.lock()[1]["target"], json!({ "kind": "new_window", "session_id": "session:s" }));
        // An agent that is not installed cannot be the target.
        let missing = relay(json!({ "target": "cursor" }));
        assert_eq!(missing.error, Some("agent"));
        assert_eq!(relay(json!({ "target": "nobody" })).error, Some("target"));
    }

    #[test]
    fn launching_an_agent_starts_it_with_agent_launch_and_its_permission_prompts() {
        let (state, bridge) = state();
        // The cache is empty: a launch reads the catalog first.
        let opened = nav_perform(&state, "block:a", &owner(), &json!({ "action": "newTab", "session": "s", "launch": "codex" }));
        assert_eq!(opened.error, None);
        assert_eq!(opened.open.as_deref(), Some("block:agent"));
        let first = bridge.launches.lock()[0].clone();
        assert_eq!(first["agent"], json!("codex"));
        assert_eq!(first["target"], json!({ "kind": "new_window", "session_id": "session:s" }));
        assert_eq!(first["cwd"], json!("/work"));
        assert_eq!(first["focus"], json!(false));
        assert!(first.get("permission_mode").is_none(), "prompts stay on");

        let opened = nav_perform(&state, "block:a", &owner(), &json!({ "action": "newSession", "launch": "claude" }));
        assert_eq!(opened.open.as_deref(), Some("block:agent"));
        let second = bridge.launches.lock()[1].clone();
        assert_eq!(second["target"], json!({ "kind": "new_session" }));
        assert!(second.get("permission_mode").is_none(), "claude has a bypass mode and is not started in it");

        let agy = nav_perform(&state, "block:a", &owner(), &json!({ "action": "newTab", "session": "s", "launch": "agy" }));
        assert_eq!(agy.error, None);
        assert!(bridge.launches.lock()[2].get("permission_mode").is_none());

        let split = nav_perform(&state, "block:a", &owner(), &json!({ "action": "splitPane", "pane": "a", "axis": "rows", "launch": "codex" }));
        assert_eq!(split.focus.as_deref(), Some("block:agent"));
        assert_eq!(bridge.launches.lock()[3]["target"], json!({ "kind": "split", "block_id": "block:a", "direction": "down" }));

        // A shell keeps the plain path; an agent that is not installed is refused.
        let shell = nav_perform(&state, "block:a", &owner(), &json!({ "action": "newTab", "session": "s", "launch": "shell" }));
        assert_eq!(shell.open.as_deref(), Some("block:shell-tab"));
        let cursor = nav_perform(&state, "block:a", &owner(), &json!({ "action": "newTab", "session": "s", "launch": "cursor" }));
        assert_eq!(cursor.error, Some("launch"));
        let bogus = nav_perform(&state, "block:a", &owner(), &json!({ "action": "newTab", "session": "s", "launch": "rm -rf" }));
        assert_eq!(bogus.error, Some("launch"));
        assert_eq!(bridge.launches.lock().len(), 4);
    }
}
