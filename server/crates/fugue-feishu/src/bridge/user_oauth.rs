//! Feishu user OAuth hosted by the server: a port of the app's `FeishuUserOAuthStore`,
//! `FeishuUserOAuthService` and `FeishuUserOAuthCommandHandler`. Agents ask for the owner's
//! user token (`fugue feishu auth token`) to call user-scoped Feishu APIs; the server keeps it
//! fresh (a keepalive pass every 6 hours), runs the PKCE authorization (`/auth login` in Feishu,
//! `fugue feishu auth login`, Settings), and takes the callback on its own loopback listener
//! (`http://127.0.0.1:<port>/oauth/feishu/callback`) or pasted back in Feishu or the CLI.
//!
//! Tokens live in `<state>/secrets/feishu-user-oauth.json` (0600, directory 0700 on Unix), the
//! app's vault format: records by `appID:openID` and monotonic revoke epochs, so a token
//! obtained while a revoke happened is never saved.

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

use anyhow::Result;
use base64::Engine;
use chrono::{DateTime, SecondsFormat, Utc};
use fugue_protocol::{FeishuConfigDto, FeishuDomain};
use futures_util::future::BoxFuture;
use parking_lot::{Mutex, RwLock};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::task::JoinHandle;
use tracing::{info, warn};

use super::proactive::CliFailure;
use super::settings::BridgeSettings;
use crate::card20;
use crate::i18n::l;
use crate::inbound::FeishuInboundMessage;
use crate::{lf, FeishuService};

/// The feature string: the server hosts the user OAuth (`/auth`, `fugue feishu auth`,
/// `feishu.oauth.import`, the keepalive).
pub const FEATURE: &str = "feishu_oauth.v1";

pub const PRIVILEGED_SEND_SCOPES: [&str; 2] = ["im:message.send_as_user", "im:message:send_as_user"];

fn privileged(scopes: &[String]) -> bool {
    normalize_scopes(scopes).iter().any(|s| PRIVILEGED_SEND_SCOPES.contains(&s.as_str()))
}

type RefreshFlightTable = Mutex<HashMap<(String, String), Arc<tokio::sync::Mutex<()>>>>;

/// `defaultScopes`.
pub const DEFAULT_SCOPES: [&str; 2] = ["im:message:readonly", "offline_access"];
/// `pendingTTLSeconds`.
pub const PENDING_TTL: Duration = Duration::from_secs(300);
/// `keepaliveIntervalSeconds`.
pub const KEEPALIVE_INTERVAL: Duration = Duration::from_secs(6 * 3600);
pub const CALLBACK_PATH: &str = "/oauth/feishu/callback";
pub const DEFAULT_CALLBACK_PORT: u16 = 14580;

/// Dates as the app's `JSONEncoder.iso8601` writes them (whole seconds, `Z`).
mod iso_secs {
    use chrono::{DateTime, SecondsFormat, Utc};
    use serde::{Deserialize, Deserializer, Serializer};

    pub fn serialize<S: Serializer>(date: &DateTime<Utc>, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&date.to_rfc3339_opts(SecondsFormat::Secs, true))
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<DateTime<Utc>, D::Error> {
        let raw = String::deserialize(d)?;
        DateTime::parse_from_rfc3339(&raw).map(|t| t.with_timezone(&Utc)).map_err(serde::de::Error::custom)
    }

    pub mod option {
        use super::*;
        pub fn serialize<S: Serializer>(date: &Option<DateTime<Utc>>, s: S) -> Result<S::Ok, S::Error> {
            match date {
                Some(d) => s.serialize_str(&d.to_rfc3339_opts(SecondsFormat::Secs, true)),
                None => s.serialize_none(),
            }
        }
        pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Option<DateTime<Utc>>, D::Error> {
            let raw = Option::<String>::deserialize(d)?;
            raw.map(|r| DateTime::parse_from_rfc3339(&r).map(|t| t.with_timezone(&Utc)).map_err(serde::de::Error::custom))
                .transpose()
        }
    }
}

fn domain_raw(domain: &FeishuDomain) -> &'static str {
    domain.api_base_url()
}

mod domain_serde {
    use fugue_protocol::FeishuDomain;
    use serde::{Deserialize, Deserializer, Serializer};

    pub fn serialize<S: Serializer>(d: &FeishuDomain, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(super::domain_raw(d))
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<FeishuDomain, D::Error> {
        let raw = String::deserialize(d)?;
        Ok(if raw.contains("larksuite") || raw == "lark" { FeishuDomain::Lark } else { FeishuDomain::Feishu })
    }
}

/// `FeishuUserOAuthRecord` (the app's JSON keys).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UserOAuthRecord {
    #[serde(rename = "appID")]
    pub app_id: String,
    #[serde(with = "domain_serde")]
    pub domain: FeishuDomain,
    #[serde(rename = "openID")]
    pub open_id: String,
    #[serde(rename = "userName", default, skip_serializing_if = "Option::is_none")]
    pub user_name: Option<String>,
    #[serde(rename = "accessToken")]
    pub access_token: String,
    #[serde(rename = "refreshToken")]
    pub refresh_token: String,
    #[serde(rename = "tokenType")]
    pub token_type: String,
    #[serde(rename = "expiresAt", with = "iso_secs")]
    pub expires_at: DateTime<Utc>,
    #[serde(rename = "refreshExpiresAt", default, skip_serializing_if = "Option::is_none", with = "iso_secs::option")]
    pub refresh_expires_at: Option<DateTime<Utc>>,
    #[serde(rename = "grantedScopes")]
    pub granted_scopes: Vec<String>,
    #[serde(rename = "updatedAt", with = "iso_secs")]
    pub updated_at: DateTime<Utc>,
}

impl UserOAuthRecord {
    pub fn granted_scope_set(&self) -> std::collections::BTreeSet<String> {
        self.granted_scopes.iter().map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect()
    }

    pub fn is_access_token_valid(&self, now: DateTime<Utc>, buffer_secs: i64) -> bool {
        !self.access_token.is_empty() && self.expires_at > now + chrono::Duration::seconds(buffer_secs)
    }

    pub fn is_refreshable(&self, now: DateTime<Utc>, buffer_secs: i64) -> bool {
        if self.refresh_token.is_empty() {
            return false;
        }
        self.refresh_expires_at.map_or(true, |t| t > now + chrono::Duration::seconds(buffer_secs))
    }

    /// `needsKeepaliveRefresh`: refreshable, and the access token has under 5 minutes left, or
    /// the record is 48 h old, or the refresh token has under 72 h left.
    pub fn needs_keepalive_refresh(&self, now: DateTime<Utc>) -> bool {
        if !self.is_refreshable(now, 60) {
            return false;
        }
        if !self.is_access_token_valid(now, 300) {
            return true;
        }
        if now - self.updated_at >= chrono::Duration::hours(48) {
            return true;
        }
        self.refresh_expires_at.is_some_and(|t| t - now <= chrono::Duration::hours(72))
    }

    /// `redactedSummary`: never the tokens.
    pub fn redacted_summary(&self, now: DateTime<Utc>) -> Value {
        let iso = |d: &DateTime<Utc>| d.to_rfc3339_opts(SecondsFormat::Secs, true);
        let mut scopes = self.granted_scopes.clone();
        scopes.sort();
        let mut out = json!({
            "app_id": self.app_id,
            "domain": domain_raw(&self.domain),
            "open_id": self.open_id,
            "granted_scopes": scopes,
            "granted_scopes_count": self.granted_scopes.len(),
            "expires_at": iso(&self.expires_at),
            "access_valid": self.is_access_token_valid(now, 300),
            "refreshable": self.is_refreshable(now, 300),
            "updated_at": iso(&self.updated_at),
        });
        if let Some(name) = self.user_name.as_deref().filter(|n| !n.is_empty()) {
            out["user_name"] = json!(name);
        }
        if let Some(t) = &self.refresh_expires_at {
            out["refresh_expires_at"] = json!(iso(t));
        }
        out
    }
}

