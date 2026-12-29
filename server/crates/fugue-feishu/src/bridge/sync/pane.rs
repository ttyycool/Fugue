//! Desktop pane-header actions. The server that owns the PTY also owns the
//! topic. Only return menu state, never the bot configuration or chat IDs.
use super::{block_runs_agent, Duration, FeishuService, Result, Value};
use anyhow::ensure;
use serde_json::json;

pub const FEATURE: &str = "feishu_pane.v1";

pub fn handles(method: &str) -> bool {
    matches!(method, "feishu.pane.info" | "feishu.pane.bind" | "feishu.pane.sync" | "feishu.pane.unbind")
}

impl FeishuService {
    pub async fn handle_pane_rpc(&self, method: &str, params: &Value) -> Result<Value> {
        ensure!(handles(method), "Unknown Feishu pane action");
        let raw = params["block_id"].as_str().unwrap_or("").trim();
        let id = raw.strip_prefix("block:").unwrap_or(raw);
        ensure!(!id.is_empty(), "block_id required");
        let block = format!("block:{id}");
        let info = method == "feishu.pane.info";
        let cfg = self.get_config();
        let enabled = cfg.enabled && [&cfg.app_id, &cfg.app_secret, &cfg.receive_id]
            .iter().all(|field| !field.trim().is_empty());
        if info && !enabled {
            return Ok(json!({"enabled": false}));
        }
        ensure!(enabled, "Feishu is disabled or not configured");
        let ctx = self.block_context(&block).ok_or_else(|| anyhow::anyhow!("Pane no longer exists"))?;
        let agent = block_runs_agent(&ctx.block);
        let bound = self.topics.read().binding(&block).is_some();
        if info {
            return Ok(json!({"enabled": true, "agent": agent, "bound": bound}));
        }
        // A menu opened before an unbind must never create a replacement
        // topic when the user selected Sync Card.
        if method == "feishu.pane.unbind" {
            if bound {
                ensure!(self.finalize_exited_topic(&block, Some(ctx.block), true, "unbound from desktop").await,
                    "Feishu topic is busy");
            }
        } else {
            ensure!(agent, "Only coding agent panes are synced to Feishu.");
            let create = method == "feishu.pane.bind";
            ensure!(bound != create, "Feishu binding changed. Reopen the pane menu.");
            ensure!(self.sync.locks.wait_for_idle_and_lock(&block, "pane_sync", Some(Duration::from_secs(5))).await,
                "Feishu topic is busy");
            self.sync.locks.unlock(&block);
            let result = self.sync_block(&ctx, true, create).await;
            self.save_topics();
            ensure!(result?.is_some(), "Could not bind this pane to a Feishu topic.");
        }
        Ok(json!({"ok": true}))
    }
}
