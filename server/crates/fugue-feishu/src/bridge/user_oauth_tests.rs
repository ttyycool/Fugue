//! The server's user OAuth. Ported from the app's FeishuUserOAuthTests: reuse first, silent
//! refresh and the scope union; the callback's state, expiry, revoke race and downgrade guard;
//! keepalive after 48 h with a 0600 vault and no token in status; a real loopback callback; and
//! `/auth login` in a group sending the link to the owner's DMs, then a pasted callback.

use std::sync::Arc;

use chrono::{DateTime, TimeZone, Utc};
use fugue_protocol::FeishuDomain;
use futures_util::future::BoxFuture;
use parking_lot::Mutex;
use serde_json::json;

use super::*;
use crate::bridge::launcher_flow_tests::{deliver, fixture, Fixture, BOT, OWNER};
use crate::bridge::messenger::Sent;

struct MockTransport {
    exchanges: Mutex<usize>,
    refreshes: Mutex<usize>,
    token: Mutex<TokenResponse>,
    refreshed: Mutex<TokenResponse>,
    user: Mutex<UserInfo>,
    last_verifier: Mutex<Option<String>>,
    before_exchange: Mutex<Option<Box<dyn Fn() + Send + Sync>>>,
}

impl MockTransport {
    fn new() -> Arc<Self> {
        let token = |access: &str, refresh: &str| TokenResponse {
            access_token: access.into(),
            refresh_token: refresh.into(),
            token_type: "Bearer".into(),
            expires_in: 7200,
            refresh_expires_in: Some(7 * 86400),
            scope: "im:message:readonly offline_access docx:document".into(),
        };
        Arc::new(Self {
            exchanges: Mutex::new(0),
            refreshes: Mutex::new(0),
            token: Mutex::new(token("u-access-token-initial", "ur-refresh-token-initial")),
            refreshed: Mutex::new(token("u-access-token-refreshed", "ur-refresh-token-rotated")),
            user: Mutex::new(UserInfo { open_id: OWNER.into(), name: Some("Dana".into()) }),
            last_verifier: Mutex::new(None),
            before_exchange: Mutex::new(None),
        })
    }
}

impl OAuthTransport for MockTransport {
    fn exchange_code<'a>(&'a self, _: &'a str, _: &'a str, verifier: &'a str, _: &'a str, _: &'a str, _: FeishuDomain)
        -> BoxFuture<'a, Result<TokenResponse, OAuthError>> {
        *self.exchanges.lock() += 1;
        *self.last_verifier.lock() = Some(verifier.to_string());
        if let Some(hook) = self.before_exchange.lock().as_ref() {
            hook();
        }
        let t = self.token.lock().clone();
        Box::pin(async move { Ok(t) })
    }
    fn refresh<'a>(&'a self, _: &'a str, _: &'a str, _: &'a str, _: FeishuDomain) -> BoxFuture<'a, Result<TokenResponse, OAuthError>> {
        *self.refreshes.lock() += 1;
        let t = self.refreshed.lock().clone();
        Box::pin(async move { Ok(t) })
    }
    fn user_info<'a>(&'a self, _: &'a str, _: FeishuDomain) -> BoxFuture<'a, Result<UserInfo, OAuthError>> {
        let u = self.user.lock().clone();
        Box::pin(async move { Ok(u) })
    }
}

fn base() -> DateTime<Utc> {
    Utc.timestamp_opt(1_800_000_000, 0).unwrap()
}

fn setup() -> (Fixture, Arc<MockTransport>) {
    let fx = fixture();
    let transport = MockTransport::new();
    fx.svc.user_oauth.set_transport(transport.clone());
    fx.svc.user_oauth.set_loopback_enabled(false);
    fx.svc.user_oauth.set_now(Some(base()));
    (fx, transport)
}

fn required(r: EnsureResult) -> (String, String, String, Vec<String>, Vec<String>) {
    match r {
        EnsureResult::AuthorizationRequired { auth_url, state, redirect_uri, requested_scopes, missing_scopes, .. } => {
            (auth_url, state, redirect_uri, requested_scopes, missing_scopes)
        }
        other => panic!("expected an authorization, got {other:?}"),
    }
}

