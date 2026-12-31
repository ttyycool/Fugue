use super::*;
use crate::bridge::settings::ProviderSelection;
use fugue_plugins::{
    manifest::Lifecycle, PluginManifest, ResidentState, ResidentSupervisor, RpcError, StdioJsonRpcHost,
};

const POINT: &str = "feishu.personal_trigger";
const CONTRACT: &str = "feishu.personal_trigger.v1";

pub(in crate::bridge) fn supported(m: &PluginManifest) -> bool {
    m.compatible()
        && m.protocol_version == 2
        && m.runtime.lifecycle == Lifecycle::Resident
        && m.contributes.get(POINT).is_some_and(|v| v["contract"] == CONTRACT)
}

pub(super) struct Listener {
    pub host: Arc<StdioJsonRpcHost>,
    pub(super) supervisor: Arc<ResidentSupervisor>,
    pub account: String,
    state: &'static str,
    error: Option<&'static str>,
    options: Value,
}

fn options(s: &BridgeSettings, domain: &fugue_protocol::FeishuDomain) -> Value {
    json!({"domain":domain,"prefixes":s.personal_trigger_prefixes,"stop_prefixes":s.personal_trigger_stop_prefixes,
        "reply_footer":reply::footer(s),"context_messages":s.personal_trigger_context_messages.min(50)})
}

async fn rpc(host: &StdioJsonRpcHost, method: &str, params: Value, seconds: u64) -> Result<Value, RpcError> {
    let (value, _) = host
        .call(&format!("personal_trigger.{method}"), params, Duration::from_secs(seconds), |init| {
            init["capabilities"][POINT]["contract"] == CONTRACT
        })
        .await?;
    // Some providers report these failures in a result instead of a JSON-RPC error.
    // Delivery receipts and status snapshots have their own error fields.
    if matches!(method, "start" | "fetch_context") {
        let code = field(&value, "error_code");
        if !code.is_empty() {
            return Err(RpcError::Remote { code: code.into(), message: String::new() });
        }
    }
    Ok(value)
}

fn status_error(code: &str) -> Option<&'static str> {
    match code {
        "app_key_unavailable" => Some("app_key_unavailable"),
        "device_id_missing" => Some("device_id_missing"),
        "not_authorized" => Some("not_authorized"),
        "" => None,
        _ => Some("provider_error"),
    }
}

impl FeishuService {
    pub fn personal_trigger_revision(&self) -> u64 {
        self.personal_trigger.revision()
    }

    pub(in crate::bridge) fn personal_trigger_status(&self) -> Value {
        let cfg = self.get_config();
        let s = BridgeSettings::from_config(&cfg);
        let provider = &s.send_as_user_provider;
        let supported = self.user_send_providers()["providers"]
            .as_array()
            .is_some_and(|rows| rows.iter().any(|r| r["id"] == *provider && r["supports_personal_trigger"] == true));
        let state = &self.personal_trigger;
        let (status, account, error) = state
            .listener
            .lock()
            .as_ref()
            .map(|l| (l.state, l.account.clone(), l.error))
            .unwrap_or(("stopped", String::new(), None));
        let ledger = state.ledger.lock();
        let active =
            ledger.runs.iter().filter(|r| r.valid(now_ms()) && r.current().is_some_and(TriggerTurn::active)).count();
        let last = ledger.runs.iter().filter_map(|r| r.current().map(|t| t.created_at_ms)).max();
        json!({"enabled":s.personal_trigger_enabled, "supported":supported,"state":status,
            "provider_id":provider,"account_id":account,"error_code":error,"detail":error,
            "active_runs":active,"last_trigger_at":last})
    }

    pub(in crate::bridge) fn stop_personal_trigger(&self, retire: bool) -> bool {
        let state = &self.personal_trigger;
        if let Some(task) = state.watcher.lock().take() {
            task.abort();
        }
        if let Some(l) = state.listener.lock().take() {
            l.supervisor.stop(retire);
            state.bump();
            true
        } else {
            false
        }
    }

    pub(in crate::bridge) fn trigger_login(self: &Arc<Self>) {
        if let Some(l) = self.personal_trigger.listener.lock().as_ref() {
            if l.account.is_empty() || l.state == "not_authorized" {
                l.supervisor.login();
            }
            return;
        }
        if let Ok(rt) = tokio::runtime::Handle::try_current() {
            let svc = Arc::downgrade(self);
            rt.spawn(async move {
                if let Some(svc) = svc.upgrade() {
                    svc.reconcile_personal_trigger();
                }
            });
        }
    }

    pub(crate) fn shutdown_personal_trigger(&self) {
        let _guard = self.config_update.lock();
        let state = &self.personal_trigger;
        state.shutting_down.store(true, Ordering::Release);
        if let Some(watcher) = state.watcher.lock().take() {
            watcher.abort();
        }
        self.stop_user_send();
    }

