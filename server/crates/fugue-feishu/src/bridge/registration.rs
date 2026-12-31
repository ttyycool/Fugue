//! One-click bot registration run by the server: a port of the app's `FeishuBotRegistrationFlow`
//! and the setup plan it sends (`FeishuSetupPlan`, `FeishuRegistrationAddons`). A client shows the
//! verification link as a QR code; the server starts the device flow with Feishu's accounts
//! service, polls it, follows a Lark tenant to the Lark accounts service, and on success can
//! store the new bot's credentials in its own Feishu settings, so a server without the Terminal
//! app (Linux, Windows, a remote Mac) gets a bot the same way.
//!
//! RPCs: `feishu.registration.begin {domain?, existing_app_id?, scopes?}` →
//! `{registration_id, verification_url, interval, expire_in}`;
//! `feishu.registration.poll {registration_id, apply?}` →
//! `{status: pending|slow_down|completed|failed, tenant_brand?, app_id?, open_id?, domain?,
//! app_secret? (local clients that do not apply only), message?}`;
//! with `existing_app_id` the scan tops up that app's permissions (`scopes`: the tenant scopes to
//! ask for, default every required one): `apply` then keeps the settings and takes only a new
//! secret (`{status: completed, top_up: true, app_id, secret_changed}`), and refuses a different
//! app (`{status: failed, code: different_app}`) (`bridge::permissions`);
//! `feishu.registration.post {url, form}` → `{status, body}` (the app's own flow, sent from the
//! server's machine: only to an accounts service's registration endpoint).

use std::collections::{BTreeMap, HashMap};
use std::io::Write;
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{anyhow, Result};
use base64::Engine;
use fugue_protocol::FeishuDomain;
use futures_util::future::BoxFuture;
use parking_lot::Mutex;
use serde_json::{json, Value};

use crate::FeishuService;
use fugue_conversations::i18n::l;

/// The feature string.
pub const FEATURE: &str = "feishu_registration.v1";

pub const FEISHU_ACCOUNTS: &str = "https://accounts.feishu.cn";
pub const LARK_ACCOUNTS: &str = "https://accounts.larksuite.com";
pub const REGISTRATION_PATH: &str = "/oauth/v1/app/registration";

/// `shared/contracts/feishu-scopes.json`, which the clients' settings pages show.
pub const REQUIRED_SCOPES: [&str; 14] = [
    "application:application:self_manage",
    "im:message",
    "im:message:send_as_bot",
    "im:message:readonly",
    "im:message.p2p_msg:readonly",
    "im:message.group_at_msg:readonly",
    "im:message.group_msg",
    "im:message.reactions:write_only",
    "im:message.urgent",
    "im:resource",
    "im:chat:read",
    "im:chat:create",
    "im:chat:update",
    "im:chat:operate_as_owner",
];
pub const REQUIRED_EVENTS: [&str; 1] = ["im.message.receive_v1"];
pub const REQUIRED_CALLBACKS: [&str; 1] = ["card.action.trigger"];

pub fn accounts_base(domain: &FeishuDomain) -> &'static str {
    match domain {
        FeishuDomain::Feishu => FEISHU_ACCOUNTS,
        FeishuDomain::Lark => LARK_ACCOUNTS,
    }
}