fn scopes(list: &[&str]) -> Vec<String> {
    list.iter().map(|s| s.to_string()).collect()
}

#[tokio::test]
async fn a_valid_token_is_reused_an_expired_one_refreshed_and_new_scopes_are_added_to_the_old() {
    let (fx, transport) = setup();
    let (url, state, redirect, requested, missing) =
        required(fx.svc.oauth_ensure_authorized(&scopes(&["docx:document"]), None, false).await.unwrap());
    assert!(url.starts_with("https://accounts.feishu.cn/open-apis/authen/v1/authorize?"), "{url}");
    assert!(url.contains("code_challenge_method=S256"));
    assert!(url.contains("redirect_uri=http://127.0.0.1:14580/oauth/feishu/callback"));
    assert!(url.contains("scope=docx:document%20im:message:readonly%20offline_access"), "{url}");
    assert_eq!(redirect, "http://127.0.0.1:14580/oauth/feishu/callback");
    assert!(requested.contains(&"docx:document".to_string()) && requested.contains(&"offline_access".to_string()));
    assert_eq!(missing, scopes(&["docx:document"]));

    let outcome = fx.svc.oauth_handle_callback(&format!("{redirect}?code=auth_code_1&state={state}")).await;
    assert!(outcome.ok, "{}", outcome.message);
    let verifier = transport.last_verifier.lock().clone().unwrap();
    assert!(url.contains(&format!("code_challenge={}", pkce_challenge_s256(&verifier))), "the PKCE pair matches");
    assert_eq!(outcome.record.unwrap().access_token, "u-access-token-initial");

    match fx.svc.oauth_ensure_authorized(&scopes(&["docx:document"]), None, false).await.unwrap() {
        EnsureResult::Reused(r) => assert_eq!(r.access_token, "u-access-token-initial"),
        other => panic!("{other:?}"),
    }
    assert_eq!((*transport.exchanges.lock(), *transport.refreshes.lock()), (1, 0));

    fx.svc.user_oauth.set_now(Some(base() + chrono::Duration::seconds(7100)));
    match fx.svc.oauth_ensure_authorized(&scopes(&["docx:document"]), None, false).await.unwrap() {
        EnsureResult::Refreshed(r) => {
            assert_eq!(r.access_token, "u-access-token-refreshed");
            assert_eq!(r.refresh_token, "ur-refresh-token-rotated");
        }
        other => panic!("{other:?}"),
    }
    assert_eq!(*transport.refreshes.lock(), 1);

    let (_, _, _, union, missing) = required(fx.svc.oauth_ensure_authorized(&scopes(&["drive:drive"]), None, false).await.unwrap());
    assert_eq!(missing, scopes(&["drive:drive"]));
    for s in ["docx:document", "drive:drive", "offline_access"] {
        assert!(union.contains(&s.to_string()), "{s} in {union:?}");
    }
}

