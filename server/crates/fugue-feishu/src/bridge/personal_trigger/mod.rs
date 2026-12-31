//! Owner-only, reply-scoped Feishu conversations. No bot topic is created for these panes.
mod ledger;
mod prompt;
mod reclaim;
mod reply;
mod supervisor;
#[cfg(test)]
mod tests;
mod watcher;

use super::send_as_user::resolve::valid_numeric_id as numeric;
use super::{proactive::CliFailure, settings::BridgeSettings, sync};
use crate::{i18n::l, private_file::write_private_file, FeishuService};
use fugue_plugins::RpcError;
use ledger::{Ledger, Status, TriggerRun, TriggerTurn};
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
pub(super) use supervisor::supported;

pub(crate) struct PersonalTriggerState {
    ledger: Mutex<Ledger>,
    managed_blocks: RwLock<HashSet<String>>,
    workspace: Arc<tokio::sync::Mutex<()>>,
    supervisors: Mutex<Vec<tokio::task::JoinHandle<()>>>,
    listener: Mutex<Option<supervisor::Listener>>,
    serial: Arc<tokio::sync::Mutex<()>>,
    watcher: Mutex<Option<tokio::task::JoinHandle<()>>>,
    pub(crate) reclaim: Arc<tokio::sync::Notify>,
    revision: AtomicU64,
    shutting_down: std::sync::atomic::AtomicBool,
}

impl PersonalTriggerState {
    pub(crate) fn new(dir: &Path) -> Self {
        let ledger = Ledger::load(dir);
        Self {
            managed_blocks: RwLock::new(ledger.managed_blocks.keys().cloned().collect()),
            ledger: Mutex::new(ledger),
            workspace: Default::default(),
            listener: Default::default(),
            supervisors: Default::default(),
            serial: Default::default(),
            watcher: Default::default(),
            reclaim: Default::default(),
            revision: AtomicU64::new(0),
            shutting_down: Default::default(),
        }
    }
    fn bump(&self) {
        self.revision.fetch_add(1, Ordering::AcqRel);
    }
    pub(crate) fn revision(&self) -> u64 {
        self.revision.load(Ordering::Acquire)
    }
}

impl Drop for PersonalTriggerState {
    fn drop(&mut self) {
        if let Some(l) = self.listener.get_mut().take() {
            l.supervisor.stop(true);
        }
        if let Some(task) = self.watcher.get_mut().take() {
            task.abort();
        }
    }
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}
fn field<'a>(v: &'a Value, key: &str) -> &'a str {
    v[key].as_str().unwrap_or_default()
}

fn state_matches(state: &PersonalTriggerState, account: &str) -> bool {
    state.listener.lock().as_ref().is_some_and(|l| l.account == account)
}

fn permitted(s: &BridgeSettings, m: &Value) -> bool {
    let matches = |id: &String| m["chat_id"] == *id || m["open_chat_id"] == *id;
    let listed = s.personal_trigger_allowed_chats.iter().any(matches);
    !s.personal_trigger_blocked_chats.iter().any(matches)
        && (listed || s.personal_trigger_allowed_chats.is_empty())
        && (listed || s.personal_trigger_allow_external || m["external"] == false)
        && !["isCrypto", "is_crypto", "is_encrypted", "isEncrypted"].iter().any(|k| m[k] == true)
        && m["supportView"] != 4
        && m["support_view"] != 4
        && m["cryptoChatInfo"].is_null()
        && m["crypto_chat_info"].is_null()
}

fn accepts(s: &BridgeSettings, params: &Value, account: &str, stop: bool, now: i64) -> bool {
    let m = &params["message"];
    let prefixes = if stop { &s.personal_trigger_stop_prefixes } else { &s.personal_trigger_prefixes };
    let prefix = field(m, "matched_prefix");
    let valid_prefix = prefixes.iter().any(|p| p.eq_ignore_ascii_case(prefix))
        && m.get("text").and_then(Value::as_str).is_none_or(|raw| {
            let text = raw.trim_start();
            text.get(..prefix.len()).is_some_and(|s| s.eq_ignore_ascii_case(prefix))
                && text[prefix.len()..].chars().next().is_none_or(|c| matches!(c, ' ' | '\t' | '\n' | ':' | '：'))
        });
    let text = field(m, "request_text");
    let last = text.trim_end().lines().last().unwrap_or_default().trim_start_matches(['>', ' ', '\t']);
    let tagged = last.ends_with(&reply::footer(s))
        || ["🤖 AI 代答", "🤖 Sent by AI", "🤖 AI reply"]
            .iter()
            .any(|tag| last.starts_with(tag) || last.ends_with(tag));
    s.personal_trigger_enabled
        && numeric(account)
        && params["account_id"] == account
        && m["sender_id"] == account
        && valid_prefix
        && !tagged
        && permitted(s, m)
        && numeric(field(m, "message_id"))
        && numeric(field(m, "chat_id"))
        && m["create_time_ms"].as_i64().is_some_and(|at| (now - 600_000..=now + 5000).contains(&at))
        && m["is_removed"] != true
        && m["is_bot"] != true
        && m["is_visible"] != false
        && m.get("from_type").is_none_or(|t| *t == 1)
}