/// `FeishuRegistrationAddons.encodedQueryValue`: the scopes, events and callbacks as sorted-key
/// JSON, gzipped, URL-safe Base64 without padding. None when there is nothing to ask for.
pub fn encoded_addons(tenant_scopes: &[&str], tenant_events: &[&str], callbacks: &[&str]) -> Option<String> {
    let dedup = |items: &[&str]| -> Vec<String> {
        let mut out: Vec<String> = Vec::new();
        for i in items.iter().map(|s| s.trim()).filter(|s| !s.is_empty()) {
            if !out.iter().any(|o| o == i) {
                out.push(i.to_string());
            }
        }
        out
    };
    let (scopes, events, cbs) = (dedup(tenant_scopes), dedup(tenant_events), dedup(callbacks));
    if scopes.is_empty() && events.is_empty() && cbs.is_empty() {
        return None;
    }
    // serde_json's map keeps keys sorted (BTreeMap), as the app's `.sortedKeys`.
    let mut root: BTreeMap<String, Value> = BTreeMap::new();
    if !scopes.is_empty() {
        root.insert("scopes".into(), json!({ "tenant": scopes }));
    }
    if !events.is_empty() {
        root.insert("events".into(), json!({ "items": { "tenant": events } }));
    }
    if !cbs.is_empty() {
        root.insert("callbacks".into(), json!({ "items": cbs }));
    }
    let raw = serde_json::to_vec(&root).ok()?;
    let mut gz = flate2::GzBuilder::new().operating_system(255).write(Vec::new(), flate2::Compression::default());
    gz.write_all(&raw).ok()?;
    let zipped = gz.finish().ok()?;
    Some(base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(zipped))
}

fn encode_query(raw: &str) -> String {
    let mut out = String::new();
    for b in raw.bytes() {
        if b.is_ascii_alphanumeric() || b"-._~:/@!$'()*,;?".contains(&b) {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

/// `decorateVerificationURI`: the SDK markers, the app's name and description, the addons and
/// create-only (or the existing app to top up), replacing those query items when present.
pub fn decorate_verification_uri(raw: &str, existing_app_id: Option<&str>) -> String {
    decorate_verification_uri_with_scopes(raw, existing_app_id, None)
}

/// [`decorate_verification_uri`] asking for `scopes` (the top-up's missing ones) instead of
/// every required scope.
pub fn decorate_verification_uri_with_scopes(raw: &str, existing_app_id: Option<&str>, scopes: Option<&[&str]>) -> String {
    let (base, query) = raw.split_once('?').unwrap_or((raw, ""));
    let mut items: Vec<(String, String)> = query
        .split('&')
        .filter(|p| !p.is_empty())
        .map(|p| {
            let (k, v) = p.split_once('=').unwrap_or((p, ""));
            (k.to_string(), v.to_string())
        })
        .collect();
    let mut upsert = |name: &str, value: String| {
        if let Some(item) = items.iter_mut().find(|(k, _)| k == name) {
            item.1 = value;
        } else {
            items.push((name.to_string(), value));
        }
    };
    upsert("from", "sdk".into());
    upsert("tp", "sdk".into());
    upsert("source", encode_query("node-sdk/fugue"));
    upsert("name", encode_query(&l("{user}'s Fugue")));
    upsert("desc", encode_query(&l("Connect local Fugue terminal and AI coding agents with Feishu")));
    let scopes = scopes.filter(|s| !s.is_empty()).unwrap_or(&REQUIRED_SCOPES);
    if let Some(addons) = encoded_addons(scopes, &REQUIRED_EVENTS, &REQUIRED_CALLBACKS) {
        upsert("addons", addons);
    }
    match existing_app_id.map(str::trim).filter(|a| !a.is_empty()) {
        Some(app) => {
            upsert("clientID", encode_query(app));
            items.retain(|(k, _)| k != "createOnly");
        }
        None => {
            upsert("createOnly", "true".into());
            items.retain(|(k, _)| k != "clientID");
        }
    }
    let query = items.iter().map(|(k, v)| format!("{k}={v}")).collect::<Vec<_>>().join("&");
    format!("{base}?{query}")
}

/// What one poll said (`PollOutcome`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PollOutcome {
    Pending { tenant_brand: Option<String> },
    SlowDown { tenant_brand: Option<String> },
    Completed { app_id: String, app_secret: String, tenant_brand: String, open_id: String },
    Failed { code: String, message: String },
}

/// `pollOnce`'s reading of the accounts service's answer.
pub fn parse_poll(json: &Value) -> PollOutcome {
    let s = |v: Option<&Value>| v.and_then(Value::as_str).map(str::trim).unwrap_or("").to_string();
    let brand = s(json.pointer("/user_info/tenant_brand"));
    let brand_opt = (!brand.is_empty()).then(|| brand.clone());
    let (id, secret) = (s(json.get("client_id")), s(json.get("client_secret")));
    if !id.is_empty() && !secret.is_empty() {
        return PollOutcome::Completed {
            app_id: id,
            app_secret: secret,
            tenant_brand: if brand.is_empty() { "feishu".into() } else { brand },
            open_id: s(json.pointer("/user_info/open_id")),
        };
    }
    let code = s(json.get("error"));
    let desc = s(json.get("error_description"));
    match code.as_str() {
        "" | "authorization_pending" => PollOutcome::Pending { tenant_brand: brand_opt },
        "slow_down" => PollOutcome::SlowDown { tenant_brand: brand_opt },
        "access_denied" => PollOutcome::Failed { message: if desc.is_empty() { l("Authorization was denied in Feishu.") } else { desc }, code },
        "expired_token" => PollOutcome::Failed { message: if desc.is_empty() { l("QR code expired. Please generate a new one.") } else { desc }, code },
        _ => PollOutcome::Failed { message: if desc.is_empty() { code.clone() } else { desc }, code },
    }
}

/// Form posts to the accounts service (a fake in tests).
pub trait RegistrationHttp: Send + Sync + 'static {
    fn post_form<'a>(&'a self, url: &'a str, form: &'a [(String, String)]) -> BoxFuture<'a, Result<(u16, Value)>>;
}

