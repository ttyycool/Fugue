//! Only the selected provider may run. Card consent and policy stay in the host.
use super::*;
use crate::bridge::settings::ProviderSelection;
use crate::redact::redact_secrets;
use executor::Outcome;
use fugue_plugins::{RpcError, StdioJsonRpcHost};
use futures_util::future::BoxFuture;
use resolve::{valid_id, valid_numeric_id, Target};

pub(super) const BUILTIN: &str = "builtin:openapi";
const POINT: &str = "feishu.send_as_user";
type Reply<'a> = BoxFuture<'a, Result<Value, CliFailure>>;

pub(super) fn active_provider_id(cfg: &FeishuConfigDto) -> String {
    let selected = BridgeSettings::from_config(cfg).send_as_user_provider;
    if selected.is_empty() {
        BUILTIN.into()
    } else {
        selected
    }
}

pub(super) struct Identity {
    pub id: Option<String>,
    pub name: Option<String>,
    pub idempotent: bool,
    post: bool,
}

pub(super) struct Capabilities {
    pub name: String,
    pub idempotent: bool,
}

pub(super) trait SendAsUserProvider: Send + Sync {
    fn capabilities(&self) -> Capabilities;
    fn preflight(&self, payload: &policy::Payload) -> Result<Identity, CliFailure>;
    fn resolve_target<'a>(
        &'a self,
        args: &'a Value,
        identity: &'a mut Identity,
    ) -> BoxFuture<'a, Result<Target, CliFailure>>;
    fn deliver<'a>(&'a self, t: &'a Ticket) -> BoxFuture<'a, Outcome>;
    fn auth_status(&self, probe: bool) -> Reply<'_>;
    fn auth_login_begin(&self, force: bool) -> Reply<'_>;
    fn auth_login_poll<'a>(&'a self, _id: &'a str) -> Reply<'a> {
        unsupported()
    }
    fn auth_login_cancel<'a>(&'a self, _id: &'a str) -> Reply<'a> {
        unsupported()
    }
    fn auth_import<'a>(&'a self, _credential: &'a str) -> Reply<'a> {
        unsupported()
    }
    fn auth_refresh(&self) -> Reply<'_>;
    fn auth_revoke(&self) -> Reply<'_>;
    fn list_targets<'a>(&'a self, query: &'a str, limit: usize) -> Reply<'a>;
}

fn unsupported<'a>() -> Reply<'a> {
    Box::pin(async { Err(bad("The selected provider does not support this operation.")) })
}
fn changed() -> CliFailure {
    denied("not_authorized", "Personal authorization changed. Try again.")
}
fn invalid() -> CliFailure {
    failure("internal_error", "internal_error", "Invalid personal delivery provider response.")
}
fn mismatch() -> CliFailure {
    denied("account_mismatch", "The signed-in account changed. Confirm a new request.")
}
fn safe_text(v: &Value) -> Option<String> {
    let s = v.as_str()?;
    let clean: String = redact_secrets(s).chars().filter(|c| !c.is_control()).take(240).collect();
    (!clean.trim().is_empty()).then_some(clean)
}

fn rpc_failure(error: RpcError) -> CliFailure {
    let RpcError::Remote { code, message } = error else {
        return if matches!(error, RpcError::Unsupported) {
            bad("Provider capability unavailable.")
        } else {
            failure("internal_error", "upstream_unavailable", "Personal delivery provider unavailable.")
        };
    };
    // Never expose a raw plugin error, including an echoed import or traceback.
    if let Some(summary) = safe_text(&Value::String(message)) {
        tracing::debug!(characters = summary.chars().count(), "Provider error [redacted]");
    }
    let (class, reason) = match code.as_str() {
        "invalid_request" => ("bad_request", "invalid_request"),
        "unsupported_target_format" => ("bad_request", "unsupported_target_format"),
        "target_unavailable" => ("bad_request", "target_unavailable"),
        "target_unresolvable" => ("not_found", "target_unresolvable"),
        "login_not_found" => ("not_found", "login_not_found"),
        "not_authorized" => ("permission_denied", "not_authorized"),
        "account_mismatch" => return mismatch(),
        "encrypted_chat_unsupported" => ("permission_denied", "encrypted_chat_unsupported"),
        "rate_limited" => ("conflict", "rate_limited"),
        "send_rejected" => ("bad_request", "send_rejected"),
        "send_outcome_unknown" => ("internal_error", "send_outcome_unknown"),
        "upstream_unavailable" => ("internal_error", "upstream_unavailable"),
        _ => ("internal_error", "internal_error"),
    };
    failure(class, reason, &format!("Personal delivery provider: {reason}."))
}