#[tokio::test]
async fn callbacks_are_refused_for_a_bad_or_late_state_a_revoke_in_flight_and_fewer_scopes() {
    let (fx, transport) = setup();
    assert!(!fx.svc.oauth_handle_callback("http://127.0.0.1:14580/oauth/feishu/callback?code=abc&state=bogus").await.ok);

    let (_, s1, u1, _, _) = required(fx.svc.oauth_ensure_authorized(&scopes(&["docx:document"]), None, false).await.unwrap());
    fx.svc.user_oauth.set_now(Some(base() + chrono::Duration::seconds(360)));
    let late = fx.svc.oauth_handle_callback(&format!("{u1}?code=abc&state={s1}")).await;
    assert!(!late.ok);
    assert_eq!(*transport.exchanges.lock(), 0);

    let (_, s2, u2, _, _) = required(fx.svc.oauth_ensure_authorized(&scopes(&["docx:document"]), None, false).await.unwrap());
    let svc = Arc::downgrade(&fx.svc);
    *transport.before_exchange.lock() = Some(Box::new(move || {
        if let Some(svc) = svc.upgrade() {
            svc.user_oauth.store.lock().revoke("cli_test", FeishuDomain::Feishu, OWNER);
        }
    }));
    let raced = fx.svc.oauth_handle_callback(&format!("{u2}?code=abc&state={s2}")).await;
    assert!(!raced.ok, "a revoke during the exchange wins");
    assert!(fx.svc.user_oauth.store.lock().record("cli_test", FeishuDomain::Feishu, OWNER).is_none());
    *transport.before_exchange.lock() = None;

    let (_, s3, u3, _, _) = required(fx.svc.oauth_ensure_authorized(&scopes(&["docx:document"]), None, false).await.unwrap());
    assert!(fx.svc.oauth_handle_callback(&format!("{u3}?code=abc&state={s3}")).await.ok);
    let (_, s4, u4, _, _) = required(fx.svc.oauth_ensure_authorized(&scopes(&["docx:document"]), None, true).await.unwrap());
    transport.token.lock().scope = "im:message:readonly offline_access".into();
    let narrower = fx.svc.oauth_handle_callback(&format!("{u4}?code=abc&state={s4}")).await;
    assert!(!narrower.ok, "a token that drops granted scopes is refused");
    assert!(narrower.message.contains("docx:document"), "{}", narrower.message);
}

#[tokio::test]
async fn keepalive_refreshes_after_48_hours_and_the_vault_is_private_and_status_shows_no_token() {
    let (fx, transport) = setup();
    let (_, state, uri, _, _) = required(fx.svc.oauth_ensure_authorized(&scopes(&["docx:document"]), None, false).await.unwrap());
    assert!(fx.svc.oauth_handle_callback(&format!("{uri}?code=c&state={state}")).await.ok);
    let vault = vault_path(&fx.dir.join("state"));
    assert!(vault.exists(), "{vault:?}");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&vault).unwrap().permissions().mode() & 0o777, 0o600);
        assert_eq!(std::fs::metadata(vault.parent().unwrap()).unwrap().permissions().mode() & 0o777, 0o700);
    }
    let raw: serde_json::Value = serde_json::from_slice(&std::fs::read(&vault).unwrap()).unwrap();
    let key = format!("cli_test:{OWNER}");
    assert_eq!(raw["records"][&key]["appID"], json!("cli_test"), "the app's vault keys");
    assert_eq!(raw["records"][&key]["domain"], json!("https://open.feishu.cn"));
    assert_eq!(raw["records"][&key]["expiresAt"], json!("2027-01-15T10:00:00Z"));

    let status = fx.svc.handle_auth_cli(&json!({"auth_action": "status"})).await.unwrap().to_string();
    assert!(!status.contains("u-access-token-initial") && !status.contains("ur-refresh-token-initial"), "{status}");
    assert!(status.contains("\"authorized\":true"));

    assert_eq!(fx.svc.oauth_keepalive_pass().await, 0);
    fx.svc.user_oauth.set_now(Some(base() + chrono::Duration::hours(49)));
    assert_eq!(fx.svc.oauth_keepalive_pass().await, 1);
    assert_eq!(*transport.refreshes.lock(), 1);

    // The keepalive was a switch once. Stored off (an older client, an older settings file),
    // the token is refreshed all the same, and status says so.
    let mut cfg = fx.svc.get_config();
    cfg.bridge = Some(json!({ "user_oauth_keepalive_enabled": false }));
    fx.svc.replace_config_quietly(cfg);
    fx.svc.user_oauth.set_now(Some(base() + chrono::Duration::hours(120)));
    assert_eq!(fx.svc.oauth_keepalive_pass().await, 1);
    assert_eq!(*transport.refreshes.lock(), 2);
    assert_eq!(fx.svc.oauth_status(None)["keepalive_enabled"], json!(true));

    // A reopened server reads the same vault.
    let reopened = UserOAuthStore::open(Some(vault.clone()));
    assert_eq!(reopened.record("cli_test", FeishuDomain::Feishu, OWNER).unwrap().access_token, "u-access-token-refreshed");
}

