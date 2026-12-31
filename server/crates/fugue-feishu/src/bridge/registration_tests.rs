//! The server's one-click bot registration. Ported from the app's
//! FeishuBotRegistrationAddonsTests (addons wire format, the decorated link for a new bot) and
//! its registration flow test, with a fake accounts service.

use std::io::Read;
use std::sync::Arc;

use futures_util::future::BoxFuture;
use parking_lot::Mutex;
use serde_json::{json, Value};

use super::*;
use crate::bridge::launcher_flow_tests::fixture;

/// The settings pages of every client list these scopes.
#[test]
fn the_bot_asks_for_the_shared_list_of_scopes() {
    let shared: Vec<String> = serde_json::from_str(include_str!("../../../../../shared/contracts/feishu-scopes.json")).unwrap();
    assert_eq!(REQUIRED_SCOPES.to_vec(), shared);
}

fn decode_addons(encoded: &str) -> Value {
    let raw = base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(encoded).unwrap();
    let mut out = String::new();
    flate2::read::GzDecoder::new(&raw[..]).read_to_string(&mut out).unwrap();
    serde_json::from_str(&out).unwrap()
}

fn query_value(url: &str, name: &str) -> Option<String> {
    url.split_once('?')?.1.split('&').find_map(|p| {
        let (k, v) = p.split_once('=')?;
        (k == name).then(|| v.to_string())
    })
}

#[test]
fn the_addons_are_gzipped_url_safe_json_with_the_setup_plan() {
    let encoded = encoded_addons(&REQUIRED_SCOPES, &REQUIRED_EVENTS, &REQUIRED_CALLBACKS).unwrap();
    assert!(!encoded.contains('+') && !encoded.contains('/') && !encoded.contains('='));
    let decoded = decode_addons(&encoded);
    let tenant: Vec<String> = serde_json::from_value(decoded["scopes"]["tenant"].clone()).unwrap();
    for scope in ["application:application:self_manage", "im:message.group_msg", "im:resource", "im:message"] {
        assert!(tenant.contains(&scope.to_string()), "{scope}");
    }
    assert_eq!(decoded["events"]["items"]["tenant"], json!(["im.message.receive_v1"]));
    assert_eq!(decoded["callbacks"]["items"], json!(["card.action.trigger"]));
    assert!(encoded_addons(&[], &[], &[]).is_none());
}

#[test]
fn the_link_is_decorated_for_a_new_bot_or_a_top_up() {
    fugue_conversations::i18n::set_thread_language(fugue_conversations::i18n::Language::English);
    let raw = "https://accounts.feishu.cn/oauth/v1/app/registration?user_code=ABCD&clientID=old";
    let created = decorate_verification_uri(raw, None);
    assert_eq!(query_value(&created, "user_code").as_deref(), Some("ABCD"));
    assert_eq!(query_value(&created, "from").as_deref(), Some("sdk"));
    assert_eq!(query_value(&created, "tp").as_deref(), Some("sdk"));
    assert_eq!(query_value(&created, "source").as_deref(), Some("node-sdk/fugue"));
    assert_eq!(query_value(&created, "createOnly").as_deref(), Some("true"));
    assert!(query_value(&created, "clientID").is_none());
    assert_eq!(query_value(&created, "name").as_deref(), Some("%7Buser%7D's%20Fugue"));
    assert!(decode_addons(&query_value(&created, "addons").unwrap())["scopes"]["tenant"].is_array());
    let topped = decorate_verification_uri(raw, Some("cli_existing_bot_42"));
    assert_eq!(query_value(&topped, "clientID").as_deref(), Some("cli_existing_bot_42"));
    assert!(query_value(&topped, "createOnly").is_none());
}

#[test]
fn poll_answers_are_read_as_the_app_does() {
    fugue_conversations::i18n::set_thread_language(fugue_conversations::i18n::Language::English);
    assert_eq!(parse_poll(&json!({"error": "authorization_pending"})), PollOutcome::Pending { tenant_brand: None });
    assert_eq!(
        parse_poll(&json!({"error": "slow_down", "user_info": {"tenant_brand": "lark"}})),
        PollOutcome::SlowDown { tenant_brand: Some("lark".into()) }
    );
    assert_eq!(
        parse_poll(&json!({"error": "access_denied"})),
        PollOutcome::Failed { code: "access_denied".into(), message: "Authorization was denied in Feishu.".into() }
    );
    assert_eq!(
        parse_poll(&json!({"client_id": "cli_new", "client_secret": "sec", "user_info": {"open_id": "ou_me"}})),
        PollOutcome::Completed { app_id: "cli_new".into(), app_secret: "sec".into(), tenant_brand: "feishu".into(), open_id: "ou_me".into() }
    );
    assert!(is_registration_url("https://accounts.feishu.cn/oauth/v1/app/registration"));
    assert!(!is_registration_url("https://example.com/oauth/v1/app/registration"));
}