// Reconstruct the frozen reference from validated fields only. An extension cannot
// smuggle a second destination into a later reply.
fn reference(p: &Value) -> Option<Value> {
    let m = &p["message"];
    let r = &p["provider_reply_ref"];
    if r["kind"] != "reply"
        || r["message_id"] != m["message_id"]
        || r["chat_id"] != m["chat_id"]
        || !m["is_thread_chat"].is_boolean()
        || r["is_thread_chat"] != m["is_thread_chat"]
    {
        return None;
    }
    for key in ["root_id", "thread_id"] {
        let id = field(m, key);
        if id != field(r, key) || !id.is_empty() && !numeric(id) {
            return None;
        }
    }
    Some(json!({"kind":"reply","message_id":m["message_id"],"chat_id":m["chat_id"],
        "is_thread_chat":m["is_thread_chat"],"root_id":field(m,"root_id"),"thread_id":field(m,"thread_id")}))
}

impl FeishuService {
    pub(crate) fn is_personal_trigger_block(&self, block: &str) -> bool {
        self.personal_trigger.managed_blocks.read().contains(block)
    }

    /// Called before the server publishes a newly spawned terminal.
    pub fn register_trigger_pane(&self, block: &str) {
        self.personal_trigger.managed_blocks.write().insert(block.to_owned());
    }

    // The compact stop envelope does not always include chat metadata. It can
    // only address a previously authorized run. Re-check the chat with the same
    // account before accepting an envelope without an external flag.
    async fn resolve_stop(self: Arc<Self>, mut params: Value) {
        let s = BridgeSettings::from_config(&self.get_config());
        let run = {
            let book = self.personal_trigger.ledger.lock();
            let Some(i) = book.locate(&s.send_as_user_provider, &params) else { return };
            book.runs[i].clone()
        };
        let m = &params["message"];
        if m["sender_id"] != run.account_id || reference(&params).is_none() || !numeric(field(m, "message_id")) {
            return;
        }
        let request = json!({"chat_id":run.chat_id,"message_id":m["message_id"],"root_id":m["root_id"],
            "parent_id":m["parent_id"],"thread_id":m["thread_id"],"is_thread_chat":m["is_thread_chat"],
            "limit":0,"max_chars":20000,"quoted_only":true});
        let Ok(context) = self.trigger_call(&run, "fetch_context", request, 10).await else { return };
        let chat = &context["chat"];
        if chat["chat_id"] != run.chat_id || !permitted(&s, chat) {
            return;
        }
        params["message"]["external"] = chat["external"].clone();
        if !field(chat, "open_chat_id").is_empty() {
            params["message"]["open_chat_id"] = chat["open_chat_id"].clone();
        }
        // A new turn may have started while the request was in flight.
        self.accept_trigger(&params, true, run.current().map(|t| t.trigger_id.as_str()));
    }

    fn inbound_trigger(self: &Arc<Self>, params: &Value, stop: bool) {
        if stop && params["message"].get("external").is_none_or(Value::is_null) {
            tokio::spawn(self.clone().resolve_stop(params.clone()));
        } else {
            self.accept_trigger(params, stop, None);
        }
    }

