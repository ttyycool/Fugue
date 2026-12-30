//! The bot's permission audit and one-scan top-up (feature `feishu_permissions.v1`), as the Mac
//! app's Settings › Feishu › Bot Permissions does it (`FeishuBotAccountService
//! .performPermissionAudit`, `startPermissionTopUp`), now answered by the server so Fugue Agents and
//! the menu-bar helper show the same.
//!
//! - `feishu.permissions.audit {}` → `{status, required_count, granted_count, missing: [scope],
//!   detail?}`. `status`: `unconfigured` (no App ID / Secret), `complete`, `missing`,
//!   `needs_self_manage` (the app cannot read its own scopes: Feishu error 99991672), or
//!   `unavailable` (`detail` says why). The scopes are read with `GET
//!   /open-apis/application/v6/scopes` (granted tenant scopes) against
//!   [`super::registration::REQUIRED_SCOPES`].
//! - The top-up QR code is the registration flow for the existing app:
//!   `feishu.registration.begin {existing_app_id, scopes?}` and `feishu.registration.poll
//!   {registration_id, apply: true}` (`bridge::registration`).

use std::sync::Arc;

use anyhow::Result;
use fugue_protocol::FeishuConfigDto;
use futures_util::future::BoxFuture;
use parking_lot::Mutex;
use serde_json::{json, Value};

use super::registration::REQUIRED_SCOPES;
use crate::im::FeishuIMClient;
use crate::FeishuService;

pub const FEATURE: &str = "feishu_permissions.v1";

pub const SELF_MANAGE_SCOPE: &str = "application:application:self_manage";
pub const GROUP_ALL_MESSAGE_SCOPE: &str = "im:message.group_msg";
/// Feishu's "the app lacks application:application:self_manage" error.
pub const SELF_MANAGE_ERROR_CODE: &str = "99991672";
pub const APP_SCOPES_PATH: &str = "/open-apis/application/v6/scopes";

/// Reads the app's scopes (`GET /open-apis/application/v6/scopes`; a fake in tests). The answer
/// is Feishu's JSON; an error's text carries Feishu's code.
pub trait AppScopesSource: Send + Sync + 'static {
    fn fetch<'a>(&'a self, cfg: &'a FeishuConfigDto) -> BoxFuture<'a, Result<Value>>;
}

struct ImScopes(Arc<FeishuIMClient>);

impl AppScopesSource for ImScopes {
    fn fetch<'a>(&'a self, cfg: &'a FeishuConfigDto) -> BoxFuture<'a, Result<Value>> {
        Box::pin(async move { self.0.authed_request(cfg, reqwest::Method::GET, APP_SCOPES_PATH, None).await })
    }
}

/// Where the audit reads the scopes; the IM client unless a test set another.
#[derive(Default)]
pub struct PermissionsState {
    source: Mutex<Option<Arc<dyn AppScopesSource>>>,
}

impl PermissionsState {
    /// Tests: Feishu's scopes endpoint.
    pub fn set_source(&self, source: Arc<dyn AppScopesSource>) {
        *self.source.lock() = Some(source);
    }
}

/// The audit's answer for Feishu's reply (or its error text).
pub fn audit_result(fetched: std::result::Result<Value, String>) -> Value {
    let required = REQUIRED_SCOPES.len();
    match fetched {
        Ok(reply) => {
            let Some(rows) = reply.pointer("/data/scopes").and_then(Value::as_array) else {
                return unavailable("Missing scopes list in response");
            };
            let granted: Vec<&str> = rows
                .iter()
                .filter(|row| row.get("grant_status").and_then(Value::as_i64) == Some(1))
                .filter(|row| {
                    row.get("scope_type").and_then(Value::as_str).map(str::to_lowercase).as_deref() == Some("tenant")
                })
                .filter_map(|row| row.get("scope_name").and_then(Value::as_str).map(str::trim))
                .filter(|name| !name.is_empty())
                .collect();
            let missing: Vec<&str> = REQUIRED_SCOPES.iter().copied().filter(|s| !granted.contains(s)).collect();
            json!({
                "status": if missing.is_empty() { "complete" } else { "missing" },
                "required_count": required,
                "granted_count": required - missing.len(),
                "missing": missing,
            })
        }
        Err(message) if message.contains(SELF_MANAGE_ERROR_CODE) || message.contains(SELF_MANAGE_SCOPE) => {
            let missing = [SELF_MANAGE_SCOPE, GROUP_ALL_MESSAGE_SCOPE];
            json!({
                "status": "needs_self_manage",
                "required_count": required,
                "granted_count": required - missing.len(),
                "missing": missing,
                "detail": message,
            })
        }
        Err(message) => unavailable(&message),
    }
}

fn unavailable(detail: &str) -> Value {
    json!({
        "status": "unavailable",
        "required_count": REQUIRED_SCOPES.len(),
        "granted_count": 0,
        "missing": [],
        "detail": detail,
    })
}