/// The vault file (`VaultDocument`).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct VaultDocument {
    #[serde(default = "one")]
    pub format: i64,
    #[serde(default)]
    pub records: BTreeMap<String, UserOAuthRecord>,
    #[serde(default)]
    pub epochs: BTreeMap<String, u64>,
}

fn one() -> i64 {
    1
}

/// `SaveOutcome`.
#[derive(Debug, Clone, PartialEq)]
pub enum SaveOutcome {
    Saved(UserOAuthRecord),
    Revoked,
    ScopeDowngrade(Vec<String>),
    Superseded(UserOAuthRecord),
}

/// `FeishuUserOAuthStore`: in memory with no path (tests).
pub struct UserOAuthStore {
    path: Option<PathBuf>,
    doc: VaultDocument,
}

pub fn record_key(app_id: &str, open_id: &str) -> String {
    format!("{}:{}", app_id.trim(), open_id.trim())
}

impl UserOAuthStore {
    pub fn open(path: Option<PathBuf>) -> Self {
        let doc = path.as_deref().and_then(load_vault).unwrap_or_default();
        Self { path, doc }
    }

    pub fn is_empty(&self) -> bool {
        self.doc.records.is_empty() && self.doc.epochs.is_empty()
    }

    pub fn auth_epoch(&self, app_id: &str, open_id: &str) -> u64 {
        self.doc.epochs.get(&record_key(app_id, open_id)).copied().unwrap_or(0)
    }

    pub fn record(&self, app_id: &str, domain: FeishuDomain, open_id: &str) -> Option<UserOAuthRecord> {
        let (app, open) = (app_id.trim(), open_id.trim());
        if app.is_empty() || open.is_empty() {
            return None;
        }
        self.doc
            .records
            .get(&record_key(app, open))
            .filter(|r| r.app_id == app && r.domain == domain && r.open_id == open)
            .cloned()
    }

    /// The app's records, newest first.
    pub fn list(&self, app_id: &str, domain: FeishuDomain) -> Vec<UserOAuthRecord> {
        let app = app_id.trim();
        if app.is_empty() {
            return Vec::new();
        }
        let mut out: Vec<UserOAuthRecord> =
            self.doc.records.values().filter(|r| r.app_id == app && r.domain == domain).cloned().collect();
        out.sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
        out
    }

    pub fn save(
        &mut self,
        record: UserOAuthRecord,
        expected_epoch: u64,
        expected_previous: Option<&UserOAuthRecord>,
        allow_scope_narrowing: bool,
    ) -> SaveOutcome {
        let key = record_key(&record.app_id, &record.open_id);
        if self.doc.epochs.get(&key).copied().unwrap_or(0) != expected_epoch {
            return SaveOutcome::Revoked;
        }
        let current = self.doc.records.get(&key).cloned();
        if let Some(previous) = expected_previous {
            let Some(current) = &current else { return SaveOutcome::Revoked };
            if current.access_token != previous.access_token
                || current.refresh_token != previous.refresh_token
                || current.expires_at != previous.expires_at
            {
                return SaveOutcome::Superseded(current.clone());
            }
        }
        if !allow_scope_narrowing {
            if let Some(current) = current.as_ref().filter(|c| c.domain == record.domain) {
                let next = record.granted_scope_set();
                let dropped: Vec<String> = current.granted_scope_set().into_iter().filter(|s| !next.contains(s)).collect();
                if !dropped.is_empty() {
                    return SaveOutcome::ScopeDowngrade(dropped);
                }
            }
        }
        self.doc.records.insert(key, record.clone());
        self.persist();
        SaveOutcome::Saved(record)
    }

    /// Removes the record and bumps the epoch (a flow in progress can no longer save).
    pub fn revoke(&mut self, app_id: &str, domain: FeishuDomain, open_id: &str) -> bool {
        let key = record_key(app_id, open_id);
        let epoch = self.doc.epochs.entry(key.clone()).or_insert(0);
        *epoch = epoch.wrapping_add(1);
        let removed = match self.doc.records.get(&key) {
            Some(existing) if existing.domain == domain => {
                self.doc.records.remove(&key);
                true
            }
            _ => false,
        };
        self.persist();
        removed
    }

    /// The app's vault, taken once while the server has none.
    pub fn import(&mut self, doc: VaultDocument) -> bool {
        if !self.is_empty() {
            return false;
        }
        self.doc = doc;
        self.persist();
        true
    }

    fn persist(&self) {
        let Some(path) = &self.path else { return };
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
            }
        }
        let mut doc = self.doc.clone();
        doc.format = 1;
        match serde_json::to_vec(&doc) {
            Ok(raw) => {
                if let Err(err) = crate::private_file::write_private_file(path, &raw) {
                    warn!(error = %err, "could not save the Feishu user OAuth vault");
                }
            }
            Err(err) => warn!(error = %err, "could not encode the Feishu user OAuth vault"),
        }
    }
}

/// The vault at `path`: a regular file only (a symlink is not followed).
fn load_vault(path: &Path) -> Option<VaultDocument> {
    let meta = std::fs::symlink_metadata(path).ok()?;
    if !meta.file_type().is_file() {
        return None;
    }
    serde_json::from_slice(&std::fs::read(path).ok()?).ok()
}

/// `FeishuUserOAuthError`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OAuthError {
    PrivilegedScope,
    NotConfigured,
    MissingOwnerOpenId,
    NotAuthorized,
    MissingScopes(Vec<String>),
    InvalidState,
    StateExpired,
    TokenExchangeFailed(String),
    UserInfoFailed(String),
    RevokedDuringFlow,
    ScopeDowngrade(Vec<String>),
}

impl std::fmt::Display for OAuthError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let text = match self {
            Self::PrivilegedScope => l("Use fugue feishu user-send auth login for personal sending. Revoke any ordinary grant with send-as-user access."),
            Self::NotConfigured => l("Feishu App ID and App Secret are required."),
            Self::MissingOwnerOpenId => l("No paired Feishu owner Open ID is known yet. Send a DM to the bot or pass --open-id."),
            Self::NotAuthorized => l("No valid Feishu user OAuth token is available. Authorize via /auth login or fugue feishu auth login."),
            Self::MissingScopes(s) => lf!("Stored Feishu user OAuth token is missing required scope(s): %@", s.join(" ")),
            Self::InvalidState => l("OAuth callback state does not match any pending authorization."),
            Self::StateExpired => l("OAuth authorization link has expired. Please start a new authorization."),
            Self::TokenExchangeFailed(d) => lf!("Feishu OAuth token request failed: %@", d.as_str()),
            Self::UserInfoFailed(d) => lf!("Could not verify the authorizing Feishu user: %@", d.as_str()),
            Self::RevokedDuringFlow => l("Authorization was revoked while in progress; token was not saved."),
            Self::ScopeDowngrade(s) => lf!("Refused to save new token because it would drop existing scope(s): %@", s.join(" ")),
        };
        f.write_str(&crate::redact::redact_secrets(&text))
    }
}

/// `FeishuOAuthTokenResponse`.
#[derive(Debug, Clone, PartialEq)]
pub struct TokenResponse {
    pub access_token: String,
    pub refresh_token: String,
    pub token_type: String,
    pub expires_in: i64,
    pub refresh_expires_in: Option<i64>,
    pub scope: String,
}

/// `FeishuOAuthUserInfo`.
#[derive(Debug, Clone, PartialEq)]
pub struct UserInfo {
    pub open_id: String,
    pub name: Option<String>,
}

/// `FeishuUserOAuthTransport`: Feishu's OAuth endpoints (a fake in tests).
pub trait OAuthTransport: Send + Sync + 'static {
    fn exchange_code<'a>(
        &'a self,
        code: &'a str,
        redirect_uri: &'a str,
        code_verifier: &'a str,
        app_id: &'a str,
        app_secret: &'a str,
        domain: FeishuDomain,
    ) -> BoxFuture<'a, Result<TokenResponse, OAuthError>>;
    fn refresh<'a>(&'a self, refresh_token: &'a str, app_id: &'a str, app_secret: &'a str, domain: FeishuDomain)
        -> BoxFuture<'a, Result<TokenResponse, OAuthError>>;
    fn user_info<'a>(&'a self, access_token: &'a str, domain: FeishuDomain) -> BoxFuture<'a, Result<UserInfo, OAuthError>>;
}