    fn accept_trigger(self: &Arc<Self>, params: &Value, stop: bool, expected: Option<&str>) {
        let cfg = self.get_config();
        let s = BridgeSettings::from_config(&cfg);
        let now = now_ms();
        let Some(account) = self.send_as_user.account.lock().clone() else { return };
        if !state_matches(&self.personal_trigger, &account) {
            return;
        }
        if !cfg.enabled || params["domain"] != json!(cfg.domain) || !accepts(&s, params, &account, stop, now) {
            return;
        }
        let Some(target) = reference(params) else { return };
        let m = &params["message"];
        let state = &self.personal_trigger;
        let mut book = state.ledger.lock();
        book.prune(now);
        let msg = field(m, "message_id");
        if book.seen_trigger_message_ids.contains_key(msg) || book.sent_reply_ids.contains_key(msg) {
            return;
        }
        let index = book.locate(&s.send_as_user_provider, params);
        // A close already committed to removing this particular tab. Wait for
        // that close, then resolve the message afresh, including policy and dedup.
        if let Some(i) = index {
            let gate = book.runs[i].closing.clone();
            if gate.try_lock().is_err() {
                let (svc, request, expected) = (self.clone(), params.clone(), expected.map(str::to_owned));
                tokio::spawn(async move {
                    drop(gate.lock().await);
                    svc.accept_trigger(&request, stop, expected.as_deref());
                });
                return;
            }
        }
        let mut turn = TriggerTurn::new(m, target, now);
        let svc = self.clone();
        if stop {
            let Some(i) = index else { return };
            let run = &mut book.runs[i];
            let Some(active) = run.turns.last_mut() else { return };
            if expected.is_some_and(|id| id != active.trigger_id) {
                return;
            }
            let previous = active.status;
            if active.active() {
                active.status = Status::Stopped;
                // The live delivery mutex still protects any in-flight chunks.
                active.delivery_pending = false;
                active.updated_at_ms = now;
                if let Some(task) = active.preparing.take() {
                    task.abort();
                }
            }
            if matches!(previous, Status::Preparing | Status::Running) {
                self.finish_trigger_tab(run);
            }
            run.stopping += 1;
            let run = run.clone();
            book.seen_trigger_message_ids.insert(msg.into(), now);
            let save = book.snapshot();
            state.bump();
            drop(book);
            tokio::spawn(async move {
                let _ = save.commit().await;
                svc.stop_turn(run, turn, previous).await;
            });
            return;
        }
        let chat = field(m, "chat_id");
        if book.rate_limited(chat, now) {
            return;
        }
        let live = index.and_then(|i| {
            let block = &book.runs[i].block_id;
            (!block.is_empty()).then(|| self.bridge.get_block(block)).flatten()
        });
        let reuse = live.as_ref().filter(|b| sync::block_runs_agent(b));
        let root = field(m, "root_id");
        // Retain one conversation record after a close. In particular a private
        // chat may identify it solely by the parent of any earlier reply.
        let i = index.filter(|_| live.is_none() || reuse.is_some()).unwrap_or_else(|| {
            let mut anchor = if root.is_empty() { msg } else { root }.to_owned();
            let mut thread = field(m, "thread_id").to_owned();
            let mut sent_reply_ids = Vec::new();
            if let Some(prev) = index {
                // Keep the old shell for cleanup, but route even a parent-only
                // quote of an earlier reply to the replacement conversation.
                let old = &mut book.runs[prev];
                if root.is_empty() {
                    anchor = old.anchor_root_id.clone();
                }
                if thread.is_empty() {
                    thread = old.thread_id.clone();
                }
                sent_reply_ids = std::mem::take(&mut old.sent_reply_ids);
            }
            book.runs.push(TriggerRun {
                run_id: uuid::Uuid::new_v4().to_string(),
                domain: field(params, "domain").into(),
                provider_id: s.send_as_user_provider.clone(),
                account_id: account,
                chat_id: chat.into(),
                open_chat_id: field(m, "open_chat_id").into(),
                chat_type: field(m, "chat_type").into(),
                is_thread_chat: m["is_thread_chat"] == true,
                anchor_root_id: anchor,
                thread_id: thread,
                sent_reply_ids,
                ..Default::default()
            });
            book.runs.len() - 1
        });
        if live.is_none() && !book.runs[i].block_id.is_empty() {
            let old = std::mem::take(&mut book.runs[i].block_id);
            book.managed_blocks.remove(&old);
            state.managed_blocks.write().remove(&old);
        }
        let run = &mut book.runs[i];
        run.external = m["external"].as_bool();
        if !field(m, "open_chat_id").is_empty() {
            run.open_chat_id = field(m, "open_chat_id").into();
        }
        let follow_up = reuse.is_some();
        if let Some(block) = reuse {
            turn.baseline_own_turn = sync::own_turn(block);
            self.observe_trigger_owner(run, block);
        } else {
            run.session_token_sha256.clear();
            run.window_id.clear();
            run.session_id.clear();
            run.taken_over = false;
        }
        run.idle_since_ms = None;
        run.finished_own_turn = None;
        run.awaiting_idle = true;
        let parent = field(m, "parent_id");
        let fetch = !follow_up
            || !parent.is_empty() && !run.contains(parent)
            || run.open_chat_id.is_empty() && s.personal_trigger_blocked_chats.iter().any(|id| id.starts_with("oc_"));
        // A top-level message can initially name itself as its thread. Learn
        // the assigned ID when the first follow-up confirms the same root.
        let thread = field(m, "thread_id");
        if turn.source_in_thread
            && !thread.is_empty()
            && (run.thread_id.is_empty() || (root == run.anchor_root_id && run.thread_id == run.anchor_root_id))
        {
            run.thread_id = thread.into();
        }
        // Only the latest instruction may deliver an answer for this terminal.
        if let Some(old) = run.turns.last_mut().filter(|t| t.active()) {
            old.status = Status::Stopped;
            old.delivery_pending = false;
            if let Some(task) = old.preparing.take() {
                task.abort();
            }
            self.reactions(run.clone(), false);
        }
        let id = turn.trigger_id.clone();
        let message = m.clone();
        let (ready, wait) = tokio::sync::oneshot::channel::<ledger::Save>();
        turn.preparing = Some(
            tokio::spawn(async move {
                let Ok(save) = wait.await else { return };
                if save.commit().await.is_err() {
                    tracing::warn!("Could not persist personal trigger reservation");
                    let mut book = svc.personal_trigger.ledger.lock();
                    if let Some(r) = book.find_mut(&id) {
                        r.fail_current();
                    }
                    svc.personal_trigger.reclaim.notify_one();
                    return;
                }
                if svc.prepare(&id, message, follow_up, fetch).await.is_err() {
                    svc.trigger_failure(&id).await;
                }
            })
            .abort_handle(),
        );
        run.turns.push(turn);
        book.seen_trigger_message_ids.insert(msg.into(), now);
        book.prune(now);
        state.bump();
        let _ = ready.send(book.snapshot());
    }