fn identifier(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 128
        && !s.starts_with('-')
        && s.bytes().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
}

fn account(raw: &Value) -> Result<Value, CliFailure> {
    let id = raw["account_id"].as_str().filter(|s| identifier(s)).ok_or_else(invalid)?;
    Ok(json!({"account_id":id,"display_name":safe_text(&raw["display_name"]),
        "company":safe_text(&raw["company"]),"saved_at":safe_text(&raw["saved_at"])}))
}

struct BuiltInOpenApiProvider<'a> {
    svc: &'a Arc<FeishuService>,
    cfg: &'a FeishuConfigDto,
    generation: u64,
}

impl BuiltInOpenApiProvider<'_> {
    fn auth(&self, action: &'static str, force: bool) -> Reply<'_> {
        Box::pin(async move { self.svc.builtin_auth(action, force, self.generation, self.cfg).await })
    }
}

impl SendAsUserProvider for BuiltInOpenApiProvider<'_> {
    fn capabilities(&self) -> Capabilities {
        Capabilities { name: "Feishu OpenAPI (Built-in)".into(), idempotent: true }
    }
    fn preflight(&self, _: &policy::Payload) -> Result<Identity, CliFailure> {
        let name = self.svc.send_as_user.vault.lock().display_name(self.cfg, self.svc.user_oauth.now())?;
        Ok(Identity { id: None, name, idempotent: true, post: false })
    }
    fn resolve_target<'a>(&'a self, args: &'a Value, _: &'a mut Identity) -> BoxFuture<'a, Result<Target, CliFailure>> {
        Box::pin(resolve::resolve(self.svc, self.cfg, args))
    }
    fn deliver<'a>(&'a self, t: &'a Ticket) -> BoxFuture<'a, Outcome> {
        Box::pin(self.svc.deliver_personally(self.cfg, t))
    }
    fn auth_status(&self, _: bool) -> Reply<'_> {
        self.auth("auth_status", false)
    }
    fn auth_login_begin(&self, force: bool) -> Reply<'_> {
        self.auth("auth_login", force)
    }
    fn auth_refresh(&self) -> Reply<'_> {
        self.auth("auth_refresh", true)
    }
    fn auth_revoke(&self) -> Reply<'_> {
        self.auth("auth_revoke", false)
    }
    fn list_targets<'a>(&'a self, query: &'a str, limit: usize) -> Reply<'a> {
        Box::pin(async move {
            let chats = self.svc.cli_chats().await?;
            let q = query.to_lowercase();
            let rows: Vec<_> = chats["chats"]
                .as_array()
                .ok_or_else(invalid)?
                .iter()
                .filter(|row| {
                    row["name"].as_str().unwrap_or_default().to_lowercase().contains(&q)
                        || row["chat_id"].as_str().unwrap_or_default().contains(query)
                })
                .take(limit)
                .map(|row| json!({"kind":"chat","id":row["chat_id"],"display_name":row["name"]}))
                .collect();
            Ok(json!({"targets":rows}))
        })
    }
}

struct ExternalPluginProvider<'a> {
    svc: &'a Arc<FeishuService>,
    cfg: &'a FeishuConfigDto,
    generation: u64,
    host: Arc<StdioJsonRpcHost>,
}

