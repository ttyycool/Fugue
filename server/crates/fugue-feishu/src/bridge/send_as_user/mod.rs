//! Per-message consent for personal delivery. Only an inbound card action can start execution.
mod approval;
mod card;
mod executor;
mod policy;
mod provider;
mod qr;
pub(super) mod resolve;
#[cfg(test)]
mod tests;
mod ticket;
mod vault;

use super::{
    proactive::CliFailure,
    settings::{effective_owner_open_id, BridgeSettings},
};
use crate::{FeishuInboundCardAction, FeishuService};
use approval::ApprovalChannel;
use fugue_protocol::FeishuConfigDto;
use parking_lot::{Mutex, RwLock};
use serde_json::{json, Value};
use std::{
    collections::HashSet,
    path::Path,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
    time::Duration,
};
use ticket::{Phase, Ticket};

pub const FEATURE: &str = "feishu_send_as_user.v1";
pub(super) const USER_SCOPES: [&str; 2] = [vault::SCOPES[0], vault::SCOPES[1]];

pub(crate) struct SendAsUserState {
    vault: Mutex<vault::Vault>,
    plugins: Arc<fugue_plugins::PluginRegistry>,
    host: Mutex<Option<Arc<fugue_plugins::StdioJsonRpcHost>>>,
    pub(super) account: Mutex<Option<String>>,
    active_qr_logins: Mutex<std::collections::HashMap<String, Arc<qr::Login>>>,
    tickets: Mutex<ticket::Book>,
    generation: AtomicU64,
    collaborator_tainted_blocks: RwLock<HashSet<String>>,
    sweep_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

impl SendAsUserState {
    pub(crate) fn new(dir: &Path, plugins_dir: std::path::PathBuf) -> Self {
        Self {
            plugins: Arc::new(fugue_plugins::PluginRegistry::new(plugins_dir, dir.join("plugin-data"))),
            host: Mutex::default(),
            account: Mutex::default(),
            active_qr_logins: Mutex::default(),
            vault: Mutex::new(vault::Vault::new(dir)),
            tickets: Mutex::default(),
            generation: AtomicU64::new(0),
            collaborator_tainted_blocks: RwLock::default(),
            sweep_task: Mutex::default(),
        }
    }
    pub(super) fn generation(&self) -> u64 {
        self.generation.load(Ordering::Acquire)
    }
}

fn failure(code: &'static str, reason: &'static str, message: &str) -> CliFailure {
    let mut err = CliFailure::new(message, code);
    err.details = Some(json!({"status":"error","reason":reason,"code":code}).as_object().unwrap().clone());
    err
}

fn denied(reason: &'static str, message: &str) -> CliFailure {
    failure("permission_denied", reason, message)
}
fn bad(message: &str) -> CliFailure {
    failure("bad_request", "invalid_request", message)
}

impl FeishuService {
    /// Caller holds config_update. Never hold a ticket lock across HTTP or a refresh.
    pub(crate) fn replace_user_send_config(&self, next: FeishuConfigDto) {
        let old = self.get_config();
        let secret_changed = old.app_secret != next.app_secret;
        let switched = provider::active_provider_id(&old) != provider::active_provider_id(&next);
        if switched
            || old.app_id.trim() != next.app_id.trim()
            || old.domain != next.domain
            || secret_changed
            || effective_owner_open_id(&old) != effective_owner_open_id(&next)
            || (policy::owner(&next).is_err()
                && (policy::owner(&old).is_ok() || !BridgeSettings::from_config(&next).personal_trigger_enabled))
        {
            self.invalidate_user_sends(&old);
        }
        *self.config.write() = next;
        // The app secret also unlocks the personal grant. Settings must read its status again.
        if secret_changed || switched {
            self.user_oauth.bump();
        }
    }

    fn invalidate_user_sends(&self, cfg: &FeishuConfigDto) {
        self.send_as_user.generation.fetch_add(1, Ordering::AcqRel);
        self.user_oauth.cancel_send_logins();
        self.close_plugin(cfg);
        let mut updates = Vec::new();
        for t in self.send_as_user.tickets.lock().rows.values_mut() {
            if matches!(t.phase, Phase::Pending | Phase::Unknown) {
                t.transition(Phase::Cancelled, self.user_oauth.now());
                updates.push(t.clone());
            }
        }
        self.patch_send_cards(cfg, updates);
    }

