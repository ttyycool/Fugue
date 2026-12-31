//! The Feishu items of the Web Shell's menus (`fugue_web::web_terminal::feishu`), done by the
//! bridge as the Mac app's own menus do: `feishu.groups.*` for the groups, the server's own
//! streaming for a pane's topic.

use super::settings::{BridgeSettings, GroupLayout};
use super::sync::block_runs_agent;
use crate::FeishuService;
use fugue_conversations::i18n::l;
use fugue_web::web_terminal::feishu::{FeishuAction, FeishuGroupBinding, FeishuItems, FeishuMenu, FeishuRefusal};
use futures_util::future::BoxFuture;
use serde_json::json;
use std::sync::Arc;

impl FeishuItems for FeishuService {
    fn menu(&self, block_ids: &[&str]) -> Option<FeishuMenu> {
        let cfg = self.get_config();
        let configured = !cfg.app_id.trim().is_empty() && !cfg.app_secret.trim().is_empty() && !cfg.receive_id.trim().is_empty();
        if !cfg.enabled || !configured {
            return None;
        }
        let settings = BridgeSettings::from_config(&cfg);
        let mut menu = FeishuMenu {
            groups: settings.allow_inbound_control && settings.group_session_layout == GroupLayout::Flat,
            ..Default::default()
        };
        let topics = self.topics.read();
        for block in block_ids {
            if let Some(group) = topics.group_binding_for_block(block) {
                let name = if group.chat_name.trim().is_empty() { group.chat_id.clone() } else { group.chat_name.clone() };
                menu.group_bindings.push(FeishuGroupBinding { block_id: block.to_string(), chat_id: group.chat_id.clone(), chat_name: name });
            }
            if topics.binding(block).is_some() {
                menu.topics.push(block.to_string());
            }
        }
        drop(topics);
        menu.chats = self
            .discovered_chats
            .read()
            .iter()
            .filter(|c| !c.chat_id.trim().is_empty())
            .map(|c| (c.chat_id.clone(), c.name.clone()))
            .collect();
        Some(menu)
    }

    fn act(self: Arc<Self>, action: FeishuAction) -> BoxFuture<'static, Result<(), FeishuRefusal>> {
        Box::pin(async move {
            let refused = |error: anyhow::Error| FeishuRefusal::Refused(error.to_string());
            match action {
                FeishuAction::RefreshChats => {
                    let cfg = self.get_config();
                    let chats = self.messenger().list_chats(&cfg, 50).await.map_err(refused)?;
                    self.set_discovered_chats(chats);
                }
                FeishuAction::NewGroup { block_id } => {
                    self.handle_groups_rpc("feishu.groups.create_and_bind", &json!({ "block_id": block_id })).await.map_err(refused)?;
                }
                FeishuAction::BindGroup { block_id, chat_id, chat_name } => {
                    let params = json!({ "chat_id": chat_id, "chat_name": chat_name, "block_id": block_id });
                    self.handle_groups_rpc("feishu.groups.bind", &params).await.map_err(refused)?;
                }
                FeishuAction::UnbindGroup { chat_id } => {
                    self.handle_groups_rpc("feishu.groups.unbind", &json!({ "chat_id": chat_id })).await.map_err(refused)?;
                }
                FeishuAction::Sync { block } => {
                    // As the app's: only a coding agent's pane streams.
                    if !block_runs_agent(&block) {
                        return Err(FeishuRefusal::Refused(l("Only coding agent panes are synced to Feishu.")));
                    }
                    // `syncSpecificPane`: a forced pass that opens the topic when the pane has none.
                    let Some(ctx) = self.block_context(&block.block_id) else { return Err(FeishuRefusal::Gone) };
                    let result = self.sync_block(&ctx, true, true).await;
                    self.save_topics();
                    if result.map_err(refused)?.is_none() {
                        return Err(FeishuRefusal::Refused(l("Could not bind this pane to a Feishu topic.")));
                    }
                }
                FeishuAction::Unbind { block } => {
                    if self.topics.read().binding(&block.block_id).is_some() {
                        let id = block.block_id.clone();
                        self.finalize_exited_topic(&id, Some(block), true, "unbound from the Web Shell").await;
                    }
                }
            }
            Ok(())
        })
    }
}

/// The pages of the service that this bot runs in (the pages' own tests are `fugue-web`'s).
#[cfg(test)]
mod tests {
    use super::*;
    use anyhow::{anyhow, Result};
    use fugue_conversations::ServerBridge;
    use fugue_protocol::{BlockSnapshot, LayoutNode, SessionSnapshot, WindowSnapshot};
    use parking_lot::Mutex;
    use serde_json::Value;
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

    /// "Skip permission prompts for agents started from the web terminal" is gone and fixed off:
    /// with the old setting stored on (an older client's patch, an older settings file read at
    /// start), an agent with a bypass mode is still started with its prompts and offered as such.
    #[test]
    fn a_stored_skip_permissions_setting_starts_no_agent_without_its_prompts() {
        let dir = std::env::temp_dir().join(format!("fugue-web-agents-{}", uuid::Uuid::new_v4().simple()));
        let bridge = Arc::new(Bridge { launches: Mutex::new(Vec::new()), catalog_calls: Mutex::new(0) });
        let start = || FeishuService::new(dir.join("state"), bridge.clone() as Arc<dyn ServerBridge>);
        let svc = start();
        svc.update_config(&json!({ "bridge": { "web_terminal_agents_skip_permissions": true } })).unwrap();
        assert_eq!(svc.get_config().bridge.unwrap()["web_terminal_agents_skip_permissions"], json!(true));

        // The same after a restart, which reads the saved settings.
        for svc in [svc, start()] {
            let state = svc.web_terminal();
            let before = bridge.launches.lock().len();
            let opened = state.owner_nav("block:a", &json!({ "action": "newSession", "launch": "claude" })).unwrap();
            assert_eq!(opened.as_deref(), Some("block:agent"));
            let launch = bridge.launches.lock()[before].clone();
            assert_eq!(launch["agent"], json!("claude"));
            assert!(launch.get("permission_mode").is_none(), "{launch}");
            let list = state.launch_list();
            assert!(list.as_array().unwrap().iter().any(|e| e["id"] == json!("claude")), "{list}");
            assert!(list.as_array().unwrap().iter().all(|e| e["yolo"] == json!(false)), "{list}");
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
}