    async fn prepare(self: &Arc<Self>, id: &str, m: Value, follow_up: bool, fetch: bool) -> anyhow::Result<()> {
        let state = &self.personal_trigger;
        let mut run = state.ledger.lock().find(id).cloned().ok_or_else(|| anyhow::anyhow!("Expired"))?;
        let s = BridgeSettings::from_config(&self.get_config());
        let msg = field(&m, "message_id").to_owned();
        let svc = self.clone();
        let copy = run.clone();
        tokio::spawn(async move {
            svc.react(&copy, &msg, "OnIt", "add").await;
            let ended = svc
                .personal_trigger
                .ledger
                .lock()
                .find(&copy.current().unwrap().trigger_id)
                .and_then(TriggerRun::current)
                .is_none_or(|t| !t.active());
            if ended {
                svc.react(&copy, &msg, "OnIt", "delete").await;
            }
        });
        let mut verified = m.clone();
        let mut context = Value::Null;
        if fetch {
            let mut args =
                json!({"limit":s.personal_trigger_context_messages.min(50),"max_chars":20000,"quoted_only":follow_up});
            for key in [
                "chat_id",
                "message_id",
                "root_id",
                "parent_id",
                "thread_id",
                "position",
                "thread_position",
                "is_thread_chat",
            ] {
                if !m[key].is_null() {
                    args[key] = m[key].clone();
                }
            }
            context = match self.trigger_call(&run, "fetch_context", args, 10).await {
                Ok(data) if data.is_object() => data,
                Err(RpcError::Remote { code, .. }) if code == "context_too_large" => {
                    let text = l("The conversation is too long. Shorten the request or quote a shorter message.");
                    if self.deliver(id, reply::Kind::Failure, &text, "", false, None).await.is_err() {
                        self.cancel_preparation(&run);
                    }
                    return Ok(());
                }
                Err(RpcError::Remote { code, .. })
                    if matches!(
                        code.as_str(),
                        "encrypted_chat_unsupported" | "target_unavailable" | "not_authorized"
                    ) =>
                {
                    self.cancel_preparation(&run);
                    return Ok(());
                }
                _ => {
                    // Incomplete context may conceal a policy refusal. Never log the provider's message.
                    tracing::warn!("Could not verify personal trigger context");
                    self.cancel_preparation(&run);
                    return Ok(());
                }
            };
            if let Some(chat) = context["chat"].as_object() {
                for (key, v) in chat {
                    if !v.is_null() || key == "external" {
                        verified[key] = v.clone();
                    }
                }
                if verified["chat_id"] != run.chat_id
                    || !permitted(&s, &verified)
                    || !run.open_chat_id.is_empty() && field(&verified, "open_chat_id") != run.open_chat_id
                {
                    self.cancel_preparation(&run);
                    return Ok(());
                }
                run.external = verified["external"].as_bool();
                if !field(&verified, "open_chat_id").is_empty() {
                    run.open_chat_id = field(&verified, "open_chat_id").into();
                }
            }
        }
        // A chat ID or its external status may only be known after the RPC.
        // Apply any policy changes made in the meantime to that same evidence.
        let latest = BridgeSettings::from_config(&self.get_config());
        if !permitted(&latest, &verified)
            || run.open_chat_id.is_empty()
                && latest.personal_trigger_blocked_chats.iter().any(|id| id.starts_with("oc_"))
        {
            self.cancel_preparation(&run);
            return Ok(());
        }
        let prompt = prompt::build(&m, id, &context, follow_up);
        if follow_up {
            let block = self
                .bridge
                .get_block(&run.block_id)
                .filter(sync::block_runs_agent)
                .ok_or_else(|| anyhow::anyhow!("Pane ended"))?;
            let baseline = sync::own_turn(&block);
            let count = tokio::task::spawn_blocking(move || {
                crate::dual_track::extract_structured_transcript(&block, "").turns.len()
            })
            .await?;
            let (svc, id) = (self.clone(), id.to_owned());
            let bridge = self.bridge.clone();
            tokio::task::spawn_blocking(move || -> anyhow::Result<()> {
                svc.mark_running(&id, &run, baseline, count)?;
                if !svc
                    .personal_trigger
                    .ledger
                    .lock()
                    .find(&id)
                    .and_then(TriggerRun::current)
                    .is_some_and(|t| t.status == Status::Running)
                {
                    return Ok(());
                }
                let block = bridge
                    .get_block(&run.block_id)
                    .filter(sync::block_runs_agent)
                    .ok_or_else(|| anyhow::anyhow!("Pane ended"))?;
                crate::agent_input::with_trigger_input(&run.block_id, || {
                    if bridge.app_server_thread(&run.block_id).is_some() {
                        bridge.app_server_prompt(&run.block_id, &prompt)?;
                    } else {
                        crate::agent_input::deliver_prompt(bridge.as_ref(), &block, &prompt)?;
                    }
                    Ok(())
                })
            })
            .await??;
        } else {
            let workspace = state.workspace.clone().lock_owned().await;
            let svc = self.clone();
            let id = id.to_owned();
            // A registered command can take time to probe. A stop may win while
            // launch_agent is running, even after the outer task is cancelled.
            tokio::task::spawn_blocking(move || -> anyhow::Result<()> {
                let _workspace = workspace;
                anyhow::ensure!(svc.trigger_host(&run).is_some(), "Authorization changed");
                if !svc.personal_trigger.ledger.lock().turn_mut(&id).is_some_and(|t| t.status == Status::Preparing) {
                    return Ok(());
                }
                let token = uuid::Uuid::new_v4().simple().to_string();
                let launched = svc.launch_trigger(&s, &m, &id, &token, &prompt)?;
                let mut new_run = run;
                new_run.block_id = field(&launched, "block_id").into();
                new_run.session_id = field(&launched, "session_id").into();
                new_run.window_id = field(&launched, "window_id").into();
                new_run.session_token_sha256 = ledger::digest(&token);
                svc.register_trigger_pane(&new_run.block_id);
                if svc.mark_running(&id, &new_run, 0, 0).is_err() {
                    let _ = svc.bridge.close_block(&new_run.block_id);
                    svc.personal_trigger.managed_blocks.write().remove(&new_run.block_id);
                }
                Ok(())
            })
            .await??;
        }
        Ok(())
    }