/// A fake accounts service: pending once (a Lark tenant), then the credentials.
struct Accounts {
    calls: Mutex<Vec<(String, Vec<(String, String)>)>>,
}

impl RegistrationHttp for Accounts {
    fn post_form<'a>(&'a self, url: &'a str, form: &'a [(String, String)]) -> BoxFuture<'a, anyhow::Result<(u16, Value)>> {
        let mut calls = self.calls.lock();
        calls.push((url.to_string(), form.to_vec()));
        let action = form.iter().find(|(k, _)| k == "action").map(|(_, v)| v.clone()).unwrap_or_default();
        let polls = calls.iter().filter(|(_, f)| f.iter().any(|(k, v)| k == "action" && v == "poll")).count();
        let body = match action.as_str() {
            "begin" => json!({"device_code": "dev_1", "verification_uri_complete": "https://accounts.feishu.cn/oauth/v1/app/registration?user_code=XY", "interval": 2, "expire_in": 300}),
            "poll" if polls == 1 => json!({"error": "authorization_pending", "user_info": {"tenant_brand": "lark"}}),
            "poll" => json!({"client_id": "cli_new_bot", "client_secret": "sec_new", "user_info": {"tenant_brand": "lark", "open_id": "ou_scanner"}}),
            _ => json!({}),
        };
        Box::pin(async move { Ok((200, body)) })
    }
}

#[tokio::test]
async fn a_scanned_registration_becomes_the_servers_bot() {
    let fx = fixture();
    let mut cfg = fx.svc.get_config();
    cfg.enabled = false;
    cfg.app_id.clear();
    cfg.app_secret.clear();
    cfg.owner_open_id.clear();
    fx.svc.replace_config_quietly(cfg);
    let accounts = Arc::new(Accounts { calls: Mutex::new(Vec::new()) });
    fx.svc.registration().set_http(accounts.clone());

    let begun = fx.svc.handle_registration_rpc("feishu.registration.begin", &json!({"domain": "feishu"}), true).await.unwrap();
    let id = begun["registration_id"].as_str().unwrap().to_string();
    assert_eq!(begun["interval"], json!(2));
    assert!(begun["verification_url"].as_str().unwrap().contains("createOnly=true"));
    let actions: Vec<String> = accounts.calls.lock().iter().map(|(_, f)| f[0].1.clone()).collect();
    assert_eq!(actions, vec!["init", "begin"]);

    let first = fx.svc.handle_registration_rpc("feishu.registration.poll", &json!({"registration_id": id}), true).await.unwrap();
    assert_eq!(first["status"], json!("pending"));
    let done = fx.svc.handle_registration_rpc("feishu.registration.poll", &json!({"registration_id": id, "apply": true}), false).await.unwrap();
    assert_eq!(done["status"], json!("completed"));
    assert_eq!(done["domain"], json!("lark"));
    assert!(done.get("app_secret").is_none(), "the secret never goes back over the wire");
    let last_url = accounts.calls.lock().last().unwrap().0.clone();
    assert_eq!(last_url, "https://accounts.larksuite.com/oauth/v1/app/registration", "a Lark tenant is polled at Lark");

    let cfg = fx.svc.get_config();
    assert!(cfg.enabled);
    assert_eq!(cfg.app_id, "cli_new_bot");
    assert_eq!(cfg.app_secret, "sec_new");
    assert_eq!(cfg.domain, fugue_protocol::FeishuDomain::Lark);
    assert_eq!(cfg.owner_open_id, "ou_scanner");
    assert_eq!(cfg.receive_id, "ou_scanner");
    assert!(fx.svc.handle_registration_rpc("feishu.registration.poll", &json!({"registration_id": id}), true).await.is_err(), "finished");

    let posted = fx
        .svc
        .handle_registration_rpc("feishu.registration.post", &json!({"url": "https://accounts.feishu.cn/oauth/v1/app/registration", "form": [["action", "init"]]}), true)
        .await
        .unwrap();
    assert_eq!(posted["status"], json!(200));
    assert!(fx.svc.handle_registration_rpc("feishu.registration.post", &json!({"url": "https://evil.example/x", "form": []}), true).await.is_err());
}