    fn close_plugin(&self, cfg: &FeishuConfigDto) {
        self.cancel_qr_logins(cfg);
        self.send_as_user.account.lock().take();
        if let Some(host) = self.send_as_user.host.lock().take() {
            if !self.stop_personal_trigger(true) { host.retire(); }
        }
    }

    pub(crate) fn stop_user_send(&self) {
        self.close_plugin(&self.get_config());
        self.send_as_user.generation.fetch_add(1, Ordering::AcqRel);
        if let Some(task) = self.send_as_user.sweep_task.lock().take() {
            task.abort();
        }
        self.send_as_user.tickets.lock().rows.clear();
    }

    fn sweep_user_sends(&self) {
        let expired = self.send_as_user.tickets.lock().sweep(self.user_oauth.now());
        self.patch_send_cards(&self.get_config(), expired);
    }

    fn start_sweeper(self: &Arc<Self>) {
        let mut task = self.send_as_user.sweep_task.lock();
        if task.as_ref().is_some_and(|h| !h.is_finished()) {
            return;
        }
        let weak = Arc::downgrade(self);
        *task = Some(tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_secs(30)).await;
                let Some(svc) = weak.upgrade() else { break };
                svc.sweep_user_sends();
                let mut task = svc.send_as_user.sweep_task.lock();
                if svc.send_as_user.tickets.lock().rows.is_empty() {
                    task.take();
                    break;
                }
            }
        }));
    }

    pub(super) async fn request_user_send(self: &Arc<Self>, args: &Value, block: Option<&str>) -> Result<Value, CliFailure> {
        let state = &self.send_as_user;
        let (generation, cfg) = {
            let _change = self.config_update.lock();
            (state.generation(), self.get_config())
        };
        let owner = policy::owner(&cfg)?;
        let origin = args["origin_block"].as_str().map(str::trim).filter(|s| !s.is_empty())
            .map(super::proactive::normalize_block_id);
        self.check_source(origin.as_deref())?;
        self.check_source(block)?;
        let payload = policy::freeze(args, &BridgeSettings::from_config(&cfg))?;
        let provider = self.provider(&cfg, generation)?;
        let mut identity = provider.preflight(&payload)?;
        let target = provider.resolve_target(args, &mut identity).await?;
        policy::target(&cfg, &target)?;
        let mut t = Ticket::new(&cfg, owner, target, payload, self.user_oauth.now());
        t.generation = generation;
        t.name = identity.name;
        t.provider_name = provider.capabilities().name;
        t.provider_account_id = identity.id;
        t.supports_idempotency = identity.idempotent;
        t.block = block.map(String::from);
        t.origin = origin;
        t.source = match t.origin.as_deref().or(block) {
            Some(id) => self
                .block_context(id)
                .map(|c| {
                    format!(
                        "{} · {} · {} ({id})",
                        c.session_label(),
                        c.tab_title_text(),
                        c.block.agent.as_deref().unwrap_or(&c.block.program_name)
                    )
                })
                .unwrap_or_else(|| id.to_string()),
            None => crate::i18n::l("External CLI without a terminal"),
        };
        if card::render(&t).to_string().len() > crate::card20::MAX_ENCODED_CARD_BYTES - 512 {
            return Err(policy::too_large());
        }
        self.sweep_user_sends();
        {
            let _change = self.config_update.lock();
            if generation != state.generation() {
                return Err(denied("not_authorized", "Authorization changed. Run preflight again."));
            }
            self.check_source(t.origin.as_deref())?;
            self.check_source(block)?;
            policy::target(&self.get_config(), &t.target)?;
            if args["dry_run"] == true {
                state.tickets.lock().check_limit(t.created)?;
                return Ok(
                    json!({"status":"dry_run","provider":t.provider_id,"would_send":true,"actor_open_id":t.actor,"actor_name":t.name,
                    "msg_type":t.payload.msg_type,"preview":t.payload.preview,"payload_bytes":t.payload.frozen_content_json.len(),
                    "payload_sha256":t.payload.payload_sha256,"target":t.target,"warnings":t.target.warnings()}));
            }
            state.tickets.lock().reserve(t.clone())?;
        }
        self.start_sweeper();
        let posted = tokio::time::timeout(Duration::from_secs(17), self.channel().request(&cfg, &t)).await;
        let mut book = state.tickets.lock();
        let Some(row) = book.rows.get_mut(&t.id) else {
            return Err(bad("Request expired."));
        };
        if let Ok(Ok(id)) = posted {
            row.card_id = Some(id);
            if row.phase != Phase::Pending {
                self.patch_send_cards(&cfg, vec![row.clone()]);
            }
            Ok(row.report())
        } else {
            if row.phase == Phase::Pending {
                row.transition(Phase::Failed, self.user_oauth.now());
            }
            Err(failure(
                "internal_error",
                "confirmation_failed",
                "The confirmation card could not be delivered. No personal message was sent.",
            ))
        }
    }

    pub(super) async fn user_send_cli(self: &Arc<Self>, args: &Value, block: Option<&str>) -> Result<Value, CliFailure> {
        let action = args["action"].as_str().unwrap_or_default();
        // A distinct control action prevents older servers from posting as the bot.
        if action == "send" {
            return self.request_user_send(args, block).await;
        }
        self.sweep_user_sends();
        if action.starts_with("auth_") || action == "targets" {
            if matches!(action, "auth_login" | "auth_import") {
                self.check_source(block)?;
                let origin = args["origin_block"].as_str().map(str::trim).map(super::proactive::normalize_block_id);
                self.check_source(origin.as_deref())?;
            }
            return self.provider_action(action, args, block).await;
        }
        let cfg = self.get_config();
        let mut book = self.send_as_user.tickets.lock();
        if action == "ls" {
            let mut rows: Vec<_> = book.rows.values().filter(|t| t.matches(&cfg)).collect();
            rows.sort_by_key(|t| std::cmp::Reverse(t.created));
            return Ok(json!({"tickets":rows.iter().map(|t| t.report()).collect::<Vec<_>>()}));
        }
        if !matches!(action, "status" | "cancel") {
            return Err(bad("Use user-send status|ls|cancel|auth."));
        }
        let id = args["ticket_id"].as_str().unwrap_or_default();
        let t = book.rows.get_mut(id).filter(|t| t.matches(&cfg)).ok_or_else(|| {
            failure("not_found", "ticket_not_found", "Confirmation not found or no longer available.")
        })?;
        if action == "cancel" {
            if t.phase != Phase::Pending {
                return Err(failure("conflict", "already_processed", "Only pending messages can be cancelled."));
            }
            t.transition(Phase::Cancelled, self.user_oauth.now());
            self.patch_send_cards(&cfg, vec![t.clone()]);
        }
        Ok(t.report())
    }

    pub(crate) fn handle_user_send_action(self: &Arc<Self>, action: &FeishuInboundCardAction) -> Value {
        let refuse =
            || crate::toast("warning", &crate::i18n::l("This confirmation is invalid, expired or already handled."));
        if action.value_map.get("op").is_some_and(|op| op == "send_as_user_login_cancel") {
            return self.handle_qr_cancel(action).unwrap_or_else(refuse);
        }
        let Some(id) = action.value_map.get("ticket_id") else {
            return refuse();
        };
        let (cfg, ticket) = {
            let _change = self.config_update.lock();
            let cfg = self.get_config();
            if !self.is_owner_operator(&action.operator_open_id) {
                return refuse();
            }
            let mut book = self.send_as_user.tickets.lock();
            let Some(t) = book.rows.get_mut(id) else { return refuse() };
            if t.generation != self.send_as_user.generation() || !t.decide(&cfg, action, self.user_oauth.now()) {
                return refuse();
            }
            if t.phase == Phase::Sending
                && (self.check_source(t.origin.as_deref()).is_err()
                    || self.check_source(t.block.as_deref()).is_err()
                    || policy::target(&cfg, &t.target).is_err())
            {
                t.transition(Phase::Cancelled, self.user_oauth.now());
            }
            (cfg, t.clone())
        };
        let data = card::render(&ticket);
        if ticket.phase == Phase::Sending {
            let svc = Arc::clone(self);
            tokio::spawn(async move {
                svc.execute_user_send(cfg, ticket).await;
            });
        }
        json!({"toast":{"type":"info","content":data["header"]["title"]["content"]},"card":{"type":"raw","data":data}})
    }
}