    pub async fn wait_for_trigger_shutdown(&self) {
        let tasks = std::mem::take(&mut *self.personal_trigger.supervisors.lock());
        for task in tasks {
            let _ = task.await;
        }
    }

    pub fn reconcile_personal_trigger(self: &Arc<Self>) {
        let _guard = self.config_update.lock();
        if self.personal_trigger.shutting_down.load(Ordering::Acquire) {
            return;
        }
        let cfg = self.get_config();
        let s = BridgeSettings::from_config(&cfg);
        if !cfg.enabled
            || !s.personal_trigger_enabled
            || cfg
                .bridge
                .clone()
                .is_some_and(|mut raw| super::super::settings::validate_personal_trigger(&mut raw).is_err())
        {
            self.stop_personal_trigger(false);
            return;
        }
        // Reclaim terminals even while the provider is unavailable after a restart.
        self.start_trigger_watcher();
        let ProviderSelection::ExternalPlugin(id) = s.normalized_send_as_user_provider() else { return };
        let Ok(host) = self.plugin_host(&cfg, &id) else { return };
        if !supported(host.manifest()) {
            return;
        }
        let state = &self.personal_trigger;
        let params = options(&s, &cfg.domain);
        let mut current = state.listener.lock();
        if let Some(l) = current.as_mut() {
            if l.options != params && l.state == "not_authorized" {
                l.options = params;
                return;
            }
            if l.options != params {
                l.options = params.clone();
                let supervisor = l.supervisor.clone();
                tokio::spawn(async move {
                    match rpc(&host, "configure", params, 5).await {
                        Ok(v) if v["updated"] == true => {}
                        Err(RpcError::Remote { code, .. }) if code == "not_authorized" => supervisor.unauthorized(),
                        _ => supervisor.login(),
                    }
                });
            }
            return;
        }
        let sup = Arc::new(ResidentSupervisor::new(host.clone()));
        *current = Some(Listener {
            host: host.clone(),
            supervisor: sup.clone(),
            account: String::new(),
            state: "connecting",
            error: None,
            options: params,
        });
        state.bump();
        let serial = state.serial.clone();
        let weak = Arc::downgrade(self);
        let worker = tokio::spawn(async move {
            let _one = serial.lock().await;
            let mut rx = host.notifications();
            let consumer = {
                let weak = weak.clone();
                let sup = sup.clone();
                tokio::spawn(async move {
                    while let Some(frame) = rx.recv().await {
                        let Some(svc) = weak.upgrade() else { break };
                        let params = &frame["params"];
                        if params["domain"] != json!(svc.get_config().domain) {
                            continue;
                        }
                        if frame["method"] == "inbound.status" {
                            svc.trigger_status_event(&sup, params);
                        } else if svc.listener_is(&sup) {
                            svc.inbound_trigger(params, frame["method"] == "inbound.stop");
                        }
                    }
                })
            };
            sup.run(
                || async {
                    let svc = weak.upgrade().ok_or(RpcError::Unavailable)?;
                    svc.start_trigger_listener(&host, &sup).await
                },
                |status| {
                    if let Some(svc) = weak.upgrade() {
                        svc.update_listener(&sup, |l| match status {
                            ResidentState::Starting => {
                                l.state = "connecting";
                                l.error = None;
                            }
                            ResidentState::WaitingForAuth => {
                                l.state = "not_authorized";
                                l.error = Some("not_authorized");
                                l.account.clear();
                            }
                            ResidentState::Backoff { .. } if l.state != "degraded" => l.state = "reconnecting",
                            _ => {}
                        });
                    }
                },
                "personal_trigger.stop",
                json!({"domain":cfg.domain}),
            )
            .await;
            consumer.abort();
        });
        let mut tasks = state.supervisors.lock();
        tasks.retain(|task| !task.is_finished());
        tasks.push(worker);
    }

    fn listener_is(&self, sup: &Arc<ResidentSupervisor>) -> bool {
        self.personal_trigger.listener.lock().as_ref().is_some_and(|l| Arc::ptr_eq(&l.supervisor, sup))
    }

    fn update_listener(&self, sup: &Arc<ResidentSupervisor>, update: impl FnOnce(&mut Listener)) {
        if let Some(l) = self.personal_trigger.listener.lock().as_mut().filter(|l| Arc::ptr_eq(&l.supervisor, sup)) {
            update(l);
            self.personal_trigger.bump();
        }
    }