/// A fake accounts service that confirms `app_id` with `secret` on the first poll.
struct TopUpAccounts {
    app_id: &'static str,
    secret: &'static str,
}

impl RegistrationHttp for TopUpAccounts {
    fn post_form<'a>(&'a self, _url: &'a str, form: &'a [(String, String)]) -> BoxFuture<'a, anyhow::Result<(u16, Value)>> {
        let action = form.iter().find(|(k, _)| k == "action").map(|(_, v)| v.clone()).unwrap_or_default();
        let body = match action.as_str() {
            "begin" => json!({"device_code": "dev_2", "verification_uri_complete": "https://accounts.feishu.cn/oauth/v1/app/registration?user_code=TU", "interval": 1, "expire_in": 300}),
            "poll" => json!({"client_id": self.app_id, "client_secret": self.secret, "user_info": {"open_id": "ou_scanner"}}),
            _ => json!({}),
        };
        Box::pin(async move { Ok((200, body)) })
    }
}

#[tokio::test]
async fn a_top_up_asks_for_the_missing_scopes_and_only_renews_the_secret() {
    let fx = fixture();
    let before = fx.svc.get_config();
    fx.svc.registration().set_http(Arc::new(TopUpAccounts { app_id: "cli_test", secret: "secret_rotated" }));

    let begun = fx
        .svc
        .handle_registration_rpc(
            "feishu.registration.begin",
            &json!({"existing_app_id": "cli_test", "scopes": ["im:chat:update", "im:message.group_msg"]}),
            true,
        )
        .await
        .unwrap();
    let url = begun["verification_url"].as_str().unwrap();
    assert_eq!(query_value(url, "clientID").as_deref(), Some("cli_test"));
    assert!(query_value(url, "createOnly").is_none());
    let asked = decode_addons(&query_value(url, "addons").unwrap());
    assert_eq!(asked["scopes"]["tenant"], json!(["im:chat:update", "im:message.group_msg"]), "only the missing scopes");

    let id = begun["registration_id"].as_str().unwrap();
    let done = fx
        .svc
        .handle_registration_rpc("feishu.registration.poll", &json!({"registration_id": id, "apply": true}), false)
        .await
        .unwrap();
    assert_eq!(done["status"], json!("completed"));
    assert_eq!(done["top_up"], json!(true));
    assert_eq!(done["secret_changed"], json!(true));
    assert!(done.get("app_secret").is_none());
    let after = fx.svc.get_config();
    assert_eq!(after.app_secret, "secret_rotated");
    assert_eq!(after.owner_open_id, before.owner_open_id, "the scanner does not become a new owner");
    assert_eq!(after.receive_id, before.receive_id);
    assert_eq!(after.enabled, before.enabled);
}

#[tokio::test]
async fn a_top_up_confirmed_for_another_app_changes_nothing() {
    let fx = fixture();
    let before = fx.svc.get_config();
    fx.svc.registration().set_http(Arc::new(TopUpAccounts { app_id: "cli_someone_else", secret: "other" }));
    let begun = fx
        .svc
        .handle_registration_rpc("feishu.registration.begin", &json!({"existing_app_id": "cli_test"}), true)
        .await
        .unwrap();
    let url = begun["verification_url"].as_str().unwrap();
    let asked = decode_addons(&query_value(url, "addons").unwrap());
    assert_eq!(asked["scopes"]["tenant"].as_array().unwrap().len(), REQUIRED_SCOPES.len(), "no scopes: every required one");
    let id = begun["registration_id"].as_str().unwrap();
    let done = fx
        .svc
        .handle_registration_rpc("feishu.registration.poll", &json!({"registration_id": id, "apply": true}), true)
        .await
        .unwrap();
    assert_eq!(done["status"], json!("failed"));
    assert_eq!(done["code"], json!("different_app"));
    assert_eq!(done["message"], json!("Confirmed a different Feishu app. Keeping your current bot unchanged."));
    let after = fx.svc.get_config();
    assert_eq!(after.app_id, before.app_id);
    assert_eq!(after.app_secret, before.app_secret);
}