pub struct ReqwestRegistrationHttp(pub reqwest::Client);

impl RegistrationHttp for ReqwestRegistrationHttp {
    fn post_form<'a>(&'a self, url: &'a str, form: &'a [(String, String)]) -> BoxFuture<'a, Result<(u16, Value)>> {
        Box::pin(async move {
            let resp = self.0.post(url).timeout(Duration::from_secs(15)).form(form).send().await?;
            let status = resp.status().as_u16();
            let body = resp.json::<Value>().await.unwrap_or(Value::Null);
            Ok((status, body))
        })
    }
}

#[derive(Debug, Clone)]
struct Registration {
    device_code: String,
    accounts_base: String,
    initial_domain: FeishuDomain,
    expires: Instant,
    /// A top-up of this app's permissions rather than a new bot.
    existing_app_id: Option<String>,
}

/// The registrations in progress, by id.
pub struct RegistrationState {
    http: Mutex<Arc<dyn RegistrationHttp>>,
    pending: Mutex<HashMap<String, Registration>>,
}

impl RegistrationState {
    pub fn new(http: reqwest::Client) -> Self {
        Self { http: Mutex::new(Arc::new(ReqwestRegistrationHttp(http))), pending: Mutex::new(HashMap::new()) }
    }
    /// Tests: the accounts service.
    pub fn set_http(&self, http: Arc<dyn RegistrationHttp>) {
        *self.http.lock() = http;
    }
    fn http(&self) -> Arc<dyn RegistrationHttp> {
        Arc::clone(&self.http.lock())
    }
}

fn form(pairs: &[(&str, &str)]) -> Vec<(String, String)> {
    pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect()
}

/// Only an accounts service's registration endpoint may be posted to through the server.
pub fn is_registration_url(url: &str) -> bool {
    [FEISHU_ACCOUNTS, LARK_ACCOUNTS].iter().any(|base| url == format!("{base}{REGISTRATION_PATH}"))
}

impl FeishuService {
    pub fn registration(&self) -> &RegistrationState {
        &self.registration
    }