/// `FeishuUserOAuthHTTPTransport`.
pub struct HttpOAuthTransport(pub reqwest::Client);

impl HttpOAuthTransport {
    async fn post_token(&self, domain: FeishuDomain, payload: Value) -> Result<TokenResponse, OAuthError> {
        let url = format!("{}/open-apis/authen/v2/oauth/token", domain.api_base_url());
        let resp = self
            .0
            .post(url)
            .timeout(Duration::from_secs(15))
            .json(&payload)
            .send()
            .await
            .map_err(|e| OAuthError::TokenExchangeFailed(e.to_string()))?;
        let status = resp.status();
        let json: Value = resp.json().await.unwrap_or(Value::Null);
        parse_token_response(status.as_u16(), &json)
    }
}

/// `postTokenRequest`'s reading of Feishu's answer.
pub fn parse_token_response(status: u16, json: &Value) -> Result<TokenResponse, OAuthError> {
    if let Some(err) = json.get("error").and_then(Value::as_str).filter(|e| !e.is_empty()) {
        let desc = json.get("error_description").and_then(Value::as_str).unwrap_or(err);
        return Err(OAuthError::TokenExchangeFailed(desc.to_string()));
    }
    if !(200..300).contains(&status) {
        let msg = json.get("msg").and_then(Value::as_str).map(String::from).unwrap_or_else(|| format!("HTTP {status}"));
        return Err(OAuthError::TokenExchangeFailed(msg));
    }
    let Some(access) = json.get("access_token").and_then(Value::as_str).filter(|t| !t.is_empty()) else {
        let msg = json.get("msg").and_then(Value::as_str).unwrap_or("Missing access_token");
        return Err(OAuthError::TokenExchangeFailed(msg.to_string()));
    };
    let num = |k: &str| json.get(k).and_then(Value::as_f64);
    Ok(TokenResponse {
        access_token: access.to_string(),
        refresh_token: json.get("refresh_token").and_then(Value::as_str).unwrap_or("").to_string(),
        token_type: json.get("token_type").and_then(Value::as_str).unwrap_or("Bearer").to_string(),
        expires_in: (num("expires_in").unwrap_or(7200.0) as i64).max(60),
        refresh_expires_in: num("refresh_token_expires_in").filter(|v| *v > 0.0).map(|v| v as i64),
        scope: json.get("scope").and_then(Value::as_str).unwrap_or("").to_string(),
    })
}

impl OAuthTransport for HttpOAuthTransport {
    fn exchange_code<'a>(
        &'a self,
        code: &'a str,
        redirect_uri: &'a str,
        code_verifier: &'a str,
        app_id: &'a str,
        app_secret: &'a str,
        domain: FeishuDomain,
    ) -> BoxFuture<'a, Result<TokenResponse, OAuthError>> {
        let mut payload = json!({
            "grant_type": "authorization_code", "code": code, "client_id": app_id,
            "client_secret": app_secret, "redirect_uri": redirect_uri,
        });
        if !code_verifier.is_empty() {
            payload["code_verifier"] = json!(code_verifier);
        }
        Box::pin(self.post_token(domain, payload))
    }
    fn refresh<'a>(&'a self, refresh_token: &'a str, app_id: &'a str, app_secret: &'a str, domain: FeishuDomain)
        -> BoxFuture<'a, Result<TokenResponse, OAuthError>> {
        let payload = json!({
            "grant_type": "refresh_token", "refresh_token": refresh_token,
            "client_id": app_id, "client_secret": app_secret,
        });
        Box::pin(self.post_token(domain, payload))
    }
    fn user_info<'a>(&'a self, access_token: &'a str, domain: FeishuDomain) -> BoxFuture<'a, Result<UserInfo, OAuthError>> {
        Box::pin(async move {
            let url = format!("{}/open-apis/authen/v1/user_info", domain.api_base_url());
            let resp = self
                .0
                .get(url)
                .bearer_auth(access_token)
                .timeout(Duration::from_secs(12))
                .send()
                .await
                .map_err(|e| OAuthError::UserInfoFailed(e.to_string()))?;
            let status = resp.status().as_u16();
            if !(200..300).contains(&status) {
                return Err(OAuthError::UserInfoFailed(format!("HTTP {status}")));
            }
            let json: Value = resp.json().await.map_err(|_| OAuthError::UserInfoFailed("Invalid JSON".into()))?;
            let code = json.get("code").and_then(Value::as_i64).unwrap_or(-1);
            let open_id = json.pointer("/data/open_id").and_then(Value::as_str).map(str::trim).unwrap_or("");
            if code != 0 || !open_id.starts_with("ou_") {
                let msg = json.get("msg").and_then(Value::as_str).map(String::from).unwrap_or_else(|| format!("code {code}"));
                return Err(OAuthError::UserInfoFailed(msg));
            }
            let name = json.pointer("/data/name").and_then(Value::as_str).map(str::trim).filter(|n| !n.is_empty()).map(String::from);
            Ok(UserInfo { open_id: open_id.to_string(), name })
        })
    }
}

/// A started authorization waiting for its callback (`PendingAuthorization`).
#[derive(Debug, Clone)]
struct Pending {
    code_verifier: String,
    redirect_uri: String,
    app_id: String,
    app_secret: String,
    domain: FeishuDomain,
    requester_open_id: String,
    auth_epoch: u64,
    send_generation: Option<u64>,
    requested_scopes: Vec<String>,
    expires_at: DateTime<Utc>,
}

/// `EnsureResult`.
#[derive(Debug, Clone, PartialEq)]
pub enum EnsureResult {
    Reused(UserOAuthRecord),
    Refreshed(UserOAuthRecord),
    AuthorizationRequired {
        auth_url: String,
        state: String,
        redirect_uri: String,
        requested_scopes: Vec<String>,
        missing_scopes: Vec<String>,
        expires_at: DateTime<Utc>,
    },
}

/// `CallbackOutcome`.
#[derive(Debug, Clone, PartialEq)]
pub struct CallbackOutcome {
    pub ok: bool,
    pub message: String,
    pub record: Option<UserOAuthRecord>,
    pub warning: Option<String>,
}

impl CallbackOutcome {
    fn failed(err: OAuthError) -> Self {
        Self { ok: false, message: err.to_string(), record: None, warning: None }
    }
}

/// The server's user OAuth: the vault, the pending authorizations, the loopback listener and the
/// keepalive.
pub struct UserOAuthState {
    flights: RefreshFlightTable,
    store: Mutex<UserOAuthStore>,
    pending: Mutex<HashMap<String, Pending>>,
    transport: RwLock<Arc<dyn OAuthTransport>>,
    loopback: Mutex<Option<(u16, JoinHandle<()>)>>,
    keepalive: Mutex<Option<JoinHandle<()>>>,
    revision: AtomicU64,
    /// Off in tests: no listener is bound.
    loopback_enabled: AtomicBool,
    /// The clock (tests move it).
    now_override: Mutex<Option<DateTime<Utc>>>,
}

impl UserOAuthState {
    pub fn new(state_dir: &Path, http: reqwest::Client) -> Self {
        Self::with_store(UserOAuthStore::open(Some(vault_path(state_dir))), Arc::new(HttpOAuthTransport(http)))
    }

    pub fn with_store(store: UserOAuthStore, transport: Arc<dyn OAuthTransport>) -> Self {
        Self {
            flights: Mutex::default(),
            store: Mutex::new(store),
            pending: Mutex::new(HashMap::new()),
            transport: RwLock::new(transport),
            loopback: Mutex::new(None),
            keepalive: Mutex::new(None),
            revision: AtomicU64::new(1),
            loopback_enabled: AtomicBool::new(true),
            now_override: Mutex::new(None),
        }
    }