    fn cancel_preparation(self: &Arc<Self>, run: &TriggerRun) {
        let mut book = self.personal_trigger.ledger.lock();
        if let Some(r) = book
            .find_mut(&run.current().unwrap().trigger_id)
            .filter(|r| r.current().unwrap().status == Status::Preparing)
        {
            r.fail_current();
            let save = book.snapshot();
            drop(book);
            tokio::task::spawn_blocking(move || save.write());
            self.personal_trigger.bump();
            self.reactions(run.clone(), false);
            self.personal_trigger.reclaim.notify_one();
        }
    }

    fn mark_running(&self, id: &str, run: &TriggerRun, baseline: u64, count: usize) -> anyhow::Result<()> {
        anyhow::ensure!(self.trigger_host(run).is_some(), "Trigger disabled");
        let mut book = self.personal_trigger.ledger.lock();
        let r = book.find_mut(id).ok_or_else(|| anyhow::anyhow!("Expired"))?;
        let t = r.turns.last_mut().unwrap();
        anyhow::ensure!(t.status == Status::Preparing, "Stopped");
        r.external = run.external;
        r.open_chat_id = run.open_chat_id.clone();
        r.block_id = run.block_id.clone();
        r.session_id = run.session_id.clone();
        r.window_id = run.window_id.clone();
        r.session_token_sha256 = run.session_token_sha256.clone();
        t.status = Status::Running;
        t.preparing = None;
        t.updated_at_ms = now_ms();
        t.baseline_own_turn = baseline;
        t.baseline_transcript_turns = count;
        book.managed_blocks.insert(run.block_id.clone(), now_ms());
        let save = book.snapshot();
        drop(book);
        if let Err(err) = save.write() {
            if let Some(r) = self.personal_trigger.ledger.lock().find_mut(id) {
                r.fail_current();
            }
            self.personal_trigger.reclaim.notify_one();
            return Err(err);
        }
        Ok(())
    }