impl FeishuService {
    // Both extension points use this one slot under config_update.
    pub(in crate::bridge) fn plugin_host(&self, cfg: &FeishuConfigDto, id: &str) -> Result<Arc<StdioJsonRpcHost>, CliFailure> {
        let mut slot = self.send_as_user.host.lock();
        if slot.is_none() {
            let mut init = json!({"protocol_version":1,"host_version":env!("CARGO_PKG_VERSION"),
                "domain":cfg.domain,"locale":crate::i18n::language().code()});
            let host = self.send_as_user.plugins.resolve_enabled(id, POINT).map_err(|_| {
                failure("not_found", "provider_unavailable", "Selected provider missing or incompatible.")
            })?;
            if host.manifest().protocol_version == 2 && init["locale"] == "zh-Hans" {
                init["locale"] = "zh-CN".into();
            }
            *slot = Some(Arc::new(host.with_initialize(init)));
        }
        let host = slot.as_ref().filter(|h| h.manifest().id == id).ok_or_else(changed)?.clone();
        Ok(host)
    }

    pub(in crate::bridge) fn user_send_providers(&self) -> Value {
        let mut rows = vec![json!({"id":BUILTIN,"name":"Feishu OpenAPI (Built-in)","valid":true,
            "version":env!("CARGO_PKG_VERSION"),"description":"","auth_methods":["oauth"],"supports_idempotency":true,"supports_personal_trigger":false,"warning":null})];
        for m in self.send_as_user.plugins.discover_with_contribution(POINT) {
            let c = &m.contributes[POINT];
            let methods: Vec<_> =
                c["auth_methods"].as_array().into_iter().flatten().filter_map(Value::as_str).collect();
            let mut row = json!({"id":format!("plugin:{}",m.id),"name":m.name,"description":m.description,
                "version":m.version,"auth_methods":methods,"supports_idempotency":c["supports_idempotency"]==true,
                "supports_personal_trigger":crate::bridge::personal_trigger::supported(&m),
                "warning":safe_text(&c["warning"]),"valid":m.compatible()});
            if !m.compatible() {
                row["error"] = "incompatible".into();
            }
            rows.push(row);
        }
        json!({"providers":rows})
    }

    pub(super) fn provider<'a>(
        self: &'a Arc<Self>,
        cfg: &'a FeishuConfigDto,
        generation: u64,
    ) -> Result<Box<dyn SendAsUserProvider + 'a>, CliFailure> {
        let _guard = self.config_update.lock();
        let state = &self.send_as_user;
        if generation != state.generation() {
            return Err(changed());
        }
        match BridgeSettings::from_config(cfg).normalized_send_as_user_provider() {
            ProviderSelection::BuiltInOpenApi => Ok(Box::new(BuiltInOpenApiProvider { svc: self, cfg, generation })),
            ProviderSelection::Invalid => Err(bad("Invalid personal delivery provider.")),
            ProviderSelection::ExternalPlugin(id) => {
                policy::owner(cfg)?;
                let host = self.plugin_host(cfg, &id)?;
                Ok(Box::new(ExternalPluginProvider { svc: self, cfg, generation, host }))
            }
        }
    }

    pub(super) async fn provider_action(
        self: &Arc<Self>,
        action: &str,
        args: &Value,
        block: Option<&str>,
    ) -> Result<Value, CliFailure> {
        let (cfg, generation) = {
            let _guard = self.config_update.lock();
            (self.get_config(), self.send_as_user.generation())
        };
        if matches!(action, "auth_poll" | "auth_cancel") {
            return self.poll_qr_login(args, action == "auth_cancel").await;
        }
        if action == "auth_status" && active_provider_id(&cfg) != BUILTIN && policy::owner(&cfg).is_err() {
            return Ok(
                json!({"status":"auth_status","authorized":false,"enabled":false,"provider":active_provider_id(&cfg)}),
            );
        }
        let provider = self.provider(&cfg, generation)?;
        match action {
            "auth_status" => provider.auth_status(args["probe"] != false).await,
            "auth_refresh" => provider.auth_refresh().await,
            "auth_revoke" => provider.auth_revoke().await,
            "auth_import" => {
                let credential = args["credential"]
                    .as_str()
                    .filter(|s| !s.trim().is_empty() && s.len() <= 65536 && !s.chars().any(char::is_control))
                    .ok_or_else(|| bad("Provide a single credential on standard input."))?;
                provider.auth_import(credential).await
            }
            "auth_login" => {
                let login = provider.auth_login_begin(args["force"] == true).await?;
                if login["status"] != "qr_required" {
                    return Ok(login);
                }
                let id = login["login_id"].as_str().ok_or_else(invalid)?.to_owned();
                let result = self.start_qr_login(&cfg, generation, login, args["deliver_dm"] == true, block).await;
                if result.is_err() {
                    let _ = provider.auth_login_cancel(&id).await;
                }
                result
            }
            "targets" => {
                let limit = args
                    .get("limit")
                    .map_or(Some(20), Value::as_u64)
                    .filter(|v| (1..=100).contains(v))
                    .ok_or_else(|| bad("Use a limit from 1 to 100."))?;
                let query = args
                    .get("query")
                    .map_or(Some(""), Value::as_str)
                    .filter(|q| q.len() <= 2048)
                    .ok_or_else(|| bad("Invalid target query."))?;
                provider.list_targets(query, limit as usize).await
            }
            _ => Err(bad("Unknown personal sending action.")),
        }
    }
}

