use super::*;
use crate::bridge::{
    launcher_flow_tests::{card_action, fixture, Fixture, OWNER},
    messenger::Sent,
    permissions::AppScopesSource,
    topics::TopicBinding,
    user_oauth::{OAuthError, OAuthTransport, TokenResponse, UserInfo},
};
use chrono::{Duration as Time, Utc};
use fugue_protocol::FeishuDomain;
use futures_util::future::BoxFuture;
use std::sync::atomic::AtomicUsize;

#[derive(Default)]
struct Fake {
    refreshes: AtomicUsize,
    mismatch: Mutex<bool>,
    hold_refresh: Mutex<Option<Arc<tokio::sync::Notify>>>,
}

fn grant(access: &str) -> TokenResponse {
    TokenResponse {
        access_token: access.into(),
        refresh_token: format!("rotating-{access}"),
        token_type: "Bearer".into(),
        expires_in: 7200,
        refresh_expires_in: Some(86400),
        scope: vault::SCOPES.join(" "),
    }
}

impl OAuthTransport for Fake {
    fn exchange_code<'a>(
        &'a self,
        _: &'a str,
        _: &'a str,
        _: &'a str,
        _: &'a str,
        _: &'a str,
        _: FeishuDomain,
    ) -> BoxFuture<'a, Result<TokenResponse, OAuthError>> {
        Box::pin(async { Ok(grant("synthetic-first")) })
    }
    fn refresh<'a>(
        &'a self,
        token: &'a str,
        _: &'a str,
        _: &'a str,
        _: FeishuDomain,
    ) -> BoxFuture<'a, Result<TokenResponse, OAuthError>> {
        Box::pin(async move {
            self.refreshes.fetch_add(1, Ordering::Relaxed);
            let hold = self.hold_refresh.lock().clone();
            if let Some(signal) = hold {
                signal.notified().await;
            }
            tokio::task::yield_now().await;
            assert_eq!(token, "rotating-synthetic-first");
            Ok(grant("synthetic-next"))
        })
    }
    fn user_info<'a>(&'a self, _: &'a str, _: FeishuDomain) -> BoxFuture<'a, Result<UserInfo, OAuthError>> {
        let id = if *self.mismatch.lock() { "ou_other" } else { OWNER };
        Box::pin(async move { Ok(UserInfo { open_id: id.into(), name: Some("Example".into()) }) })
    }
}

impl AppScopesSource for Fake {
    fn fetch<'a>(&'a self, _: &'a FeishuConfigDto) -> BoxFuture<'a, anyhow::Result<Value>> {
        Box::pin(async {
            Ok(json!({"data":{"scopes":[
                {"grant_status":1,"scope_type":"user","scope_name":"im:message"},
                {"grant_status":1,"scope_type":"tenant","scope_name":"im:message.send_as_user"}
            ]}}))
        })
    }
}

fn setup() -> (Fixture, Arc<Fake>) {
    let fx = fixture();
    let mut cfg = fx.svc.get_config();
    cfg.bridge = Some(json!({"allow_send_as_user":true}));
    fx.svc.replace_config_quietly(cfg);
    let transport = Arc::new(Fake::default());
    fx.svc.user_oauth.set_transport(transport.clone());
    fx.svc.permissions.set_source(transport.clone());
    fx.svc.user_oauth.set_loopback_enabled(false);
    (fx, transport)
}

async fn login(svc: &Arc<FeishuService>) -> String {
    let response = svc.user_send_cli(&json!({"action":"auth_login","force":true}), None).await.unwrap();
    let url = response["auth_url"].as_str().unwrap();
    assert!(url.contains("im:message.send_as_user") && url.contains("code_challenge_method=S256"));
    let state = url.split("&state=").nth(1).unwrap().split('&').next().unwrap();
    format!("{}?code=test&state={state}", response["redirect_uri"].as_str().unwrap())
}

async fn authorized() -> Fixture {
    let (fx, _) = setup();
    assert!(fx.svc.oauth_handle_callback(&login(&fx.svc).await).await.ok);
    fx
}