#[tokio::test]
async fn the_loopback_listener_takes_a_real_browser_callback() {
    let (fx, _) = setup();
    fx.svc.user_oauth.set_loopback_enabled(true);
    let port = {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        l.local_addr().unwrap().port()
    };
    let mut cfg = fx.svc.get_config();
    cfg.bridge = Some(json!({ "user_oauth_callback_port": port }));
    fx.svc.replace_config_quietly(cfg);
    let (_, state, redirect, _, _) = required(fx.svc.oauth_ensure_authorized(&scopes(&["docx:document"]), None, false).await.unwrap());
    assert_eq!(redirect, format!("http://127.0.0.1:{port}/oauth/feishu/callback"));
    let resp = reqwest::get(format!("{redirect}?code=http_code_1&state={state}")).await.unwrap();
    assert_eq!(resp.status().as_u16(), 200);
    let html = resp.text().await.unwrap();
    assert!(html.contains("Feishu Authorization Complete"), "{html}");
    assert!(!html.contains("u-access-token-initial"));
    assert!(fx.svc.user_oauth.store.lock().record("cli_test", FeishuDomain::Feishu, OWNER).is_some());
    let wrong = reqwest::get(format!("http://127.0.0.1:{port}/elsewhere")).await;
    assert!(wrong.is_err() || wrong.unwrap().status().as_u16() == 404, "the listener stops once nothing is pending");
}

#[tokio::test]
async fn auth_login_in_a_group_goes_to_the_owners_dms_and_a_pasted_callback_completes_it() {
    let (fx, _) = setup();
    let group = json!({
        "schema": "2.0",
        "header": { "event_id": "evt_auth_grp", "event_type": "im.message.receive_v1" },
        "event": {
            "sender": { "sender_id": { "open_id": OWNER }, "sender_type": "user" },
            "message": { "message_id": "om_auth_grp", "chat_id": "oc_shared_group", "chat_type": "group", "message_type": "text",
                "content": json!({"text": "@_user_1 /auth login docx:document"}).to_string(),
                "mentions": [{ "key": "@_user_1", "id": { "open_id": BOT }, "name": "Fugue" }] }
        }
    });
    deliver(&fx, group).await;
    let sent = fx.feishu.sent();
    let dm = sent
        .iter()
        .find_map(|s| match s {
            Sent::Post { receive_id, receive_id_type, card, .. } if receive_id == OWNER && receive_id_type == "open_id" => Some(card.to_string()),
            _ => None,
        })
        .expect("the link in the owner's DMs");
    assert!(dm.contains("accounts.feishu.cn/open-apis/authen/v1/authorize"), "{dm}");
    let in_group: Vec<String> = sent
        .iter()
        .filter_map(|s| match s {
            Sent::Reply { card, .. } => Some(card.to_string()),
            _ => None,
        })
        .collect();
    assert_eq!(in_group.len(), 1, "{in_group:?}");
    assert!(!in_group[0].contains("accounts.feishu.cn"), "never the link in the group");
    assert!(in_group[0].contains("Sent via DM"));

    let state = regex::Regex::new(r"state=([0-9a-f]+)").unwrap().captures(&dm).unwrap()[1].to_string();
    let paste = json!({
        "schema": "2.0",
        "header": { "event_id": "evt_auth_cb", "event_type": "im.message.receive_v1" },
        "event": {
            "sender": { "sender_id": { "open_id": OWNER }, "sender_type": "user" },
            "message": { "message_id": "om_auth_cb", "chat_id": "oc_dm", "chat_type": "p2p", "message_type": "text",
                "content": json!({"text": format!("http://127.0.0.1:14580/oauth/feishu/callback?code=paste_code&state={state}")}).to_string() }
        }
    });
    deliver(&fx, paste).await;
    assert_eq!(fx.svc.user_oauth.store.lock().record("cli_test", FeishuDomain::Feishu, OWNER).unwrap().access_token, "u-access-token-initial");
    assert!(fx.bridge.writes.lock().is_empty(), "nothing typed anywhere");

    let token = fx.svc.handle_auth_cli(&json!({"auth_action": "token", "scope": "docx:document"})).await.unwrap();
    assert_eq!(token["access_token"], json!("u-access-token-initial"));
    let missing = fx.svc.handle_auth_cli(&json!({"auth_action": "token", "scope": "drive:drive"})).await.unwrap_err();
    assert!(missing.message.contains("drive:drive"));
    let revoked = fx.svc.handle_auth_cli(&json!({"auth_action": "revoke"})).await.unwrap();
    assert_eq!(revoked["revoked"], json!(true));
    let none = fx.svc.handle_auth_cli(&json!({"auth_action": "refresh"})).await.unwrap_err();
    assert_eq!(none.code, "not_found");
}