    /// `begin`: starts a device flow; the link to show as a QR code.
    pub async fn registration_begin(&self, params: &Value) -> Result<Value> {
        let domain = match params.get("domain").and_then(Value::as_str) {
            Some("lark") => FeishuDomain::Lark,
            Some(_) => FeishuDomain::Feishu,
            None => self.get_config().domain,
        };
        let base = accounts_base(&domain).to_string();
        let url = format!("{base}{REGISTRATION_PATH}");
        let http = self.registration.http();
        let _ = http.post_form(&url, &form(&[("action", "init")])).await;
        let (status, json) = http
            .post_form(
                &url,
                &form(&[("action", "begin"), ("archetype", "PersonalAgent"), ("auth_method", "client_secret"), ("request_user_info", "open_id")]),
            )
            .await?;
        if !(200..300).contains(&status) {
            let code = json.get("error").and_then(Value::as_str).map(String::from).unwrap_or_else(|| format!("http_{status}"));
            let desc = json.get("error_description").and_then(Value::as_str).unwrap_or("Failed to start one-click bot registration");
            return Err(anyhow!("{code}: {desc}"));
        }
        let device = json.get("device_code").and_then(Value::as_str).map(str::trim).unwrap_or("");
        let uri = json.get("verification_uri_complete").and_then(Value::as_str).map(str::trim).unwrap_or("");
        if device.is_empty() || uri.is_empty() {
            return Err(anyhow!("Missing device_code or verification_uri_complete"));
        }
        let interval = json.get("interval").and_then(Value::as_i64).unwrap_or(5).max(1);
        let expire_in = json.get("expire_in").or_else(|| json.get("expires_in")).and_then(Value::as_i64).unwrap_or(600).max(30);
        let id = uuid::Uuid::new_v4().to_string();
        let existing = params
            .get("existing_app_id")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|a| !a.is_empty())
            .map(String::from);
        let scopes: Option<Vec<String>> = params.get("scopes").and_then(Value::as_array).map(|items| {
            items.iter().filter_map(Value::as_str).map(str::trim).filter(|s| !s.is_empty()).map(String::from).collect()
        });
        self.registration.pending.lock().insert(
            id.clone(),
            Registration {
                device_code: device.to_string(),
                accounts_base: base,
                initial_domain: domain,
                expires: Instant::now() + Duration::from_secs(expire_in as u64),
                existing_app_id: existing.clone(),
            },
        );
        let scope_refs: Option<Vec<&str>> = scopes.as_ref().map(|s| s.iter().map(String::as_str).collect());
        Ok(json!({
            "registration_id": id,
            "verification_url": decorate_verification_uri_with_scopes(uri, existing.as_deref(), scope_refs.as_deref()),
            "interval": interval,
            "expire_in": expire_in,
        }))
    }

    /// `pollOnce` for a registration; with `apply`, the new bot becomes the server's (as the
    /// app's Settings did: enabled, domain, credentials, and the scanner as owner and target).
    pub async fn registration_poll(self: &Arc<Self>, params: &Value, local: bool) -> Result<Value> {
        let id = params.get("registration_id").and_then(Value::as_str).unwrap_or("");
        let Some(reg) = self.registration.pending.lock().get(id).cloned() else {
            return Err(anyhow!("unknown registration"));
        };
        if Instant::now() > reg.expires {
            self.registration.pending.lock().remove(id);
            return Ok(json!({ "status": "failed", "code": "expired_token", "message": l("QR code expired. Please start again.") }));
        }
        let url = format!("{}{REGISTRATION_PATH}", reg.accounts_base);
        let (_, body) = self.registration.http().post_form(&url, &form(&[("action", "poll"), ("device_code", &reg.device_code)])).await?;
        let outcome = parse_poll(&body);
        // A Lark tenant is polled at the Lark accounts service from now on.
        let brand = match &outcome {
            PollOutcome::Pending { tenant_brand } | PollOutcome::SlowDown { tenant_brand } => tenant_brand.clone(),
            _ => None,
        };
        if brand.as_deref().is_some_and(|b| b.eq_ignore_ascii_case("lark")) {
            if let Some(r) = self.registration.pending.lock().get_mut(id) {
                r.accounts_base = LARK_ACCOUNTS.to_string();
            }
        }
        Ok(match outcome {
            PollOutcome::Pending { tenant_brand } => json!({ "status": "pending", "tenant_brand": tenant_brand }),
            PollOutcome::SlowDown { tenant_brand } => json!({ "status": "slow_down", "tenant_brand": tenant_brand }),
            PollOutcome::Failed { code, message } => {
                self.registration.pending.lock().remove(id);
                json!({ "status": "failed", "code": code, "message": message })
            }
            PollOutcome::Completed { app_id, app_secret, tenant_brand, open_id } => {
                self.registration.pending.lock().remove(id);
                let domain = if tenant_brand.eq_ignore_ascii_case("lark") { FeishuDomain::Lark } else { reg.initial_domain };
                let apply = params.get("apply").and_then(Value::as_bool).unwrap_or(false);
                if let (Some(existing), true) = (reg.existing_app_id.as_deref(), apply) {
                    return self.finish_top_up(existing, app_id, app_secret);
                }
                let mut out = json!({
                    "status": "completed",
                    "app_id": app_id,
                    "open_id": open_id,
                    "tenant_brand": tenant_brand,
                    "domain": if domain == FeishuDomain::Lark { "lark" } else { "feishu" },
                    "applied": apply,
                });
                if apply {
                    let mut cfg = self.get_config();
                    cfg.enabled = true;
                    cfg.domain = domain;
                    cfg.app_id = app_id;
                    cfg.app_secret = app_secret;
                    if !open_id.is_empty() {
                        cfg.receive_id = open_id.clone();
                        cfg.receive_id_type = "open_id".into();
                        cfg.owner_open_id = open_id;
                    }
                    // Saved and the connection (re)started; unit tests never connect.
                    #[cfg(not(test))]
                    self.set_config(cfg)?;
                    #[cfg(test)]
                    self.replace_config_quietly(cfg);
                } else if local {
                    out["app_secret"] = json!(app_secret);
                }
                out
            }
        })
    }

    /// `feishu.registration.post {url, form}`: the app's own registration requests, sent from
    /// the server's machine (registration endpoints only).
    pub async fn registration_post(&self, params: &Value) -> Result<Value> {
        let url = params.get("url").and_then(Value::as_str).unwrap_or("");
        if !is_registration_url(url) {
            return Err(anyhow!("not a Feishu registration endpoint: {url}"));
        }
        let pairs: Vec<(String, String)> = params
            .get("form")
            .and_then(Value::as_array)
            .map(|items| {
                items
                    .iter()
                    .filter_map(|p| Some((p.get(0)?.as_str()?.to_string(), p.get(1)?.as_str()?.to_string())))
                    .collect()
            })
            .unwrap_or_default();
        let (status, body) = self.registration.http().post_form(url, &pairs).await?;
        Ok(json!({ "status": status, "body": body }))
    }
}