fn contains(values: &Value, key: &str) -> bool {
    values.as_array().is_some_and(|a| a.iter().any(|v| v == key))
}

impl ExternalPluginProvider<'_> {
    fn declared(&self) -> &Value {
        &self.host.manifest().contributes[POINT]
    }

    async fn call(
        &self,
        method: &str,
        args: Value,
        seconds: u64,
        allowed: impl Fn(&Value) -> bool,
    ) -> Result<(Value, Value), CliFailure> {
        let (reply, init) = self
            .host
            .call(&format!("send_as_user.{method}"), args, Duration::from_secs(seconds), |init| {
                let runtime = &init["capabilities"][POINT];
                self.generation == self.svc.send_as_user.generation()
                    && runtime.is_object()
                    && allowed(self.declared())
                    && allowed(runtime)
            })
            .await
            .map_err(|error| {
                if let RpcError::Remote { code, .. } = &error {
                    if matches!(code.as_str(), "account_mismatch" | "not_authorized") {
                        let _ = self.remember(None, false, None);
                    }
                }
                rpc_failure(error)
            })?;
        if method != "send" && self.generation != self.svc.send_as_user.generation() {
            return Err(changed());
        }
        Ok((reply, init["capabilities"][POINT].clone()))
    }

    // The first resolved identity also covers sessions established outside the host.
    fn remember(&self, id: Option<&str>, revoked: bool, completing: Option<&str>) -> Result<(), CliFailure> {
        let _guard = self.svc.config_update.lock();
        let state = &self.svc.send_as_user;
        if state.generation() != self.generation {
            return Err(changed());
        }
        let old = state.account.lock().clone();
        if revoked || old.is_some() && old.as_deref() != id {
            // A successful account switch invalidates earlier prompts, but the
            // current QR card must still receive its completed result.
            let current = completing.and_then(|key| state.active_qr_logins.lock().remove_entry(key));
            self.svc.invalidate_user_sends(self.cfg);
            if let Some((key, login)) = current {
                state.active_qr_logins.lock().insert(key, login);
            }
        }
        *state.account.lock() = id.map(str::to_owned);
        if revoked || old.as_deref() != id {
            self.svc.user_oauth.bump();
            if id.is_some() { self.svc.trigger_login(); }
        }
        Ok(())
    }

    fn signed_in(&self, raw: &Value, status: &str, login: Option<&str>) -> Result<Value, CliFailure> {
        let acct = account(&raw["account"])?;
        let same_account = self.svc.send_as_user.account.lock().as_deref() == acct["account_id"].as_str();
        self.remember(acct["account_id"].as_str(), false, login)?;
        if same_account { self.svc.trigger_login(); }
        Ok(json!({"status":status,"authorized":true,"account":acct}))
    }

    async fn resolve(&self, args: &Value, identity: &mut Identity) -> Result<Target, CliFailure> {
        let mut t = resolve::hints(self.svc, self.cfg, args, true).await?;
        let id = t.reply_to.as_deref().or(t.receive_id.as_deref()).ok_or_else(invalid)?;
        let params = json!({"domain":self.cfg.domain,"target":{"kind":t.kind,"id":id,"reply_in_thread":t.reply_in_thread},
            "hints":{"chat_id":t.chat_id.as_deref().filter(|s|valid_id(s,"oc_")),"display_name":t.display_name,
            "text_excerpt":t.text_excerpt.take(),"create_time_ms":t.create_time_ms,"is_owner_self":id==effective_owner_open_id(self.cfg)}});
        let (r, caps) = self
            .call("resolve", params, 8, |c| {
                contains(&c["target_types"], t.kind)
                    && (!t.reply_in_thread || c["supports_reply_in_thread"] == true)
                    && (!identity.post || c["supports_post"] == true)
            })
            .await?;
        let account_id = r["account_id"].as_str().filter(|s| identifier(s)).ok_or_else(invalid)?;
        let raw = &r["target"];
        let canonical = raw["canonical_id"]
            .as_str()
            .filter(|s| {
                valid_numeric_id(s)
                    || valid_id(
                        s,
                        match t.kind {
                            "chat" => "oc_",
                            "person" => "ou_",
                            _ => "om_",
                        },
                    )
            })
            .ok_or_else(invalid)?;
        let opaque = &raw["provider_target_ref"];
        if raw["kind"] != t.kind
            || !opaque.is_object()
            || opaque.to_string().len() > 2048
            || raw["reply_in_thread"].as_bool().unwrap_or(false) != t.reply_in_thread
            || (valid_numeric_id(id) || !valid_numeric_id(canonical)) && canonical != id
            || !raw["external"].is_null() && !raw["external"].is_boolean()
        {
            return Err(invalid());
        }
        let open = raw["open_chat_id"].as_str();
        if open.is_some_and(|s| !valid_id(s, "oc_")) || !raw["open_chat_id"].is_null() && open.is_none() {
            return Err(invalid());
        }
        let hint = t.chat_id.as_deref().filter(|s| valid_id(s, "oc_"));
        if hint.zip(open).is_some_and(|(a, b)| a != b)
            || t.kind == "chat" && valid_id(id, "oc_") && valid_numeric_id(canonical) && open != Some(id)
        {
            return Err(invalid());
        }
        if t.kind != "person" {
            t.open_chat_id = open.or(hint).map(String::from);
            // A native target may only acquire its OpenAPI ID during resolve.
            if let Some(chat) = open.filter(|_| hint.is_none()) {
                let messenger = self.svc.messenger();
                if let Ok(Ok(info)) =
                    tokio::time::timeout(Duration::from_secs(4), messenger.fetch_chat_info(self.cfg, chat)).await
                {
                    t.external = info.external;
                    t.member_count = info.user_count;
                }
            }
        }
        match t.kind {
            "reply" => {
                t.reply_to = Some(canonical.into());
                t.chat_id = opaque["chat_id"]
                    .as_str()
                    .filter(|s| valid_numeric_id(s) || valid_id(s, "oc_"))
                    .map(String::from)
                    .or_else(|| t.open_chat_id.clone());
            }
            "chat" => {
                t.chat_id = Some(canonical.into());
                t.receive_id = Some(canonical.into());
            }
            _ => t.receive_id = Some(canonical.into()),
        }
        t.external = match (t.external, raw["external"].as_bool()) {
            (Some(true), _) | (_, Some(true)) => Some(true),
            (_, None) => None,
            (_, Some(false)) => Some(false),
        };
        t.display_name = safe_text(&raw["display_name"]).or(t.display_name);
        t.member_count = t.member_count.max(raw["member_count"].as_u64());
        t.reply_preview = safe_text(&raw["reply_preview"])
            .map(|text| text.chars().take(resolve::REPLY_PREVIEW_CHARS).collect())
            .or(t.reply_preview);
        t.provider_target_ref = Some(opaque.clone());
        self.remember(Some(account_id), false, None)?;
        identity.id = Some(account_id.into());
        identity.name = safe_text(&r["account_display_name"]);
        identity.idempotent &= caps["supports_idempotency"] == true;
        Ok(t)
    }
}