#[test]
fn the_apps_vault_is_taken_once() {
    let mut store = UserOAuthStore::open(None);
    let doc: VaultDocument = serde_json::from_value(json!({
        "format": 1,
        "records": { "cli_a:ou_x": {
            "appID": "cli_a", "domain": "https://open.larksuite.com", "openID": "ou_x", "accessToken": "a",
            "refreshToken": "r", "tokenType": "Bearer", "expiresAt": "2026-12-10T08:00:00Z",
            "grantedScopes": ["offline_access"], "updatedAt": "2026-12-09T08:00:00Z" } },
        "epochs": { "cli_a:ou_x": 2 }
    }))
    .unwrap();
    assert!(store.import(doc.clone()));
    assert_eq!(store.record("cli_a", FeishuDomain::Lark, "ou_x").unwrap().refresh_token, "r");
    assert_eq!(store.auth_epoch("cli_a", "ou_x"), 2);
    assert!(!store.import(doc), "only into an empty vault");
    assert_eq!(parse_scope_list("a, b  a\nc"), scopes(&["a", "b", "c"]));
    assert_eq!(clamped_port(0), 14580);
    assert_eq!(clamped_port(80), 1024);
    assert!(is_callback_url(" http://127.0.0.1:14580/oauth/feishu/callback?code=1&state=2 "));
}

#[tokio::test]
async fn ordinary_oauth_never_requests_or_exports_personal_delivery_scopes() {
    for scope in PRIVILEGED_SEND_SCOPES {
        let (fx, transport) = setup();
        for action in ["login", "request"] {
            let err =
                fx.svc.handle_auth_cli(&json!({"auth_action":action,"scope":format!("docx:document, {scope}")})).await.unwrap_err();
            assert_eq!(err.code, "bad_request");
        }
        assert!(fx.svc.oauth_ensure_authorized(&[scope.into()], None, true).await.is_err());
        let (_, state, redirect, _, _) = required(fx.svc.oauth_ensure_authorized(&[], None, false).await.unwrap());
        transport.token.lock().scope = scope.into();
        assert!(!fx.svc.oauth_handle_callback(&format!("{redirect}?code=sample&state={state}")).await.ok);
        let (_, state, redirect, _, _) = required(fx.svc.oauth_ensure_authorized(&[], None, false).await.unwrap());
        transport.token.lock().scope = "im:message:readonly".into();
        let mut rec = fx.svc.oauth_handle_callback(&format!("{redirect}?code=sample&state={state}")).await.record.unwrap();
        rec.granted_scopes.push(scope.into());
        fx.svc.user_oauth.store.lock().save(rec, 0, None, false);
        let status = fx.svc.oauth_status(Some(OWNER));
        assert_eq!(status["authorized"], false);
        assert_eq!(status["authorized_users_count"], 0);
        assert_eq!(status["users"], json!([]));
        assert!(status.get("account").is_none());
        let err = fx.svc.handle_auth_cli(&json!({"auth_action":"token"})).await.unwrap_err();
        assert_eq!(err.code, "permission_denied");
        assert!(!err.reply().to_string().contains("u-access-token-initial"));
        assert!(fx.svc.oauth_ensure_authorized(&[], None, true).await.is_err());
    }
}