    async fn start_trigger_listener(
        &self,
        host: &StdioJsonRpcHost,
        sup: &Arc<ResidentSupervisor>,
    ) -> Result<(), RpcError> {
        let mut params = self
            .personal_trigger
            .listener
            .lock()
            .as_ref()
            .filter(|l| Arc::ptr_eq(&l.supervisor, sup))
            .ok_or(RpcError::Unavailable)?
            .options
            .clone();
        let (auth, _) = host
            .call(
                "send_as_user.auth_status",
                json!({"domain":params["domain"],"probe":false}),
                Duration::from_secs(8),
                |v| v["capabilities"]["feishu.send_as_user"].is_object(),
            )
            .await?;
        let account = field(&auth["account"], "account_id");
        let unauthorized = || RpcError::Remote { code: "not_authorized".into(), message: String::new() };
        if auth["authorized"] != true || !numeric(account) {
            return Err(unauthorized());
        }
        {
            let _guard = self.config_update.lock();
            if !self.listener_is(sup) {
                return Err(RpcError::Unavailable);
            }
            let mut known = self.send_as_user.account.lock();
            if known.as_ref().is_some_and(|s| s != account) {
                return Err(unauthorized());
            }
            *known = Some(account.into());
        }
        params["allow_self_mention"] = false.into();
        self.update_listener(sup, |l| l.account = account.into());
        let result = rpc(host, "start", params, 15).await;
        if let Err(RpcError::Remote { code, .. }) = &result {
            if matches!(code.as_str(), "app_key_unavailable" | "device_id_missing") {
                self.update_listener(sup, |l| {
                    l.state = "degraded";
                    l.error = status_error(code);
                });
            }
        }
        let reply = result?;
        if reply["started"] != true || reply["account_id"] != account {
            return Err(RpcError::Protocol);
        }
        if reply["state"] == "connected" {
            self.update_listener(sup, |l| l.state = "connected");
        }
        if let Ok(status) = rpc(host, "status", json!({"domain":self.get_config().domain}), 5).await {
            if status["state"].is_string() {
                self.trigger_status_event(sup, &status);
            }
        }
        Ok(())
    }

    fn trigger_status_event(&self, sup: &Arc<ResidentSupervisor>, p: &Value) {
        let state = match field(p, "state") {
            "connecting" => "connecting",
            "connected" => "connected",
            "reconnecting" => "reconnecting",
            "not_authorized" => "not_authorized",
            "degraded" => "degraded",
            "error" => "error",
            "stopped" => "stopped",
            _ => return,
        };
        self.update_listener(sup, |l| {
            if state != "not_authorized"
                && (l.state == "not_authorized" || !field(p, "account_id").is_empty() && p["account_id"] != l.account)
            {
                return;
            }
            l.state = state;
            l.error = status_error(field(p, "error_code")).or_else(|| status_error(field(p, "last_error_code")));
            if state == "not_authorized" {
                l.account.clear();
                sup.unauthorized();
            }
        });
    }

    pub(super) fn trigger_host(&self, run: &TriggerRun) -> Option<Arc<StdioJsonRpcHost>> {
        let cfg = self.get_config();
        let settings = BridgeSettings::from_config(&cfg);
        if !cfg.enabled
            || !settings.personal_trigger_enabled
            || json!(cfg.domain) != run.domain
            || settings.send_as_user_provider != run.provider_id
            || !permitted(
                &settings,
                &json!({"chat_id":run.chat_id,"open_chat_id":run.open_chat_id,"external":run.external}),
            )
            || !run.valid(now_ms())
            || self.send_as_user.account.lock().as_deref() != Some(&run.account_id)
        {
            return None;
        }
        self.personal_trigger.listener.lock().as_ref().filter(|l| l.account == run.account_id).map(|l| l.host.clone())
    }

    pub(super) async fn trigger_call(
        &self,
        run: &TriggerRun,
        method: &str,
        mut params: Value,
        seconds: u64,
    ) -> Result<Value, RpcError> {
        let host = self.trigger_host(run).ok_or(RpcError::Unavailable)?;
        params["domain"] = json!(run.domain);
        params["expected_account_id"] = json!(run.account_id);
        if method == "reply"
            && run.open_chat_id.is_empty()
            && BridgeSettings::from_config(&self.get_config())
                .personal_trigger_blocked_chats
                .iter()
                .any(|id| id.starts_with("oc_"))
        {
            return Err(RpcError::Unavailable);
        }
        let result = rpc(&host, method, params, seconds).await;
        if matches!(&result, Err(RpcError::Remote { code, .. }) if code == "not_authorized")
            || matches!(&result, Ok(v) if v["error_code"] == "not_authorized")
        {
            if let Some(l) = self.personal_trigger.listener.lock().as_mut().filter(|l| Arc::ptr_eq(&l.host, &host)) {
                l.account.clear();
                l.supervisor.unauthorized();
            }
        }
        result
    }
}