impl SendAsUserProvider for ExternalPluginProvider<'_> {
    fn capabilities(&self) -> Capabilities {
        Capabilities {
            name: self.host.manifest().name.clone(),
            idempotent: self.declared()["supports_idempotency"] == true,
        }
    }
    fn preflight(&self, payload: &policy::Payload) -> Result<Identity, CliFailure> {
        let post = payload.msg_type == "post";
        if post && self.declared()["supports_post"] != true {
            return Err(bad("Provider does not support Markdown posts."));
        }
        Ok(Identity { id: None, name: None, idempotent: self.capabilities().idempotent, post })
    }
    fn resolve_target<'a>(
        &'a self,
        args: &'a Value,
        identity: &'a mut Identity,
    ) -> BoxFuture<'a, Result<Target, CliFailure>> {
        Box::pin(self.resolve(args, identity))
    }
    fn deliver<'a>(&'a self, t: &'a Ticket) -> BoxFuture<'a, Outcome> {
        Box::pin(async move {
            let status = match self.auth_status(false).await {
                Ok(status) => status,
                Err(e) => return Outcome::Failed(e.message),
            };
            if status["authorized"] != true
                || status["account"]["account_id"].as_str() != t.provider_account_id.as_deref()
            {
                return Outcome::Failed(mismatch().message);
            }
            let valid = |c: &Value| {
                let current = self.svc.get_config();
                t.matches(&current)
                    && policy::owner(&current).is_ok()
                    && policy::target(&current, &t.target).is_ok()
                    && self.svc.check_source(t.origin.as_deref()).is_ok()
                    && self.svc.check_source(t.block.as_deref()).is_ok()
                    && self.svc.user_oauth.now() < t.retry_until()
                    && contains(&c["target_types"], t.target.kind)
                    && (!t.target.reply_in_thread || c["supports_reply_in_thread"] == true)
                    && (t.payload.msg_type != "post" || c["supports_post"] == true)
                    && (!t.supports_idempotency || c["supports_idempotency"] == true)
            };
            let p = &t.payload;
            let args = json!({"domain":self.cfg.domain,"ticket_id":t.id,"idempotency_key":t.idempotency_uuid,
                "expected_account_id":t.provider_account_id,"provider_target_ref":t.target.provider_target_ref,
                "reply_in_thread":t.target.reply_in_thread,"payload":{"msg_type":p.msg_type,"title":p.title,
                "text":p.body,"frozen_content_json":p.frozen_content_json,"payload_sha256":p.payload_sha256}});
            let result = match self.call("send", args, 15, valid).await {
                Ok((r, _)) => r,
                Err(e) if e.code == "internal_error" => return Outcome::Unknown,
                Err(e) => return Outcome::Failed(e.message),
            };
            match result["status"].as_str() {
                Some("sent") => result["message_id"]
                    .as_str()
                    .filter(|s| identifier(s))
                    .map(|s| Outcome::Sent(s.into()))
                    .unwrap_or(Outcome::Unknown),
                Some("failed") if result["error_code"] != "send_outcome_unknown" => {
                    if matches!(result["error_code"].as_str(), Some("account_mismatch" | "not_authorized")) {
                        let _ = self.remember(None, false, None);
                    }
                    let e = rpc_failure(RpcError::Remote {
                        code: result["error_code"].as_str().unwrap_or_default().into(),
                        message: result["message"].as_str().unwrap_or_default().into(),
                    });
                    Outcome::Failed(e.message)
                }
                _ => Outcome::Unknown,
            }
        })
    }
    fn auth_status(&self, probe: bool) -> Reply<'_> {
        Box::pin(async move {
            let (r, _) = self.call("auth_status", json!({"domain":self.cfg.domain,"probe":probe}), 8, |_| true).await?;
            let authorized = r["authorized"].as_bool().ok_or_else(invalid)?;
            let account = if authorized { account(&r["account"])? } else { Value::Null };
            self.remember(account["account_id"].as_str(), false, None)?;
            Ok(
                json!({"status":"auth_status","provider":active_provider_id(self.cfg),"enabled":true,"authorized":authorized,
                "pending":self.svc.send_as_user.tickets.lock().pending_count(),"account":account,
                "region":self.cfg.domain,"transient_error":safe_text(&r["transient_error"]),"detail":safe_text(&r["detail"])}),
            )
        })
    }
    fn auth_login_begin(&self, force: bool) -> Reply<'_> {
        Box::pin(async move {
            let (r, _) = self
                .call(
                    "auth_login_begin",
                    json!({"domain":self.cfg.domain,"force":force,"include_qr_png":true}),
                    10,
                    |c| contains(&c["auth_methods"], "qr"),
                )
                .await?;
            match r["status"].as_str() {
                Some("reused") if !force => self.signed_in(&r, "reused", None),
                Some("qr_required") => {
                    let id = r["login_id"].as_str().filter(|s| identifier(s)).ok_or_else(invalid)?;
                    let qr = r["qr_content"]
                        .as_str()
                        .filter(|s| !s.trim().is_empty() && s.len() <= 2048)
                        .ok_or_else(invalid)?;
                    let expires = r["expires_at"]
                        .as_str()
                        .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
                        .ok_or_else(invalid)?;
                    Ok(json!({"status":"qr_required","login_id":id,"qr_content":qr,"qr_png_base64":r["qr_png_base64"],
                        "expires_at":expires,"poll_interval_ms":r["poll_interval_ms"].as_u64().unwrap_or(2000).clamp(250,10000),
                        "hint":safe_text(&r["hint"])}))
                }
                _ => Err(invalid()),
            }
        })
    }
    fn auth_login_poll<'a>(&'a self, id: &'a str) -> Reply<'a> {
        Box::pin(async move {
            let (r, _) = self.call("auth_login_poll", json!({"login_id":id}), 5, |_| true).await?;
            match r["status"].as_str() {
                Some("completed") => self.signed_in(&r, "completed", Some(id)),
                Some(status @ ("pending" | "scanned" | "expired" | "cancelled" | "failed")) => {
                    Ok(json!({"status":status,"message":safe_text(&r["message"])}))
                }
                _ => Err(invalid()),
            }
        })
    }
    fn auth_login_cancel<'a>(&'a self, id: &'a str) -> Reply<'a> {
        Box::pin(async move {
            let (r, _) = self.call("auth_login_cancel", json!({"login_id":id}), 3, |_| true).await?;
            if r["cancelled"] != true {
                return Err(invalid());
            }
            Ok(json!({"status":"cancelled","cancelled":true}))
        })
    }
    fn auth_import<'a>(&'a self, credential: &'a str) -> Reply<'a> {
        Box::pin(async move {
            let (r, _) = self
                .call(
                    "auth_import",
                    json!({"domain":self.cfg.domain,"credential_kind":"cookie_header",
                "credential":credential}),
                    10,
                    |c| contains(&c["auth_methods"], "credential_import"),
                )
                .await?;
            if r["status"] != "completed" {
                return Err(invalid());
            }
            self.signed_in(&r, "completed", None)
        })
    }
    fn auth_refresh(&self) -> Reply<'_> {
        self.auth_status(true)
    }
    fn auth_revoke(&self) -> Reply<'_> {
        Box::pin(async move {
            let (r, _) = self.call("auth_logout", json!({"domain":self.cfg.domain}), 5, |_| true).await?;
            if r["revoked"] != true {
                return Err(invalid());
            }
            self.remember(None, true, None)?;
            Ok(json!({"status":"revoked","revoked":true}))
        })
    }
    fn list_targets<'a>(&'a self, query: &'a str, limit: usize) -> Reply<'a> {
        Box::pin(async move {
            let (r, _) = self
                .call("list_targets", json!({"domain":self.cfg.domain,"query":query,"limit":limit}), 8, |c| {
                    c["supports_list_targets"] == true
                })
                .await?;
            let mut rows = Vec::new();
            for target in r["targets"].as_array().ok_or_else(invalid)?.iter().take(limit) {
                let prefix = match target["kind"].as_str() {
                    Some("chat") => "oc_",
                    Some("person") => "ou_",
                    _ => return Err(invalid()),
                };
                let id =
                    target["id"].as_str().filter(|s| valid_numeric_id(s) || valid_id(s, prefix)).ok_or_else(invalid)?;
                rows.push(json!({"kind":target["kind"],"id":id,"display_name":safe_text(&target["display_name"]),
                    "subtitle":safe_text(&target["subtitle"]),"open_chat_id":target["open_chat_id"].as_str().filter(|s|valid_id(s,"oc_")),
                    "member_count":target["member_count"].as_u64(),"external":target["external"].as_bool()}));
            }
            Ok(json!({"targets":rows}))
        })
    }
}