impl FeishuService {
    /// A top-up scan confirmed `app_id`: the same app keeps every setting and takes the secret
    /// Feishu answered with when it changed; another app changes nothing.
    fn finish_top_up(self: &Arc<Self>, existing: &str, app_id: String, app_secret: String) -> Result<Value> {
        if app_id.trim() != existing {
            return Ok(json!({
                "status": "failed",
                "code": "different_app",
                "app_id": app_id,
                "message": l("Confirmed a different Feishu app. Keeping your current bot unchanged."),
            }));
        }
        let mut cfg = self.get_config();
        let secret_changed = !app_secret.trim().is_empty() && cfg.app_secret.trim() != app_secret.trim();
        if secret_changed {
            cfg.app_secret = app_secret.trim().to_string();
            #[cfg(not(test))]
            self.set_config(cfg)?;
            #[cfg(test)]
            self.replace_config_quietly(cfg);
        }
        Ok(json!({ "status": "completed", "top_up": true, "app_id": app_id, "secret_changed": secret_changed }))
    }
}

/// The async RPCs this module answers.
pub fn handles(method: &str) -> bool {
    matches!(method, "feishu.registration.begin" | "feishu.registration.poll" | "feishu.registration.post")
}

impl FeishuService {
    pub async fn handle_registration_rpc(self: &Arc<Self>, method: &str, params: &Value, local: bool) -> Result<Value> {
        match method {
            "feishu.registration.begin" => self.registration_begin(params).await,
            "feishu.registration.poll" => self.registration_poll(params, local).await,
            "feishu.registration.post" => self.registration_post(params).await,
            other => Err(anyhow!("unknown method {other}")),
        }
    }
}

#[cfg(test)]
#[path = "registration_tests.rs"]
mod tests;