    pub(super) async fn refresh_flight(&self, rec: &UserOAuthRecord) -> tokio::sync::OwnedMutexGuard<()> {
        let flight = self.flights.lock().entry((rec.app_id.clone(), rec.open_id.clone()))
            .or_default().clone();
        flight.lock_owned().await
    }

    pub(super) fn now(&self) -> DateTime<Utc> {
        self.now_override.lock().unwrap_or_else(Utc::now)
    }

    pub(super) fn bump(&self) {
        self.revision.fetch_add(1, Ordering::Relaxed);
    }

    pub fn revision(&self) -> u64 {
        self.revision.load(Ordering::Relaxed)
    }

    /// Tests: Feishu's OAuth endpoints, the clock, no listener.
    pub fn set_transport(&self, transport: Arc<dyn OAuthTransport>) {
        *self.transport.write() = transport;
    }
    pub fn set_now(&self, now: Option<DateTime<Utc>>) {
        *self.now_override.lock() = now;
    }
    pub fn set_loopback_enabled(&self, enabled: bool) {
        self.loopback_enabled.store(enabled, Ordering::Relaxed);
    }

    fn stop_loopback(&self) {
        if let Some((_, task)) = self.loopback.lock().take() {
            task.abort();
        }
    }

    pub(super) fn cancel_send_logins(&self) {
        let mut pending = self.pending.lock();
        let count = pending.len();
        pending.retain(|_, p| p.send_generation.is_none());
        if count != 0 && pending.is_empty() { self.stop_loopback(); }
    }

    pub fn stop_all(&self) {
        self.stop_loopback();
        if let Some(task) = self.keepalive.lock().take() {
            task.abort();
        }
        self.pending.lock().clear();
    }
}

/// `<state>/secrets/feishu-user-oauth.json`.
pub fn vault_path(state_dir: &Path) -> PathBuf {
    state_dir.join("secrets").join("feishu-user-oauth.json")
}

/// `parseScopeList`: split on whitespace and commas, blanks and repeats dropped.
pub fn parse_scope_list(raw: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for part in raw.split(|c: char| c.is_whitespace() || c == ',') {
        let t = part.trim();
        if !t.is_empty() && !out.iter().any(|o| o == t) {
            out.push(t.to_string());
        }
    }
    out
}

fn normalize_scopes(scopes: &[String]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for s in scopes {
        for item in parse_scope_list(s) {
            if !out.contains(&item) {
                out.push(item);
            }
        }
    }
    out
}

/// `isCallbackURL`.
pub fn is_callback_url(text: &str) -> bool {
    let t = text.trim();
    t.starts_with("http://127.0.0.1") && t.contains("code=") && t.contains("state=")
}

/// `clampedPort`.
pub fn clamped_port(raw: i64) -> u16 {
    if raw == 0 {
        return DEFAULT_CALLBACK_PORT;
    }
    raw.clamp(1024, 65535) as u16
}

/// `redirectURI(port:)`.
pub fn redirect_uri(port: u16) -> String {
    format!("http://127.0.0.1:{port}{CALLBACK_PATH}")
}

/// `accountsBase(for:)`.
pub fn accounts_base(domain: &FeishuDomain) -> &'static str {
    match domain {
        FeishuDomain::Feishu => "https://accounts.feishu.cn",
        FeishuDomain::Lark => "https://accounts.larksuite.com",
    }
}

fn base64_url(bytes: &[u8]) -> String {
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes)
}

/// `pkceChallengeS256`.
pub fn pkce_challenge_s256(verifier: &str) -> String {
    base64_url(&Sha256::digest(verifier.as_bytes()))
}

fn random_bytes(n: usize) -> Vec<u8> {
    use rand::RngCore;
    let mut bytes = vec![0u8; n];
    rand::rng().fill_bytes(&mut bytes);
    bytes
}