impl FeishuService {
    /// A separate audit: a tenant grant never satisfies a user grant.
    pub(super) async fn audit_send_scopes(&self, cfg: &FeishuConfigDto) -> Value {
        let source = self.permissions.source.lock().clone().unwrap_or_else(|| Arc::new(ImScopes(Arc::clone(&self.im))));
        let reply = source.fetch(cfg).await.unwrap_or(Value::Null);
        let Some(rows) = reply.pointer("/data/scopes").and_then(Value::as_array) else {
            return json!({"status":"unavailable"});
        };
        let missing: Vec<_> = super::send_as_user::USER_SCOPES
            .iter()
            .filter(|scope| {
                !rows.iter().any(|row| row["grant_status"] == 1 && row["scope_type"] == "user" && row["scope_name"] == **scope)
            })
            .collect();
        json!({"status": if missing.is_empty() { "complete" } else { "missing" }, "missing":missing})
    }

    /// `feishu.permissions.audit`.
    pub async fn audit_permissions(&self) -> Value {
        let cfg = self.get_config();
        if cfg.app_id.trim().is_empty() || cfg.app_secret.trim().is_empty() {
            return json!({
                "status": "unconfigured",
                "required_count": REQUIRED_SCOPES.len(),
                "granted_count": 0,
                "missing": [],
            });
        }
        let source = self
            .permissions
            .source
            .lock()
            .clone()
            .unwrap_or_else(|| Arc::new(ImScopes(Arc::clone(&self.im))) as Arc<dyn AppScopesSource>);
        audit_result(source.fetch(&cfg).await.map_err(|e| e.to_string()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::launcher_flow_tests::fixture;

    struct Scopes(std::result::Result<Value, String>);

    impl AppScopesSource for Scopes {
        fn fetch<'a>(&'a self, _: &'a FeishuConfigDto) -> BoxFuture<'a, Result<Value>> {
            let out = self.0.clone().map_err(|e| anyhow::anyhow!(e));
            Box::pin(async move { out })
        }
    }

    fn rows(granted: &[&str]) -> Value {
        let mut rows: Vec<Value> = granted
            .iter()
            .map(|s| json!({ "scope_name": s, "scope_type": "tenant", "grant_status": 1 }))
            .collect();
        // Not granted, or a user scope: neither counts.
        rows.push(json!({ "scope_name": "im:chat:update", "scope_type": "tenant", "grant_status": 0 }));
        rows.push(json!({ "scope_name": "im:chat:create", "scope_type": "user", "grant_status": 1 }));
        json!({ "code": 0, "data": { "scopes": rows } })
    }

    async fn audit_with(result: std::result::Result<Value, String>) -> Value {
        let fx = fixture();
        fx.svc.permissions.set_source(Arc::new(Scopes(result)));
        fx.svc.audit_permissions().await
    }

    #[tokio::test]
    async fn every_required_scope_granted_is_complete() {
        let all: Vec<&str> = REQUIRED_SCOPES.to_vec();
        let audit = audit_with(Ok(rows(&all))).await;
        assert_eq!(audit["status"], json!("complete"));
        assert_eq!(audit["granted_count"], json!(REQUIRED_SCOPES.len()));
        assert_eq!(audit["required_count"], json!(REQUIRED_SCOPES.len()));
        assert_eq!(audit["missing"], json!([]));
    }

    #[tokio::test]
    async fn scopes_not_granted_or_user_only_are_missing() {
        let granted: Vec<&str> = REQUIRED_SCOPES.iter().copied().filter(|s| *s != "im:chat:update" && *s != "im:chat:create").collect();
        let audit = audit_with(Ok(rows(&granted))).await;
        assert_eq!(audit["status"], json!("missing"));
        assert_eq!(audit["missing"], json!(["im:chat:create", "im:chat:update"]));
        assert_eq!(audit["granted_count"], json!(REQUIRED_SCOPES.len() - 2));
    }

    #[tokio::test]
    async fn an_app_that_cannot_read_its_scopes_needs_self_manage() {
        let audit = audit_with(Err("Feishu API error (http=400, code=99991672): Access denied".into())).await;
        assert_eq!(audit["status"], json!("needs_self_manage"));
        assert_eq!(audit["missing"], json!([SELF_MANAGE_SCOPE, GROUP_ALL_MESSAGE_SCOPE]));
        let named = audit_with(Err(format!("scope {SELF_MANAGE_SCOPE} required"))).await;
        assert_eq!(named["status"], json!("needs_self_manage"));
    }

    #[tokio::test]
    async fn other_failures_and_odd_replies_are_unavailable() {
        let audit = audit_with(Err("timed out".into())).await;
        assert_eq!(audit["status"], json!("unavailable"));
        assert_eq!(audit["detail"], json!("timed out"));
        let odd = audit_with(Ok(json!({ "code": 0, "data": {} }))).await;
        assert_eq!(odd["status"], json!("unavailable"));
        assert_eq!(odd["detail"], json!("Missing scopes list in response"));
    }

    #[tokio::test]
    async fn without_credentials_there_is_nothing_to_audit() {
        let fx = fixture();
        let mut cfg = fx.svc.get_config();
        cfg.app_secret.clear();
        fx.svc.replace_config_quietly(cfg);
        fx.svc.permissions.set_source(Arc::new(Scopes(Err("must not be asked".into()))));
        assert_eq!(fx.svc.audit_permissions().await["status"], json!("unconfigured"));
    }
}