    fn launch_trigger(
        &self,
        s: &BridgeSettings,
        m: &Value,
        id: &str,
        token: &str,
        prompt: &str,
    ) -> anyhow::Result<Value> {
        use crate::schedule::{precondition::default_home_directory, service::expand_user_path, types::LauncherAgent};
        let name = if s.personal_trigger_workspace.trim().is_empty() {
            l("Feishu Trigger")
        } else {
            s.personal_trigger_workspace.trim().into()
        };
        let path = self.state_dir.join("feishu-personal-trigger-workspace.json");
        let saved =
            std::fs::read(&path).ok().and_then(|v| serde_json::from_slice::<Value>(&v).ok()).unwrap_or_default();
        let sessions = self.bridge.list_sessions();
        let existing = sessions
            .iter()
            .find(|x| saved["label"] == name && saved["dedicated_session_id"] == x.session_id)
            .or_else(|| sessions.iter().find(|x| x.label == name));
        let agent = if s.personal_trigger_launcher.is_empty() {
            &s.default_launcher_agent
        } else {
            &s.personal_trigger_launcher
        };
        let cwd = expand_user_path(
            if s.personal_trigger_cwd.is_empty() { "~" } else { &s.personal_trigger_cwd },
            &default_home_directory(),
        );
        let label =
            format!("💬 {} · {}", field(m, "chat_name").chars().take(15).collect::<String>(), field(m, "request_text"))
                .chars()
                .filter(|c| !c.is_control())
                .take(40)
                .collect::<String>();
        let mut params = json!({"focus":false,"feishu_route":"none","prompt":prompt,"label":label,"cwd":cwd,"require_cwd":true,
            "env":{"FUGUE_TRIGGER_ID":id,"FUGUE_TRIGGER_SESSION_TOKEN":token},"permission_mode":"default"});
        if let Some(cmd) = agent.strip_prefix("cmd:") {
            params["command_id"] = json!(cmd);
        } else {
            params["agent"] =
                json!(LauncherAgent::parse(agent).ok_or_else(|| anyhow::anyhow!("Invalid agent"))?.launch_id());
        }
        for (k, v) in [
            ("model", &s.personal_trigger_model),
            ("effort", &s.personal_trigger_effort),
            ("permission_mode", &s.personal_trigger_permission_mode),
        ] {
            if !v.is_empty() {
                params[k] = json!(v);
            }
        }
        if let Some(x) = existing {
            params["target"] = json!({"kind":"new_window","session_id":x.session_id});
        } else {
            params["target"] = json!("new_session");
            params["session_label"] = json!(name);
        }
        let result = self.bridge.launch_agent(&params)?;
        anyhow::ensure!(!field(&result, "block_id").is_empty(), "No terminal");
        let ws = json!({"dedicated_session_id":result["session_id"],"label":name});
        if write_private_file(&path, &serde_json::to_vec(&ws)?).is_err() {
            tracing::warn!("Could not remember personal trigger workspace");
        }
        Ok(result)
    }
}