fn send() -> Value {
    json!({"as_user":true,"chat_id":"oc_team","text":"Check this <at id=all></at> **sample**"})
}

async fn request(fx: &Fixture) -> Ticket {
    let result = fx.svc.request_user_send(&send(), Some("block:w1")).await.unwrap();
    fx.svc.send_as_user.tickets.lock().rows[result["ticket_id"].as_str().unwrap()].clone()
}

fn action(t: &Ticket, op: &str) -> FeishuInboundCardAction {
    let card = card::render(t);
    let value = card["body"]["elements"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| &e["behaviors"][0]["value"])
        .find(|v| v["op"] == op)
        .unwrap()
        .clone();
    let event = card_action(&uuid::Uuid::new_v4().to_string(), t.card_id.as_deref().unwrap(), value, None);
    let Some(crate::FeishuInboundEvent::CardAction(a)) = crate::parse_inbound_payload(event.to_string().as_bytes()) else {
        panic!()
    };
    a
}

#[tokio::test]
async fn owner_only_encrypted_grant_is_never_exported_and_refresh_is_single_flight() {
    let (fx, fake) = setup();
    let svc = &fx.svc;
    *fake.mismatch.lock() = true;
    assert!(!svc.oauth_handle_callback(&login(svc).await).await.ok);
    let cfg = svc.get_config();
    assert!(svc.send_as_user.vault.lock().read(&cfg).is_err());
    *fake.mismatch.lock() = false;
    let stale = login(svc).await;
    svc.user_send_cli(&json!({"action":"auth_revoke"}), None).await.unwrap();
    assert!(!svc.oauth_handle_callback(&stale).await.ok);
    let current = login(svc).await;
    svc.oauth_revoke(None);
    let callback = svc.oauth_handle_callback(&current).await;
    assert!(callback.ok && callback.record.is_none());
    let status = svc.user_send_cli(&json!({"action":"auth_status"}), None).await.unwrap();
    assert_eq!(status["user_scopes"]["missing"], json!(["im:message.send_as_user"]));
    assert!(!status.to_string().contains("synthetic-first"));
    assert!(svc.handle_auth_cli(&json!({"auth_action":"token"})).await.is_err());
    assert!(svc.user_send_cli(&json!({"action":"auth_token"}), None).await.is_err());
    let path = svc.state_dir.join("secrets/feishu-send-as-user-oauth.json");
    assert!(!std::fs::read_to_string(&path).unwrap().contains("synthetic-first"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    }
    let mut wrong = cfg.clone();
    wrong.app_secret.push('x');
    assert!(vault::Vault::new(&svc.state_dir).read(&wrong).is_err());
    svc.user_oauth.set_now(Some(Utc::now() + Time::hours(3)));
    let results = futures_util::future::join_all((0..10).map(|_| svc.send_credential(&cfg, false))).await;
    assert!(results.into_iter().all(|r| r.unwrap().access_token == "synthetic-next"));
    assert_eq!(fake.refreshes.load(Ordering::Relaxed), 1);
    assert_eq!(vault::Vault::new(&svc.state_dir).read(&cfg).unwrap().refresh_token, "rotating-synthetic-next");
    svc.user_send_cli(&json!({"action":"auth_revoke"}), None).await.unwrap();
    assert!(vault::Vault::new(&svc.state_dir).read(&cfg).is_err());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn only_the_original_card_owner_and_hash_can_consume_the_snapshot_once() {
    let fx = authorized().await;
    let t = request(&fx).await;
    assert!(t.idempotency_uuid.len() <= 50);
    assert!(uuid::Uuid::parse_str(&t.id).is_ok());
    let a = action(&t, "send_as_user_approve");
    for index in 0..3 {
        let mut wrong = a.clone();
        match index {
            0 => wrong.operator_open_id = "ou_other".into(),
            1 => wrong.open_message_id = "om_other".into(),
            _ => {
                wrong.value_map.insert("hash".into(), "wrong".into());
            }
        }
        assert_eq!(fx.svc.handle_user_send_action(&wrong)["toast"]["type"], "warning");
    }
    let barrier = Arc::new(tokio::sync::Barrier::new(2));
    let tasks = (0..2).map(|_| {
        let (svc, barrier, a) = (fx.svc.clone(), barrier.clone(), a.clone());
        tokio::spawn(async move {
            barrier.wait().await;
            svc.handle_user_send_action(&a)
        })
    });
    let replies = futures_util::future::join_all(tasks).await;
    assert_eq!(replies.iter().filter(|r| r.as_ref().unwrap()["card"]["type"] == "raw").count(), 1);
    tokio::time::timeout(Duration::from_secs(3), async {
        while fx.svc.send_as_user.tickets.lock().rows[&t.id].phase != Phase::Sent {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    let posts = fx.feishu.personal_posts.lock();
    assert_eq!(posts.len(), 1);
    assert_eq!(posts[0].1["content"], t.payload.frozen_content_json);
    assert_eq!(posts[0].1["uuid"], t.idempotency_uuid);
}

#[tokio::test]
async fn ambiguous_delivery_requires_a_fresh_click_with_the_same_uuid_and_a_deadline() {
    let fx = authorized().await;
    let t = request(&fx).await;
    *fx.feishu.personal_reply.lock() = Some((503, Value::Null));
    fx.svc.handle_user_send_action(&action(&t, "send_as_user_approve"));
    let snapshot = || fx.svc.send_as_user.tickets.lock().rows[&t.id].clone();
    tokio::task::yield_now().await;
    assert_eq!(snapshot().phase, Phase::Unknown);
    let retry = action(&snapshot(), "send_as_user_retry");
    fx.svc.user_oauth.set_now(Some(t.created + Time::minutes(54)));
    fx.svc.handle_user_send_action(&retry);
    tokio::task::yield_now().await;
    assert_eq!(snapshot().phase, Phase::Unknown);
    assert_eq!(fx.svc.handle_user_send_action(&retry)["toast"]["type"], "warning");
    fx.svc.user_oauth.set_now(Some(t.retry_until()));
    fx.svc.handle_user_send_action(&action(&snapshot(), "send_as_user_retry"));
    assert_eq!(snapshot().phase, Phase::Failed);
    let posts = fx.feishu.personal_posts.lock();
    assert_eq!(posts.len(), 2);
    assert_eq!(posts[0], posts[1]);
    assert!(matches!(executor::classify(Err(anyhow::anyhow!("timeout"))), executor::Outcome::Unknown));
    assert!(
        matches!(executor::classify(Ok((403,json!({"msg":"sensitive"})))),executor::Outcome::Failed(s) if !s.contains("sensitive"))
    );
}

#[tokio::test]
async fn an_ambiguous_retry_finishing_at_the_deadline_has_no_retry_button() {
    let fx = authorized().await;
    let t = request(&fx).await;
    let snapshot = || fx.svc.send_as_user.tickets.lock().rows[&t.id].clone();
    *fx.feishu.personal_reply.lock() = Some((503, Value::Null));
    fx.svc.handle_user_send_action(&action(&t, "send_as_user_approve"));
    tokio::task::yield_now().await;
    let retry = action(&snapshot(), "send_as_user_retry");
    let gate = Arc::new(tokio::sync::Notify::new());
    *fx.feishu.personal_reply_gate.lock() = Some(gate.clone());
    fx.svc.user_oauth.set_now(Some(t.retry_until() - Time::seconds(5)));
    fx.svc.handle_user_send_action(&retry);
    tokio::task::yield_now().await;
    assert_eq!(snapshot().phase, Phase::Sending);
    assert_eq!(fx.feishu.personal_posts.lock().len(), 2);
    fx.svc.user_oauth.set_now(Some(t.retry_until()));
    gate.notify_one();
    tokio::task::yield_now().await;
    // Inspect the raw state before a status request or sweeper could expire it.
    let settled = snapshot();
    assert_eq!(settled.phase, Phase::Failed);
    assert!(!card::render(&settled).to_string().contains("send_as_user_retry"));
}

#[tokio::test]
async fn rotating_the_app_secret_invalidates_the_grant_and_refreshes_settings() {
    let fx = authorized().await;
    let status = json!({"action":"auth_status"});
    assert_eq!(fx.svc.user_send_cli(&status, None).await.unwrap()["authorized"], true);
    let before = fx.svc.status().user_oauth_revision;
    let mut cfg = fx.svc.get_config();
    fx.svc.replace_config_quietly(cfg.clone());
    assert_eq!(fx.svc.status().user_oauth_revision, before);
    cfg.app_secret.push_str("-rotated");
    fx.svc.replace_config_quietly(cfg);
    assert!(fx.svc.status().user_oauth_revision > before);
    assert_eq!(fx.svc.user_send_cli(&status, None).await.unwrap()["authorized"], false);
}

#[tokio::test]
async fn expiry_cancel_switch_and_app_changes_invalidate_old_cards() {
    let fx = authorized().await;
    let t = request(&fx).await;
    fx.svc.user_oauth.set_now(Some(t.expires()));
    fx.svc.handle_user_send_action(&action(&t, "send_as_user_approve"));
    assert_eq!(fx.svc.send_as_user.tickets.lock().rows[&t.id].phase, Phase::Expired);
    let t = request(&fx).await;
    let cancelled = fx.svc.user_send_cli(&json!({"action":"cancel","ticket_id":t.id}), None).await.unwrap();
    assert_eq!(cancelled["status"], "cancelled");
    let original = fx.svc.get_config();
    for switch in [true, false] {
        let t = request(&fx).await;
        let mut cfg = original.clone();
        if switch {
            cfg.bridge = None;
        } else {
            cfg.app_id = "cli_other".into();
        }
        fx.svc.replace_config_quietly(cfg);
        fx.svc.replace_config_quietly(original.clone());
        fx.svc.handle_user_send_action(&action(&t, "send_as_user_approve"));
        assert_eq!(fx.svc.send_as_user.tickets.lock().rows[&t.id].phase, Phase::Cancelled);
    }
    assert!(fx.feishu.personal_posts.lock().is_empty());
}

#[test]
fn footer_is_optional_validated_and_counted_in_the_frozen_body() {
    let mut settings = BridgeSettings::default();
    let mut args = json!({"as_user":true,"text":"Draft  \n"});
    for raw in ["", " \n\t "] {
        settings.send_as_user_footer = raw.into();
        assert_eq!(policy::freeze(&args, &settings).unwrap().body, "Draft  \n");
    }
    for invalid in ["a\rb", "a\0b", "a\nb", &"🤖".repeat(51)] {
        settings.send_as_user_footer = invalid.into();
        assert!(policy::freeze(&args, &settings).is_err());
    }
    settings.send_as_user_footer = "🤖".repeat(50);
    assert!(policy::freeze(&args, &settings).is_ok());
    settings.send_as_user_footer = "  🤖  ".into();
    args["text"] = " \t".into();
    assert!(policy::freeze(&args, &settings).is_err());
    args["text"] = "Draft\n\n🤖  \n".into();
    assert_eq!(policy::freeze(&args, &settings).unwrap().body, args["text"]);
    args["text"] = "x".repeat(7994).into();
    assert_eq!(policy::freeze(&args, &settings).unwrap().body.len(), 8000);
    args["title"] = "X".into();
    assert_eq!(policy::freeze(&args, &settings).err().unwrap().reply()["reason"], "payload_too_large");
}

#[tokio::test]
async fn dry_run_card_and_openapi_share_the_final_text_and_post() {
    use sha2::{Digest, Sha256};

    let fx = authorized().await;
    fx.svc.update_config(&json!({"bridge":{"send_as_user_footer":"  🤖 AI  "}})).unwrap();
    let body = "Draft\n\n🤖 AI";
    for (mode, title, expected) in [
        ("text", "", json!({"text":body})),
        ("post", "Title", json!({"zh_cn":{"title":"Title","content":[[{"tag":"md","text":body}]]}})),
    ] {
        let mut args = json!({"as_user":true,"chat_id":"oc_team","text":"Draft \n","mode":mode,"title":title,"dry_run":true});
        let preview = if title.is_empty() { body.to_owned() } else { format!("{title}\n{body}") };
        let hash = format!("{:x}", Sha256::digest(expected.to_string().as_bytes()));
        let dry = fx.svc.request_user_send(&args, None).await.unwrap();
        assert_eq!(dry["preview"], preview);
        assert_eq!(dry["payload_sha256"], hash);
        args["dry_run"] = false.into();
        let ticket = fx.svc.request_user_send(&args, None).await.unwrap();
        assert_eq!(ticket["payload_sha256"], hash);
        let t = fx.svc.send_as_user.tickets.lock().rows[ticket["ticket_id"].as_str().unwrap()].clone();
        assert_eq!(executor::request(&t).1["content"], expected.to_string());
        let Sent::Post { card, .. } = fx.feishu.sent().pop().unwrap() else { panic!() };
        assert!(card["body"]["elements"].as_array().unwrap().iter().any(|v| v["text"]["content"] == preview));
    }
}

#[tokio::test]
async fn no_implicit_delivery_or_unreviewable_body_and_no_scheduled_or_tainted_sources() {
    let off = fixture();
    assert_eq!(off.svc.request_user_send(&send(), None).await.unwrap_err().reply()["reason"], "feature_disabled");
    let fx = authorized().await;
    for args in [
        json!({"as_user":true,"text":"x"}),
        json!({"as_user":true,"chat_id":"oc_t","text":"x","files":[]}),
        json!({"as_user":true,"reply_to":"om_m","chat_id":"oc_t","text":"x"}),
        json!({"as_user":true,"text":"x","chat_id":"oc_a/../b"}),
        json!({"as_user":true,"chat_id":"oc_team","text":"x","send_as_user_footer":""}),
    ] {
        assert!(fx.svc.request_user_send(&args, None).await.is_err());
    }
    let mut large = send();
    large["text"] = "界".repeat(2667).into();
    assert_eq!(fx.svc.request_user_send(&large, None).await.unwrap_err().reply()["reason"], "payload_too_large");
    large["text"] = format!("{}END", "x".repeat(7997)).into();
    fx.svc.request_user_send(&large, None).await.unwrap();
    let Sent::Post { card, receive_id, receive_id_type, .. } = fx.feishu.sent().pop().unwrap() else { panic!() };
    assert_eq!(receive_id, OWNER);
    assert_eq!(receive_id_type, "open_id");
    assert_eq!(card["header"]["template"], "orange");
    assert!(card["body"]["elements"].as_array().unwrap().iter().any(|v| v["text"]["content"] == large["text"]));
    let mut binding = TopicBinding::new("block:job", "om_root", Utc::now());
    binding.scheduled_task_id = Some("scheduled".into());
    fx.svc.topics.write().set_binding(binding);
    assert_eq!(
        fx.svc.request_user_send(&send(), Some("block:job")).await.unwrap_err().reply()["reason"],
        "scheduled_task_blocked"
    );
    fx.svc.mark_block_collaborator_tainted("block:w1");
    for action in ["auth_login", "auth_import"] {
        let request = json!({"action":action, "origin_block":"block:w1"});
        let err = fx.svc.user_send_cli(&request, Some("block:other")).await.unwrap_err();
        assert_eq!(err.reply()["reason"], "collaborator_session_blocked");
        let err = fx.svc.user_send_cli(&json!({"action":action}), Some("block:job")).await.unwrap_err();
        assert_eq!(err.reply()["reason"], "scheduled_task_blocked");
    }
    let mut overridden = send();
    overridden["origin_block"] = "  block:w1  ".into();
    assert_eq!(
        fx.svc.request_user_send(&overridden, Some("block:other")).await.unwrap_err().reply()["reason"],
        "collaborator_session_blocked"
    );
    fx.svc.unbind_block("block:w1");
    assert!(fx.svc.check_source(Some("block:w1")).is_err());
    fx.svc.user_send_block_closed(" w1 ");
    assert!(fx.svc.check_source(Some("block:w1")).is_ok());
    overridden["origin_block"] = "  ".into();
    let created = fx.svc.request_user_send(&overridden, Some("block:w1")).await.unwrap();
    let book = fx.svc.send_as_user.tickets.lock();
    let ticket = &book.rows[created["ticket_id"].as_str().unwrap()];
    assert!(ticket.origin.is_none());
    assert!(ticket.source.contains("block:w1"));
}

#[tokio::test]
async fn replies_resolve_the_real_chat_and_external_and_allowlist_rules_apply() {
    let fx = authorized().await;
    {
        let mut chats = fx.feishu.chats.lock();
        chats.names.insert("oc_team".into(), "Demo team".into());
        chats.external.insert("oc_team".into(), true);
        chats.user_count.insert("oc_team".into(), 75);
        chats.messages.insert(
            "om_original".into(),
            vec![json!({"chat_id":"oc_team","body":{"content":json!({"text":"Original"}).to_string()}})],
        );
    }
    let reply = json!({"as_user":true,"reply_to":"om_original","text":"**Reply**","title":"Title","reply_in_thread":true});
    for args in [send(), reply.clone()] {
        assert_eq!(fx.svc.request_user_send(&args, None).await.unwrap_err().reply()["reason"], "external_chat_blocked");
    }
    let mut cfg = fx.svc.get_config();
    cfg.bridge = Some(
        json!({"allow_send_as_user":true,"send_as_user_allow_external":true,"send_as_user_allowed_targets":["oc_other"]}),
    );
    fx.svc.replace_config_quietly(cfg.clone());
    assert_eq!(fx.svc.request_user_send(&reply, None).await.unwrap_err().reply()["reason"], "target_not_allowlisted");
    cfg.bridge.as_mut().unwrap()["send_as_user_allowed_targets"] = json!(["oc_team"]);
    fx.svc.replace_config_quietly(cfg);
    let result = fx.svc.request_user_send(&reply, None).await.unwrap();
    assert_eq!(result["target"]["reply_preview"], "Original");
    assert_eq!(result["warnings"], json!(["external_chat", "large_chat"]));
    let t = fx.svc.send_as_user.tickets.lock().rows.values().next().unwrap().clone();
    assert_eq!(card::render(&t)["header"]["template"], "red");
    let (path, body) = executor::request(&t);
    assert_eq!(path, "/open-apis/im/v1/messages/om_original/reply");
    assert_eq!(body["reply_in_thread"], true);
    assert_eq!(body["msg_type"], "post");
    let post: Value = serde_json::from_str(body["content"].as_str().unwrap()).unwrap();
    assert_eq!(post["zh_cn"]["content"][0][0]["tag"], "md");
}

#[tokio::test]
async fn limits_hold_across_cancellations_and_expiry_is_swept() {
    let fx = authorized().await;
    let t = request(&fx).await;
    let second = request(&fx).await;
    let third = request(&fx).await;
    assert_eq!(fx.svc.request_user_send(&send(), None).await.unwrap_err().reply()["reason"], "rate_limited");
    let mut dry = send();
    dry["dry_run"] = true.into();
    assert_eq!(fx.svc.request_user_send(&dry, None).await.unwrap_err().reply()["reason"], "rate_limited");
    for row in [&t, &second, &third] {
        fx.svc.user_send_cli(&json!({"action":"cancel","ticket_id":row.id}), None).await.unwrap();
    }
    request(&fx).await;
    request(&fx).await;
    assert_eq!(fx.svc.request_user_send(&send(), None).await.unwrap_err().reply()["reason"], "rate_limited");
    fx.svc.user_oauth.set_now(Some(t.created + Time::minutes(6)));
    fx.svc.sweep_user_sends();
    assert_eq!(fx.svc.send_as_user.tickets.lock().pending_count(), 0);
    fx.svc.user_oauth.set_now(Some(t.created + Time::hours(2)));
    fx.svc.sweep_user_sends();
    assert!(fx.svc.send_as_user.tickets.lock().rows.is_empty());
}

#[tokio::test]
async fn revoke_during_refresh_neither_restores_the_grant_nor_sends() {
    let (fx, fake) = setup();
    let svc = &fx.svc;
    assert!(svc.oauth_handle_callback(&login(svc).await).await.ok);
    svc.user_oauth.set_now(Some(Utc::now() + Time::hours(3)));
    let t = request(&fx).await;
    let resume = Arc::new(tokio::sync::Notify::new());
    *fake.hold_refresh.lock() = Some(resume.clone());
    svc.handle_user_send_action(&action(&t, "send_as_user_approve"));
    tokio::time::timeout(Duration::from_secs(2), async {
        while fake.refreshes.load(Ordering::Relaxed) == 0 {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    svc.user_send_cli(&json!({"action":"auth_revoke"}), None).await.unwrap();
    resume.notify_one();
    tokio::time::timeout(Duration::from_secs(2), async {
        while svc.send_as_user.tickets.lock().rows[&t.id].phase == Phase::Sending {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    assert_eq!(svc.send_as_user.tickets.lock().rows[&t.id].phase, Phase::Failed);
    assert!(vault::Vault::new(&svc.state_dir).read(&svc.get_config()).is_err());
    assert!(fx.feishu.personal_posts.lock().is_empty());
}

#[tokio::test]
async fn restart_keeps_only_the_grant_and_new_input_blocks_a_pending_send() {
    let fx = authorized().await;
    let t = request(&fx).await;
    let a = action(&t, "send_as_user_approve");
    let restarted = FeishuService::new(fx.svc.state_dir.clone(), fx.bridge.clone());
    restarted.replace_config_quietly(fx.svc.get_config());
    restarted.set_messenger(fx.feishu.clone());
    assert!(restarted.send_as_user.vault.lock().read(&restarted.get_config()).is_ok());
    assert_eq!(restarted.handle_user_send_action(&a)["toast"]["type"], "warning");
    fx.svc.mark_block_collaborator_tainted("block:w1");
    fx.svc.handle_user_send_action(&a);
    assert_eq!(fx.svc.send_as_user.tickets.lock().rows[&t.id].phase, Phase::Cancelled);
    assert!(fx.feishu.personal_posts.lock().is_empty());
}

#[tokio::test]
async fn builtin_targets_use_known_bot_groups_and_only_accept_openapi_ids() {
    let fx = authorized().await;
    fx.svc.set_discovered_chats(vec![crate::im::FeishuDiscoveredChat {
        chat_id: "oc_sample".into(), name: "Sample team".into(), chat_mode: "group".into(),
    }]);
    let rows = fx.svc.user_send_cli(&json!({"action":"targets","query":"TEAM","limit":1}), None).await.unwrap();
    assert_eq!(rows["targets"][0]["id"], "oc_sample");
    for key in ["open_id", "chat_id", "reply_to"] {
        let args = json!({"as_user":true, key:"123456","text":"Example","dry_run":true});
        assert!(fx.svc.request_user_send(&args, None).await.is_err());
    }
    assert!(fx.feishu.personal_posts.lock().is_empty());
}

#[tokio::test]
async fn non_idempotent_unknown_is_retained_until_garbage_collection() {
    let fx = authorized().await;
    let t = request(&fx).await;
    let mut book = fx.svc.send_as_user.tickets.lock();
    let row = book.rows.get_mut(&t.id).unwrap();
    row.supports_idempotency = false;
    row.transition(Phase::Unknown, t.created);
    book.sweep(t.retry_until());
    assert_eq!(book.rows[&t.id].phase, Phase::Unknown);
    assert!(book.rows[&t.id].report().get("retry_deadline").is_none());
    book.sweep(t.created + Time::hours(1));
    assert!(book.rows.is_empty());
}