#[tokio::test]
async fn ordinary_import_drops_entire_privileged_records_and_preserves_other_grants_and_epochs() {
    let (source, _) = setup();
    let (_, state, redirect, _, _) = required(source.svc.oauth_ensure_authorized(&[], None, false).await.unwrap());
    let record = source.svc.oauth_handle_callback(&format!("{redirect}?code=sample&state={state}")).await.record.unwrap();
    let mut doc = VaultDocument::default();
    doc.records.insert(record_key(&record.app_id, OWNER), record.clone());
    for (index, scope) in PRIVILEGED_SEND_SCOPES.iter().enumerate() {
        let mut blocked = record.clone();
        blocked.open_id = format!("ou_old_{index}");
        blocked.granted_scopes = vec![format!("offline_access, {scope}")];
        let key = record_key(&record.app_id, &blocked.open_id);
        doc.epochs.insert(key.clone(), 7);
        doc.records.insert(key, blocked);
    }
    let (fx, _) = setup();
    let result = fx.svc.oauth_import(&json!({"vault":doc})).unwrap();
    assert_eq!(result, json!({"imported":true,"records":1}));
    let status = fx.svc.oauth_status(None);
    assert_eq!(status["authorized"], true);
    assert_eq!(status["authorized_users_count"], 1);
    assert_eq!(status["users"][0]["open_id"], OWNER);
    let store = fx.svc.user_oauth.store.lock();
    for index in 0..PRIVILEGED_SEND_SCOPES.len() {
        let id = format!("ou_old_{index}");
        assert!(store.record(&record.app_id, record.domain.clone(), &id).is_none());
        assert_eq!(store.auth_epoch(&record.app_id, &id), 7);
    }
}

#[tokio::test]
async fn concurrent_refreshes_rotate_the_ordinary_grant_once() {
    let (fx, transport) = setup();
    let (_, state, redirect, _, _) = required(fx.svc.oauth_ensure_authorized(&[], None, false).await.unwrap());
    let rec = fx.svc.oauth_handle_callback(&format!("{redirect}?code=sample&state={state}")).await.record.unwrap();
    fx.svc.user_oauth.set_now(Some(base() + chrono::Duration::hours(3)));
    let guard = fx.svc.user_oauth.refresh_flight(&rec).await;
    let tasks: Vec<_> = (0..10)
        .map(|_| {
            let svc = fx.svc.clone();
            tokio::spawn(async move { svc.oauth_resolve_access_token(None, &[]).await.unwrap().refresh_token })
        })
        .collect();
    tokio::task::yield_now().await;
    assert_eq!(*transport.refreshes.lock(), 0);
    drop(guard);
    for task in tasks {
        assert_eq!(task.await.unwrap(), "ur-refresh-token-rotated");
    }
    assert_eq!(*transport.refreshes.lock(), 1);
}

#[tokio::test]
async fn revoking_the_sealed_grant_keeps_the_ordinary_token_usable() {
    let (fx, transport) = setup();
    let mut cfg = fx.svc.get_config();
    cfg.bridge = Some(json!({"allow_send_as_user":true}));
    fx.svc.replace_config_quietly(cfg);
    let (_, state, redirect, _, _) = required(fx.svc.oauth_ensure_authorized(&[], None, false).await.unwrap());
    assert!(fx.svc.oauth_handle_callback(&format!("{redirect}?code=sample&state={state}")).await.ok);
    let ordinary = json!({"auth_action":"token"});
    let before = fx.svc.handle_auth_cli(&ordinary).await.unwrap();
    let start = fx.svc.handle_feishu_cli("user_send", &json!({"action":"auth_login"}), None).await.unwrap();
    let id = start["auth_url"].as_str().unwrap().split("&state=").nth(1).unwrap().split('&').next().unwrap();
    {
        let mut token = transport.token.lock();
        token.scope = "im:message im:message.send_as_user offline_access".into();
        token.access_token = "synthetic-personal".into();
        token.refresh_token = "synthetic-rotation".into();
    }
    assert!(fx.svc.oauth_handle_callback(&format!("{redirect}?code=sample&state={id}")).await.ok);
    assert_eq!(fx.svc.handle_auth_cli(&ordinary).await.unwrap(), before);
    fx.svc.handle_feishu_cli("user_send", &json!({"action":"auth_revoke"}), None).await.unwrap();
    assert_eq!(fx.svc.handle_auth_cli(&ordinary).await.unwrap(), before);
}