/// A query value as `URLComponents` encodes it (space as `%20`; `:` and `/` kept).
fn encode_query_value(raw: &str) -> String {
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

fn decode_query_value(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'%' if i + 2 < bytes.len() + 0 && i + 2 <= bytes.len() - 1 => {
                match u8::from_str_radix(std::str::from_utf8(&bytes[i + 1..i + 3]).unwrap_or(""), 16) {
                    Ok(v) => {
                        out.push(v);
                        i += 3;
                    }
                    Err(_) => {
                        out.push(b'%');
                        i += 1;
                    }
                }
            }
            b'+' => {
                out.push(b'+');
                i += 1;
            }
            other => {
                out.push(other);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// The `code` and `state` of a callback URL.
fn callback_params(raw_url: &str) -> Option<(String, String)> {
    let query = raw_url.trim().split_once('?')?.1;
    let query = query.split('#').next().unwrap_or("");
    let mut code = String::new();
    let mut state = String::new();
    for pair in query.split('&') {
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        match k {
            "code" if code.is_empty() => code = decode_query_value(v).trim().to_string(),
            "state" if state.is_empty() => state = decode_query_value(v).trim().to_string(),
            _ => {}
        }
    }
    (!code.is_empty() && !state.is_empty()).then_some((code, state))
}

fn html_escape(raw: &str) -> String {
    raw.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;")
}

/// The loopback listener's page (`writeHTMLResponse`).
fn html_response(ok: bool, message: &str) -> String {
    let (status, title) =
        if ok { ("200 OK", "Feishu Authorization Complete") } else { ("400 Bad Request", "Feishu Authorization Failed") };
    let body = format!(
        "<!DOCTYPE html>\n<html lang=\"en\">\n<head><meta charset=\"utf-8\"><title>{t}</title>\n<style>body{{font-family:-apple-system,BlinkMacSystemFont,sans-serif;max-width:520px;margin:64px auto;padding:0 20px;color:#1c1f24;}}\nh2{{font-size:20px;margin-bottom:12px;}}p{{line-height:1.6;color:#4b5563;white-space:pre-line;}}</style></head>\n<body><h2>{t}</h2><p>{m}</p><p>You can close this tab and return to Fugue.</p></body>\n</html>",
        t = html_escape(title),
        m = html_escape(message)
    );
    format!(
        "HTTP/1.1 {status}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )
}

impl FeishuService {
    /// The hosted user OAuth (tests replace its transport and clock).
    pub fn user_oauth(&self) -> &UserOAuthState {
        &self.user_oauth
    }

    fn oauth_settings(&self) -> (FeishuConfigDto, BridgeSettings) {
        let cfg = self.get_config();
        let settings = BridgeSettings::from_config(&cfg);
        (cfg, settings)
    }

    /// `resolvedOpenID`: the explicit id, else the owner, else an `open_id` target.
    pub(crate) fn oauth_resolved_open_id(&self, explicit: Option<&str>) -> String {
        if let Some(e) = explicit.map(str::trim).filter(|e| !e.is_empty()) {
            return e.to_string();
        }
        let cfg = self.get_config();
        super::settings::effective_owner_open_id(&cfg)
    }

    /// The callback port the settings ask for.
    fn oauth_port(&self) -> u16 {
        clamped_port(i64::from(self.oauth_settings().1.user_oauth_callback_port))
    }

    /// `ensureAuthorized`: reuse a token that covers the scopes (refreshing it when needed),
    /// else start an authorization for the union of the granted, default and requested scopes.
    pub async fn oauth_ensure_authorized(
        self: &Arc<Self>,
        requested: &[String],
        open_id: Option<&str>,
        force_reauth: bool,
    ) -> Result<EnsureResult, OAuthError> {
        let cfg = self.get_config();
        let (app_id, app_secret) = (cfg.app_id.trim().to_string(), cfg.app_secret.trim().to_string());
        if app_id.is_empty() || app_secret.is_empty() {
            return Err(OAuthError::NotConfigured);
        }
        let open_id = self.oauth_resolved_open_id(open_id);
        if open_id.is_empty() {
            return Err(OAuthError::MissingOwnerOpenId);
        }
        let oauth = &self.user_oauth;
        let domain = cfg.domain.clone();
        let requested = normalize_scopes(requested);
        let now = oauth.now();
        let existing = oauth.store.lock().record(&app_id, domain.clone(), &open_id);
        if privileged(&requested) || existing.as_ref().is_some_and(|r| privileged(&r.granted_scopes)) {
            return Err(OAuthError::PrivilegedScope);
        }
        let missing: Vec<String> = match &existing {
            Some(rec) => {
                let granted = rec.granted_scope_set();
                requested.iter().filter(|s| !granted.contains(*s)).cloned().collect()
            }
            None => requested.clone(),
        };
        if !force_reauth && missing.is_empty() {
            if let Some(rec) = &existing {
                if rec.is_access_token_valid(now, 300) {
                    return Ok(EnsureResult::Reused(rec.clone()));
                }
                if rec.is_refreshable(now, 300) {
                    if let Ok(refreshed) = self.oauth_refresh_record(rec, &app_secret).await {
                        let granted = refreshed.granted_scope_set();
                        if requested.iter().all(|s| granted.contains(s)) {
                            return Ok(EnsureResult::Refreshed(refreshed));
                        }
                    }
                }
            }
        }
        let mut union: std::collections::BTreeSet<String> = DEFAULT_SCOPES.iter().map(|s| s.to_string()).collect();
        if let Some(rec) = &existing {
            union.extend(rec.granted_scope_set());
        }
        union.extend(requested.iter().cloned());
        union.insert("offline_access".into());
        let scopes: Vec<String> = union.into_iter().collect();

        let epoch = oauth.store.lock().auth_epoch(&app_id, &open_id);
        self.begin_oauth(&cfg, open_id, scopes, missing, epoch, None).await
    }

    pub(super) async fn begin_oauth(self: &Arc<Self>, cfg: &FeishuConfigDto, open_id: String, scopes: Vec<String>,
        missing: Vec<String>, epoch: u64, send_generation: Option<u64>) -> Result<EnsureResult, OAuthError> {
        let oauth = &self.user_oauth;
        let now = oauth.now();
        let app_id = cfg.app_id.trim().to_string();
        let app_secret = cfg.app_secret.trim().to_string();
        let domain = cfg.domain.clone();
        let redirect = self.oauth_start_loopback(self.oauth_port()).await;
        let state: String = random_bytes(32).iter().map(|b| format!("{b:02x}")).collect();
        let verifier = base64_url(&random_bytes(32));
        let challenge = pkce_challenge_s256(&verifier);
        let expires_at = now + chrono::Duration::from_std(PENDING_TTL).unwrap_or_default();
        {
            let mut pending = oauth.pending.lock();
            if send_generation.is_some_and(|generation| generation != self.send_as_user.generation()) {
                if pending.is_empty() { oauth.stop_loopback(); }
                return Err(OAuthError::RevokedDuringFlow);
            }
            pending.retain(|_, p| p.expires_at > now);
            pending.insert(
                state.clone(),
                Pending {
                    code_verifier: verifier,
                    redirect_uri: redirect.clone(),
                    app_id: app_id.clone(),
                    app_secret,
                    domain: domain.clone(),
                    requester_open_id: open_id,
                    auth_epoch: epoch,
                    send_generation,
                    requested_scopes: scopes.clone(),
                    expires_at,
                },
            );
        }
        let query = [
            ("client_id", app_id.as_str()),
            ("redirect_uri", redirect.as_str()),
            ("response_type", "code"),
            ("scope", &scopes.join(" ")),
            ("state", state.as_str()),
            ("code_challenge", challenge.as_str()),
            ("code_challenge_method", "S256"),
        ]
        .iter()
        .map(|(k, v)| format!("{k}={}", encode_query_value(v)))
        .collect::<Vec<_>>()
        .join("&");
        let auth_url = format!("{}/open-apis/authen/v1/authorize?{query}", accounts_base(&domain));
        Ok(EnsureResult::AuthorizationRequired { auth_url, state, redirect_uri: redirect, requested_scopes: scopes, missing_scopes: missing, expires_at })
    }

    /// `refreshRecord`: a refreshed token saved over `existing` (or the newer one another
    /// refresh saved first).
    pub async fn oauth_refresh_record(&self, existing: &UserOAuthRecord, app_secret: &str) -> Result<UserOAuthRecord, OAuthError> {
        if existing.refresh_token.is_empty() {
            return Err(OAuthError::NotAuthorized);
        }
        let oauth = &self.user_oauth;
        let _flight = oauth.refresh_flight(existing).await;
        let (epoch, latest) = {
            let store = oauth.store.lock();
            let record = store.record(&existing.app_id, existing.domain.clone(), &existing.open_id)
                .ok_or(OAuthError::RevokedDuringFlow)?;
            (store.auth_epoch(&existing.app_id, &existing.open_id), record)
        };
        if privileged(&latest.granted_scopes) {
            return Err(OAuthError::PrivilegedScope);
        }
        if &latest != existing {
            return if latest.is_access_token_valid(oauth.now(), 300) { Ok(latest) } else { Err(OAuthError::NotAuthorized) };
        }
        let updated = self.rotate_oauth(existing, app_secret).await?;
        if privileged(&updated.granted_scopes) {
            return Err(OAuthError::PrivilegedScope);
        }
        let outcome = oauth.store.lock().save(updated, epoch, Some(existing), true);
        match outcome {
            SaveOutcome::Saved(saved) => {
                oauth.bump();
                Ok(saved)
            }
            SaveOutcome::Superseded(newer) => Ok(newer),
            SaveOutcome::Revoked => Err(OAuthError::RevokedDuringFlow),
            SaveOutcome::ScopeDowngrade(d) => Err(OAuthError::ScopeDowngrade(d)),
        }
    }

    pub(super) async fn rotate_oauth(&self, existing: &UserOAuthRecord, app_secret: &str) -> Result<UserOAuthRecord, OAuthError> {
        let oauth = &self.user_oauth;
        let transport = Arc::clone(&oauth.transport.read());
        let resp = transport.refresh(&existing.refresh_token, &existing.app_id, app_secret, existing.domain.clone()).await?;
        let now = oauth.now();
        let scopes = parse_scope_list(&resp.scope);
        Ok(UserOAuthRecord {
            app_id: existing.app_id.clone(),
            domain: existing.domain.clone(),
            open_id: existing.open_id.clone(),
            user_name: existing.user_name.clone(),
            access_token: resp.access_token,
            refresh_token: if resp.refresh_token.is_empty() { existing.refresh_token.clone() } else { resp.refresh_token },
            token_type: resp.token_type,
            expires_at: now + chrono::Duration::seconds(resp.expires_in),
            refresh_expires_at: resp.refresh_expires_in.map(|s| now + chrono::Duration::seconds(s)).or(existing.refresh_expires_at),
            granted_scopes: if scopes.is_empty() { existing.granted_scopes.clone() } else { scopes },
            updated_at: now,
        })
    }

    /// `resolveAccessToken`: a valid token covering `required` (refreshed when needed).
    pub async fn oauth_resolve_access_token(&self, open_id: Option<&str>, required: &[String]) -> Result<UserOAuthRecord, OAuthError> {
        let cfg = self.get_config();
        if cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
            return Err(OAuthError::NotConfigured);
        }
        let open_id = self.oauth_resolved_open_id(open_id);
        if open_id.is_empty() {
            return Err(OAuthError::MissingOwnerOpenId);
        }
        let existing = self.user_oauth.store.lock().record(cfg.app_id.trim(), cfg.domain.clone(), &open_id).ok_or(OAuthError::NotAuthorized)?;
        let required = normalize_scopes(required);
        if privileged(&existing.granted_scopes) || privileged(&required) {
            return Err(OAuthError::PrivilegedScope);
        }
        let missing = |rec: &UserOAuthRecord| -> Vec<String> {
            let granted = rec.granted_scope_set();
            required.iter().filter(|s| !granted.contains(*s)).cloned().collect()
        };
        let m = missing(&existing);
        if !m.is_empty() {
            return Err(OAuthError::MissingScopes(m));
        }
        let now = self.user_oauth.now();
        if existing.is_access_token_valid(now, 300) {
            return Ok(existing);
        }
        if !existing.is_refreshable(now, 300) {
            return Err(OAuthError::NotAuthorized);
        }
        let refreshed = self.oauth_refresh_record(&existing, cfg.app_secret.trim()).await?;
        let m = missing(&refreshed);
        if !m.is_empty() {
            return Err(OAuthError::MissingScopes(m));
        }
        Ok(refreshed)
    }

    /// `handleCallbackURL`: completes the pending authorization `state` names.
    pub async fn oauth_handle_callback(&self, raw_url: &str) -> CallbackOutcome {
        let Some((code, state)) = callback_params(raw_url) else { return CallbackOutcome::failed(OAuthError::InvalidState) };
        let oauth = &self.user_oauth;
        let pending = {
            let mut map = oauth.pending.lock();
            let found = map.remove(&state);
            if map.is_empty() {
                oauth.stop_loopback();
            }
            found
        };
        let Some(pending) = pending else { return CallbackOutcome::failed(OAuthError::InvalidState) };
        if oauth.now() > pending.expires_at {
            return CallbackOutcome::failed(OAuthError::StateExpired);
        }
        let transport = Arc::clone(&oauth.transport.read());
        let token = match transport
            .exchange_code(&code, &pending.redirect_uri, &pending.code_verifier, &pending.app_id, &pending.app_secret, pending.domain.clone())
            .await
        {
            Ok(t) => t,
            Err(_) if pending.send_generation.is_some() => return CallbackOutcome::failed(OAuthError::TokenExchangeFailed("Check the app’s user scopes and redirect URI.".into())),
            Err(err) => return CallbackOutcome::failed(err),
        };
        let user = match transport.user_info(&token.access_token, pending.domain.clone()).await {
            Ok(u) => u,
            Err(_) if pending.send_generation.is_some() => return CallbackOutcome::failed(OAuthError::UserInfoFailed("Identity check failed.".into())),
            Err(err) => return CallbackOutcome::failed(err),
        };
        let now = oauth.now();
        let record = UserOAuthRecord {
            app_id: pending.app_id.clone(),
            domain: pending.domain,
            open_id: user.open_id.clone(),
            user_name: user.name.clone(),
            access_token: token.access_token,
            refresh_token: token.refresh_token,
            token_type: token.token_type,
            expires_at: now + chrono::Duration::seconds(token.expires_in),
            refresh_expires_at: token.refresh_expires_in.map(|s| now + chrono::Duration::seconds(s)),
            granted_scopes: parse_scope_list(&token.scope),
            updated_at: now,
        };
        let same_user = user.open_id == pending.requester_open_id;
        if let Some(generation) = pending.send_generation {
            return self.complete_user_send_login(record, &pending.requester_open_id, pending.auth_epoch, generation);
        }
        if privileged(&record.granted_scopes) {
            return CallbackOutcome::failed(OAuthError::PrivilegedScope);
        }
        let outcome = {
            let mut store = oauth.store.lock();
            let epoch = if same_user { pending.auth_epoch } else { store.auth_epoch(&pending.app_id, &user.open_id) };
            store.save(record, epoch, None, false)
        };
        match outcome {
            SaveOutcome::Saved(saved) => {
                oauth.bump();
                let granted = saved.granted_scope_set();
                let missing: Vec<String> = pending.requested_scopes.iter().filter(|s| !granted.contains(*s)).cloned().collect();
                let mut warnings = Vec::new();
                if !same_user {
                    warnings.push(l("Authorized account differs from the requesting user; saved under the actual authorizing account."));
                }
                if !missing.is_empty() {
                    warnings.push(lf!("Feishu did not grant requested scope(s): %@", missing.join(" ")));
                }
                let who = saved.user_name.clone().unwrap_or_else(|| saved.open_id.clone());
                let message = lf!("Authorized Feishu user OAuth for %@ (%d scopes).", who, saved.granted_scopes.len());
                CallbackOutcome { ok: true, message, record: Some(saved), warning: (!warnings.is_empty()).then(|| warnings.join("\n")) }
            }
            SaveOutcome::Revoked => CallbackOutcome::failed(OAuthError::RevokedDuringFlow),
            SaveOutcome::ScopeDowngrade(d) => CallbackOutcome::failed(OAuthError::ScopeDowngrade(d)),
            SaveOutcome::Superseded(newer) => {
                CallbackOutcome { ok: true, message: l("Authorization already updated."), record: Some(newer), warning: None }
            }
        }
    }

    /// `revoke`: the stored token removed (and any authorization in flight for that person).
    pub fn oauth_revoke(&self, open_id: Option<&str>) -> bool {
        let cfg = self.get_config();
        let open_id = self.oauth_resolved_open_id(open_id);
        let app = cfg.app_id.trim().to_string();
        if app.is_empty() || open_id.is_empty() {
            return false;
        }
        let oauth = &self.user_oauth;
        let removed = oauth.store.lock().revoke(&app, cfg.domain.clone(), &open_id);
        {
            let mut pending = oauth.pending.lock();
            pending.retain(|_, p| p.send_generation.is_some() || p.requester_open_id != open_id || p.app_id != app);
            if pending.is_empty() {
                oauth.stop_loopback();
            }
        }
        oauth.bump();
        removed
    }

    /// `runKeepalivePass`: refreshes the records that need it; how many were refreshed. The
    /// keepalive runs whenever the bot is configured and on: it was a setting
    /// (`user_oauth_keepalive_enabled`), which is no longer read.
    pub async fn oauth_keepalive_pass(&self) -> usize {
        let (cfg, _) = self.oauth_settings();
        if !cfg.enabled || cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
            return 0;
        }
        let now = self.user_oauth.now();
        let records = self.user_oauth.store.lock().list(cfg.app_id.trim(), cfg.domain.clone());
        let mut refreshed = usize::from(self.keep_user_send_alive(&cfg).await);
        for rec in records.iter().filter(|r| r.needs_keepalive_refresh(now)) {
            if self.oauth_refresh_record(rec, cfg.app_secret.trim()).await.is_ok() {
                refreshed += 1;
            }
        }
        refreshed
    }

    /// Starts the keepalive while the bot is configured and on (stops it otherwise): a pass now,
    /// then every 6 hours.
    pub(crate) fn reconcile_oauth_keepalive(self: &Arc<Self>) {
        let (cfg, _) = self.oauth_settings();
        let wanted = cfg.enabled && !cfg.app_id.trim().is_empty() && !cfg.app_secret.trim().is_empty();
        let mut slot = self.user_oauth.keepalive.lock();
        if !wanted {
            if let Some(task) = slot.take() {
                task.abort();
            }
            return;
        }
        if slot.as_ref().is_some_and(|t| !t.is_finished()) || tokio::runtime::Handle::try_current().is_err() {
            return;
        }
        let weak = Arc::downgrade(self);
        *slot = Some(tokio::spawn(async move {
            loop {
                let Some(svc) = weak.upgrade() else { return };
                let n = svc.oauth_keepalive_pass().await;
                if n > 0 {
                    info!(refreshed = n, "Feishu user OAuth keepalive refreshed tokens");
                }
                drop(svc);
                tokio::time::sleep(KEEPALIVE_INTERVAL).await;
            }
        }));
    }

    /// `startLoopbackIfNeeded`: listens on `127.0.0.1:<port>` for the callback; the redirect URI
    /// (the configured port's even when the listener could not bind).
    async fn oauth_start_loopback(self: &Arc<Self>, port: u16) -> String {
        let oauth = &self.user_oauth;
        if !oauth.loopback_enabled.load(Ordering::Relaxed) || tokio::runtime::Handle::try_current().is_err() {
            return redirect_uri(port);
        }
        if let Some((bound, task)) = oauth.loopback.lock().as_ref() {
            if *bound == port && !task.is_finished() {
                return redirect_uri(port);
            }
        }
        oauth.stop_loopback();
        let listener = match tokio::net::TcpListener::bind(("127.0.0.1", port)).await {
            Ok(l) => l,
            Err(err) => {
                warn!(port, error = %err, "the Feishu OAuth callback listener could not bind");
                return redirect_uri(port);
            }
        };
        let bound = listener.local_addr().map(|a| a.port()).unwrap_or(port);
        let weak = Arc::downgrade(self);
        let task = tokio::spawn(async move {
            loop {
                let Ok((mut stream, _)) = listener.accept().await else { return };
                let weak = weak.clone();
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 8192];
                    let n = match tokio::time::timeout(Duration::from_secs(5), stream.read(&mut buf)).await {
                        Ok(Ok(n)) if n > 0 => n,
                        _ => return,
                    };
                    let request = String::from_utf8_lossy(&buf[..n]).into_owned();
                    let target = request.lines().next().and_then(|l| l.split(' ').nth(1)).unwrap_or("/").to_string();
                    let response = if !target.starts_with(CALLBACK_PATH) {
                        html_response(false, "Invalid Feishu OAuth callback path.").replacen("400 Bad Request", "404 Not Found", 1).replacen(
                            "Feishu Authorization Failed",
                            "Not Found",
                            2,
                        )
                    } else if let Some(svc) = weak.upgrade() {
                        let outcome = svc.oauth_handle_callback(&format!("http://127.0.0.1:{bound}{target}")).await;
                        let text = match &outcome.warning {
                            Some(w) => format!("{}\n{w}", outcome.message),
                            None => outcome.message.clone(),
                        };
                        html_response(outcome.ok, &text)
                    } else {
                        html_response(false, "Fugue is closing")
                    };
                    let _ = tokio::time::timeout(Duration::from_secs(5), stream.write_all(response.as_bytes())).await;
                    let _ = stream.shutdown().await;
                });
            }
        });
        *oauth.loopback.lock() = Some((bound, task));
        redirect_uri(bound)
    }

    /// The vault's records for the configured bot (status and Settings).
    pub fn oauth_status(&self, open_id: Option<&str>) -> Value {
        let (cfg, settings) = self.oauth_settings();
        let now = self.user_oauth.now();
        let resolved = self.oauth_resolved_open_id(open_id);
        let store = self.user_oauth.store.lock();
        let mut records = store.list(cfg.app_id.trim(), cfg.domain.clone());
        records.retain(|r| !privileged(&r.granted_scopes));
        let target = records.iter().find(|r| resolved.is_empty() || r.open_id == resolved);
        let mut out = json!({
            "authorized": target.is_some_and(|r| r.is_access_token_valid(now, 300) || r.is_refreshable(now, 300)),
            // Always on; the field stays for the CLI and clients that print it.
            "keepalive_enabled": true,
            "redirect_uri": redirect_uri(clamped_port(i64::from(settings.user_oauth_callback_port))),
            "authorized_users_count": records.len(),
            "users": records.iter().map(|r| r.redacted_summary(now)).collect::<Vec<_>>(),
            "revision": self.user_oauth.revision(),
        });
        if let Some(t) = target {
            out["account"] = t.redacted_summary(now);
        }
        out
    }

    /// `fugue feishu auth …` (`handleCLI`).
    pub async fn handle_auth_cli(self: &Arc<Self>, args: &Value) -> Result<Value, CliFailure> {
        let s = |k: &str| args.get(k).and_then(Value::as_str).map(str::trim).filter(|v| !v.is_empty()).map(String::from);
        let action = s("auth_action").unwrap_or_else(|| "status".into()).to_lowercase();
        let open_id = s("open_id");
        let scope = s("scope").unwrap_or_default();
        let force = args.get("force").and_then(Value::as_bool).unwrap_or(false);
        let now = self.user_oauth.now();
        let bad = |e: OAuthError| match e {
            OAuthError::PrivilegedScope => CliFailure::new(e.to_string(), "permission_denied"),
            _ => CliFailure::new(crate::redact::redact_secrets(&e.to_string()), "internal_error"),
        };
        if matches!(action.as_str(), "login" | "request") && privileged(&parse_scope_list(&scope)) {
            return Err(CliFailure::new(OAuthError::PrivilegedScope.to_string(), "bad_request"));
        }
        match action.as_str() {
            "status" => {
                let mut status = self.oauth_status(open_id.as_deref());
                if let Some(map) = status.as_object_mut() {
                    map.remove("revision");
                }
                Ok(status)
            }
            "login" | "request" => match self.oauth_ensure_authorized(&parse_scope_list(&scope), open_id.as_deref(), force).await.map_err(bad)? {
                EnsureResult::Reused(rec) => Ok(json!({ "status": "reused", "authorized": true, "account": rec.redacted_summary(now) })),
                EnsureResult::Refreshed(rec) => Ok(json!({ "status": "refreshed", "authorized": true, "account": rec.redacted_summary(now) })),
                EnsureResult::AuthorizationRequired { auth_url, redirect_uri, requested_scopes, missing_scopes, expires_at, .. } => Ok(json!({
                    "status": "authorization_required",
                    "authorized": false,
                    "auth_url": auth_url,
                    "redirect_uri": redirect_uri,
                    "requested_scopes": requested_scopes,
                    "missing_scopes": missing_scopes,
                    "expires_at": expires_at.to_rfc3339_opts(SecondsFormat::Secs, true),
                })),
            },
            "callback" => {
                let url = s("callback_url").ok_or_else(|| CliFailure::new("Provide the OAuth callback URL", "bad_request"))?;
                let outcome = self.oauth_handle_callback(&url).await;
                if !outcome.ok {
                    return Err(CliFailure::new(outcome.message, "bad_request"));
                }
                let mut out = json!({ "status": "authorized", "message": outcome.message });
                if let Some(w) = outcome.warning {
                    out["warning"] = json!(w);
                }
                if let Some(rec) = outcome.record {
                    out["account"] = rec.redacted_summary(self.user_oauth.now());
                }
                Ok(out)
            }
            "refresh" => {
                let cfg = self.get_config();
                if cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
                    return Err(CliFailure::new(OAuthError::NotConfigured.to_string(), "permission_denied"));
                }
                let who = self.oauth_resolved_open_id(open_id.as_deref());
                let existing = self
                    .user_oauth
                    .store
                    .lock()
                    .record(cfg.app_id.trim(), cfg.domain.clone(), &who)
                    .ok_or_else(|| CliFailure::new(OAuthError::NotAuthorized.to_string(), "not_found"))?;
                let updated = self.oauth_refresh_record(&existing, cfg.app_secret.trim()).await.map_err(bad)?;
                Ok(json!({ "status": "refreshed", "authorized": true, "account": updated.redacted_summary(self.user_oauth.now()) }))
            }
            "revoke" => {
                let removed = self.oauth_revoke(open_id.as_deref());
                Ok(json!({ "status": if removed { "revoked" } else { "not_found" }, "revoked": removed }))
            }
            "token" => {
                let rec = self.oauth_resolve_access_token(open_id.as_deref(), &parse_scope_list(&scope)).await.map_err(bad)?;
                if privileged(&rec.granted_scopes) {
                    return Err(bad(OAuthError::PrivilegedScope));
                }
                let mut scopes = rec.granted_scopes.clone();
                scopes.sort();
                Ok(json!({
                    "access_token": rec.access_token,
                    "token_type": rec.token_type,
                    "open_id": rec.open_id,
                    "expires_at": rec.expires_at.to_rfc3339_opts(SecondsFormat::Secs, true),
                    "granted_scopes": scopes,
                }))
            }
            _ => Err(CliFailure::new("Use fugue feishu auth status|login|request|refresh|revoke|token|callback", "bad_request")),
        }
    }

    /// `feishu.oauth.import {vault}`: the app's vault, taken once while the server has none.
    pub fn oauth_import(&self, params: &Value) -> Result<Value> {
        let raw = params.get("vault").cloned().unwrap_or(Value::Null);
        let mut doc: VaultDocument = if raw.is_null() { VaultDocument::default() } else { serde_json::from_value(raw)? };
        // Never relabel a privileged grant by merely dropping its sending scope.
        doc.records.retain(|_, r| !privileged(&r.granted_scopes));
        let count = doc.records.len();
        let imported = self.user_oauth.store.lock().import(doc);
        if imported {
            self.user_oauth.bump();
        }
        Ok(json!({ "imported": imported, "records": if imported { count } else { 0 } }))
    }

    /// The owner's `/auth …` (or a pasted callback link) in a direct message, or a group message
    /// that mentions the bot: its arguments (`None` for a callback link).
    pub(crate) fn auth_command(&self, msg: &FeishuInboundMessage) -> Option<AuthCommand> {
        if !msg.sender_type.is_empty() && msg.sender_type != "user" {
            return None;
        }
        let cfg = self.get_config();
        let owner = super::settings::effective_owner_open_id(&cfg);
        if owner.is_empty() || owner != msg.sender_open_id.trim() {
            return None;
        }
        let bot = self.bot_identity_for_auth();
        let text = super::auth::sanitize_inbound_message_text(msg, &bot);
        let command = if let Some(args) = super::slash::parse_auth_command_args(&text) {
            AuthCommand::Command(args)
        } else if is_callback_url(&text) {
            AuthCommand::CallbackPaste(text)
        } else {
            return None;
        };
        let direct = msg.chat_type.trim().is_empty() || msg.chat_type == "p2p";
        (direct || super::auth::is_bot_mentioned(msg, &bot)).then_some(command)
    }

    /// `FeishuUserOAuthCommandHandler`.
    pub(crate) async fn handle_auth_command(self: &Arc<Self>, msg: &FeishuInboundMessage, command: AuthCommand) {
        let title = format!("🔐 {}", l("User OAuth"));
        let args = match command {
            AuthCommand::CallbackPaste(url) => {
                let outcome = self.oauth_handle_callback(&url).await;
                let body = match &outcome.warning {
                    Some(w) => format!("{}\n\n⚠️ {w}", outcome.message),
                    None => outcome.message.clone(),
                };
                let (t, tag, color) = if outcome.ok {
                    (format!("✅ {}", l("User OAuth")), l("Authorized"), "green")
                } else {
                    (format!("⚠️ {}", l("User OAuth")), l("Failed"), "red")
                };
                self.reply_status_card(msg, &t, &tag, color, &body).await;
                return;
            }
            AuthCommand::Command(args) => args,
        };
        let sub = args.first().map(|s| s.to_lowercase()).unwrap_or_else(|| "status".into());
        let rest: Vec<String> = args.iter().skip(1).cloned().collect();
        let owner = if msg.sender_open_id.is_empty() { self.oauth_resolved_open_id(None) } else { msg.sender_open_id.clone() };
        let cfg = self.get_config();
        match sub.as_str() {
            "status" => {
                let now = self.user_oauth.now();
                let record = self.user_oauth.store.lock().record(cfg.app_id.trim(), cfg.domain.clone(), &owner);
                match record.filter(|r| !privileged(&r.granted_scopes) && (r.is_access_token_valid(now, 300) || r.is_refreshable(now, 300))) {
                    Some(r) => {
                        let iso = |d: &DateTime<Utc>| d.to_rfc3339_opts(SecondsFormat::Secs, true);
                        let who = r.user_name.clone().unwrap_or_else(|| r.open_id.clone());
                        let valid = if r.is_access_token_valid(now, 300) { l("Active") } else { l("Will auto-refresh on next use") };
                        let refresh = r.refresh_expires_at.as_ref().map(iso).unwrap_or_else(|| l("Unknown"));
                        let mut scopes = r.granted_scopes.clone();
                        scopes.sort();
                        let body = format!(
                            "**{}**: {who}\n**{}**: {valid}\n**{}**: {} (`{}`)\n**{}**: `{}`\n**{}**: `{refresh}`",
                            l("Account"),
                            l("Status"),
                            l("Granted Scopes"),
                            r.granted_scopes.len(),
                            scopes.join(" "),
                            l("Access Expires"),
                            iso(&r.expires_at),
                            l("Refresh Expires"),
                        );
                        self.reply_status_card(msg, &title, &l("Authorized"), "green", &body).await;
                    }
                    None => {
                        let body = l("No active Feishu user OAuth token. Reply `/auth login` or `/auth request <scope1> <scope2>` to authorize.");
                        self.reply_status_card(msg, &title, &l("Not Authorized"), "neutral", &body).await;
                    }
                }
            }
            "login" | "request" => {
                let force = rest.iter().any(|a| a == "--force");
                let scopes: Vec<String> = rest.into_iter().filter(|a| a != "--force" && a != "--scope").collect();
                match self.oauth_ensure_authorized(&scopes, Some(&owner), force).await {
                    Ok(EnsureResult::Reused(rec)) => {
                        let body = lf!(
                            "Existing user OAuth for %@ already covers the requested scopes (%d scopes) and is still valid — no re-authorization needed.",
                            rec.user_name.clone().unwrap_or(rec.open_id.clone()),
                            rec.granted_scopes.len()
                        );
                        self.reply_status_card(msg, &title, &l("Reused"), "green", &body).await;
                    }
                    Ok(EnsureResult::Refreshed(rec)) => {
                        let body = lf!(
                            "Silently refreshed existing user OAuth for %@ (%d scopes) — no re-authorization needed.",
                            rec.user_name.clone().unwrap_or(rec.open_id.clone()),
                            rec.granted_scopes.len()
                        );
                        self.reply_status_card(msg, &title, &l("Refreshed"), "green", &body).await;
                    }
                    Ok(EnsureResult::AuthorizationRequired { auth_url, redirect_uri, requested_scopes, .. }) => {
                        let link = format!(
                            "{}\n\n[{}]({auth_url})\n\n**{}**: `{}`\n**{}**: `{redirect_uri}`\n\n{}",
                            l("Open this link to authorize Fugue agents to act on your behalf in Feishu:"),
                            l("Authorize in Feishu"),
                            l("Requested Scopes"),
                            requested_scopes.join(" "),
                            l("Redirect URI"),
                            l("Make sure the Redirect URI above is added in your Feishu app's Security Settings. If the browser cannot reach localhost, paste the final callback URL back here."),
                        );
                        let link_title = format!("🔐 {}", l("Authorize User OAuth"));
                        if msg.chat_type == "p2p" || owner.is_empty() {
                            self.reply_status_card(msg, &link_title, &l("Action Needed"), "blue", &link).await;
                        } else {
                            // Never leak an authorization link into a group: it goes to the owner's DMs.
                            let card = card20::build_launcher_status_card_object(
                                &link_title,
                                &l("Action Needed"),
                                "blue",
                                card20::DEFAULT_STATUS_SUBTITLE,
                                &link,
                                None,
                                card20::MAX_HEADER_TITLE_LENGTH,
                            );
                            let _ = self.messenger().post_card(&cfg, &owner, "open_id", &card).await;
                            let body = l("Sent your private Feishu OAuth authorization link in a Direct Message to keep this group chat safe.");
                            self.reply_status_card(msg, &title, &l("Sent via DM"), "blue", &body).await;
                        }
                    }
                    Err(err) => {
                        self.reply_status_card(msg, &format!("⚠️ {}", l("User OAuth")), &l("Error"), "red", &err.to_string()).await;
                    }
                }
            }
            "revoke" | "logout" => {
                let body = if self.oauth_revoke(Some(&owner)) {
                    l("Revoked your stored Feishu user OAuth token.")
                } else {
                    l("No stored Feishu user OAuth token was found.")
                };
                self.reply_status_card(msg, &title, &l("Revoked"), "neutral", &body).await;
            }
            _ => {
                let usage = l("Usage: `/auth status`, `/auth login [--force]`, `/auth request <scope1> <scope2>`, or `/auth revoke`.");
                self.reply_status_card(msg, &title, &l("Usage"), "neutral", &usage).await;
            }
        }
    }
}

/// An owner's `/auth` message: the command's words, or a pasted callback link.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AuthCommand {
    Command(Vec<String>),
    CallbackPaste(String),
}

#[cfg(test)]
#[path = "user_oauth_tests.rs"]
mod tests;
