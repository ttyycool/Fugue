//! Exercise the control socket and the same card payload parser as the long connection.
//! Both the bot and personal delivery are recorded locally. OAuth has no listener or network.
#![cfg(unix)]

use fugue_feishu::bridge::messenger::{RecordingMessenger, Sent};
use fugue_feishu::bridge::user_oauth::{OAuthError, OAuthTransport, TokenResponse, UserInfo};
use fugue_protocol::{FeishuConfigDto, FeishuDomain};
use fugue_server::{legacy_control::serve_legacy_control, settings_events, ServerState};
use futures_util::future::BoxFuture;
use serde_json::{json, Value};
use std::{sync::Arc, time::Duration};

const OWNER: &str = "ou_owner_example";

struct FakeOAuth;

impl OAuthTransport for FakeOAuth {
    fn exchange_code<'a>(
        &'a self,
        _: &'a str,
        _: &'a str,
        verifier: &'a str,
        _: &'a str,
        _: &'a str,
        _: FeishuDomain,
    ) -> BoxFuture<'a, Result<TokenResponse, OAuthError>> {
        assert!(!verifier.is_empty());
        Box::pin(async {
            Ok(TokenResponse {
                access_token: "synthetic-access".into(),
                refresh_token: "synthetic-rotation".into(),
                token_type: "Bearer".into(),
                expires_in: 7200,
                refresh_expires_in: Some(604800),
                scope: "offline_access im:message im:message.send_as_user".into(),
            })
        })
    }

    fn refresh<'a>(
        &'a self,
        _: &'a str,
        _: &'a str,
        _: &'a str,
        _: FeishuDomain,
    ) -> BoxFuture<'a, Result<TokenResponse, OAuthError>> {
        Box::pin(async { Err(OAuthError::NotAuthorized) })
    }

    fn user_info<'a>(&'a self, _: &'a str, _: FeishuDomain) -> BoxFuture<'a, Result<UserInfo, OAuthError>> {
        Box::pin(async { Ok(UserInfo { open_id: OWNER.into(), name: Some("Example".into()) }) })
    }
}

async fn until(mut ready: impl FnMut() -> bool) {
    tokio::time::timeout(Duration::from_secs(5), async {
        while !ready() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
}

fn button(recorder: &RecordingMessenger, op: &str) -> Option<(String, Value)> {
    recorder.sent().into_iter().rev().find_map(|posted| {
        let Sent::Post { receive_id, receive_id_type, card, id } = posted else { return None };
        assert_eq!(receive_id, OWNER);
        assert_eq!(receive_id_type, "open_id");
        assert_eq!(card["schema"], "2.0");
        assert!(!card.to_string().contains("synthetic-"));
        let payload = card["body"]["elements"]
            .as_array()?
            .iter()
            .map(|e| &e["behaviors"][0]["value"])
            .find(|v| v["op"] == op)?
            .clone();
        Some((id, payload))
    })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn personal_delivery_needs_the_owner_card_and_cli_wait_reports_the_outcome() {
    let root = std::path::Path::new("/tmp").join(format!("fg-su-{}", uuid::Uuid::new_v4().simple()));
    std::fs::create_dir_all(&root).unwrap();
    let state = ServerState::new(root.join("state"), None);
    let svc = state.feishu();
    let recorder = RecordingMessenger::new();
    svc.set_messenger(recorder.clone());
    svc.user_oauth().set_transport(Arc::new(FakeOAuth));
    svc.user_oauth().set_loopback_enabled(false);
    svc.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_sample".into(),
        app_secret: "example".into(),
        owner_open_id: OWNER.into(),
        receive_id: "oc_unrelated".into(),
        bridge: Some(json!({"allow_send_as_user":true,"send_as_user_footer":"AI draft"})),
        ..Default::default()
    });
    let control = root.join("control.sock");
    let listener = {
        let path = control.clone();
        let server = state.clone();
        tokio::spawn(async move { serve_legacy_control(server, &path).await })
    };
    until(|| control.exists()).await;
    let cli = |args: Vec<&'static str>| {
        let socket = control.to_string_lossy().into_owned();
        tokio::task::spawn_blocking(move || {
            let mut command = vec!["feishu"];
            command.extend(args);
            command.push("--json");
            fugue_cli::runner::run(command.into_iter().map(String::from).collect(), [("FUGUE_SOCKET".into(), socket)].into())
        })
    };

    settings_events::baseline(&state);
    let revision = state.settings_events().revision(settings_events::FEISHU);
    let login = svc.handle_feishu_cli("user_send", &json!({"action":"auth_login"}), None).await.unwrap();
    let state_id = login["auth_url"].as_str().unwrap().split("&state=").nth(1).unwrap().split('&').next().unwrap();
    let url = format!("{}?code=example&state={state_id}", login["redirect_uri"].as_str().unwrap());
    let response = svc.handle_feishu_cli("auth", &json!({"auth_action":"callback","callback_url":url}), None).await.unwrap();
    assert!(!response.to_string().contains("synthetic-"));
    settings_events::note(&state, settings_events::FEISHU, false);
    assert_eq!(state.settings_events().revision(settings_events::FEISHU), revision + 1);
    assert!(svc.handle_feishu_cli("auth", &json!({"auth_action":"token"}), None).await.is_err());
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_fugue-server"))
        .args(["ctl", "feishu", "send", "--as-user", "--chat", "oc_example", "--text", "--dry-run", "Draft", "--json"])
        .current_dir(&root)
        .env_clear()
        .env("HOME", &root)
        .env("FUGUE_SOCKET", &control)
        .output()
        .unwrap();
    assert!(output.status.success());
    let dry: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(dry["preview"], "Draft\n\nAI draft");
    assert!(recorder.sent().is_empty() && recorder.personal_posts.lock().is_empty());
    for (op, expected, code) in [("send_as_user_approve", "sent", 0), ("send_as_user_reject", "rejected", 1)] {
        recorder.clear();
        let run = cli(vec![
            "send",
            "--as-user",
            "--reply-to",
            "om_example",
            "--reply-in-thread",
            "--post",
            "**Draft**",
            "--wait",
            "--timeout",
            "1", // Shorter than the CLI's 1.5-second polling interval.
        ]);
        until(|| button(&recorder, op).is_some()).await;
        let (card, payload) = button(&recorder, op).unwrap();
        let event = |who: &str| {
            json!({
                "schema":"2.0", "header":{"event_id":uuid::Uuid::new_v4().to_string(),"event_type":"card.action.trigger"},
                "event":{"operator":{"open_id":who},"context":{"open_message_id":card,"open_chat_id":"oc_dm"},
                "action":{"value":payload}}
            })
            .to_string()
        };
        let bad = svc.handle_inbound_payload(event("ou_guest").as_bytes()).await.unwrap();
        assert_eq!(bad["toast"]["type"], "warning");
        let ack = tokio::time::timeout(Duration::from_secs(3), svc.handle_inbound_payload(event(OWNER).as_bytes()))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(ack["card"]["type"], "raw");
        assert_eq!(run.await.unwrap(), code);
        let report = svc
            .handle_feishu_cli("user_send", &json!({"action":"status","ticket_id":payload["ticket_id"]}), None)
            .await
            .unwrap();
        assert_eq!(report["status"], expected);
        if code == 0 {
            assert_eq!(report["message_id"], "om_personal");
            let content: Value =
                serde_json::from_str(recorder.personal_posts.lock()[0].1["content"].as_str().unwrap()).unwrap();
            assert_eq!(content["zh_cn"]["content"][0][0]["text"], "**Draft**\n\nAI draft");
            until(|| recorder.sent().iter().any(|s| matches!(s, Sent::Patch{message_id,card:body} if message_id == &card && body.to_string().contains("om_personal")))).await;
        }
        assert_eq!(recorder.personal_posts.lock().len(), 1);
    }
    let draft = svc
        .handle_feishu_cli("send", &json!({"as_user":true,"open_id":"ou_demo","text":"Cancel this draft"}), None)
        .await
        .unwrap();
    let id = draft["ticket_id"].as_str().unwrap();
    // Exercise the real CLI's JSON envelope as well as its process exit status.
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_fugue-server"))
        .args(["ctl", "feishu", "user-send", "cancel", id, "--json"])
        .current_dir(&root)
        .env_clear()
        .env("HOME", &root)
        .env("FUGUE_SOCKET", &control)
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(0));
    let cancelled: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(cancelled["ok"], true);
    assert_eq!(cancelled["ticket_id"], id);
    assert_eq!(cancelled["status"], "cancelled");
    let pending = svc
        .handle_feishu_cli("send", &json!({"as_user":true,"open_id":"ou_demo","text":"Other draft"}), None)
        .await
        .unwrap();
    assert_eq!(cli(vec!["user-send", "auth", "revoke"]).await.unwrap(), 0);
    let report = svc
        .handle_feishu_cli("user_send", &json!({"action":"status","ticket_id":pending["ticket_id"]}), None)
        .await
        .unwrap();
    assert_eq!(report["status"], "cancelled");
    assert_eq!(recorder.personal_posts.lock().len(), 1);
    listener.abort();
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(root);
}

fn install_example(root: &std::path::Path) {
    use std::fs;
    use std::os::unix::fs::PermissionsExt;
    let dir = root.join("plugins/example");
    fs::create_dir_all(&dir).unwrap();
    for path in [root.join("plugins"), dir.clone()] {
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let caps = json!({"auth_methods":["qr","credential_import"],"supports_idempotency":true,
        "supports_post":true,"supports_reply_in_thread":true,"target_types":["chat","person","reply"],
        "supports_list_targets":true,"warning":"Example provider"});
    let manifest = json!({"manifest_version":1,"protocol_version":1,"id":"example","name":"Example Provider",
        "version":"1.0.0","runtime":{"transport":"stdio-jsonrpc","command":"run","lifecycle":"on_demand"},
        "contributes":{"feishu.send_as_user":caps}});
    fs::write(dir.join("plugin.json"), manifest.to_string()).unwrap();
    fs::set_permissions(dir.join("plugin.json"), fs::Permissions::from_mode(0o600)).unwrap();
    fs::write(
        dir.join("run"),
        r#"#!/usr/bin/python3
import hashlib, json, os, sys
from pathlib import Path
from datetime import datetime, timezone, timedelta
data = Path(os.environ['FUGUE_PLUGIN_DATA_DIR'])
caps = json.loads(Path('plugin.json').read_text())['contributes']
caps['feishu.send_as_user']['supports_idempotency'] = False
ref = {'kind':'chat', 'chat_id':'234567', 'opaque':{'sample': True}}
poll_plan = Path('poll-plan')
polls = iter(poll_plan.read_text().split()) if poll_plan.exists() else None
for line in sys.stdin:
    q = json.loads(line)
    p, method = q['params'], q['method']
    with (data / 'calls').open('a') as f: print(method, file=f)
    answer = {'jsonrpc':'2.0', 'id':q['id']}
    account = {'account_id':'123456' if not (data/'changed').exists() else '123457', 'display_name':'Example'}
    if method == 'plugin.initialize':
        assert q['id'] == 1 and p['protocol_version'] == 1 and p['domain'] == 'feishu'
        r = {'plugin_id':'example','protocol_version':1,'plugin_version':'1.0.0','capabilities':caps}
    elif method == 'send_as_user.auth_status':
        assert isinstance(p['probe'],bool)
        r = {'authorized':True, 'account':account}
    elif method == 'send_as_user.auth_login_begin':
        assert p['include_qr_png']
        r = {'status':'qr_required', 'login_id':('qr_switch' if (data/'changed').exists() else 'qr_example') if p['force'] else 'qr_cancel',
             'qr_content':'sample', 'qr_png_base64':'iVBORw0KGgo=', 'poll_interval_ms':250,
             'expires_at':(datetime.now(timezone.utc)+timedelta(minutes=2)).isoformat()}
    elif method == 'send_as_user.auth_login_poll':
        assert p['login_id'] in ('qr_example','qr_switch')
        step = next(polls) if polls is not None else 'completed'
        if step in ('upstream_unavailable','login_not_found','not_authorized'):
            answer['error'] = {'code':-32001, 'message':'Example error', 'data':{'error_code':step}}
        r = {'status':step,'account':account}
    elif method == 'send_as_user.auth_login_cancel':
        assert p == {'login_id':'qr_example' if polls is not None else 'qr_cancel'}
        r = {'cancelled':True}
    elif method == 'send_as_user.auth_import':
        assert p['credential_kind'] == 'cookie_header' and p['credential'] == 'sample'
        r = {'status':'completed','account':account}
    elif method == 'send_as_user.auth_logout':
        r = {'revoked':True}
    elif method == 'send_as_user.list_targets':
        assert p['limit'] == 2 and p['query'] == 'Team'
        r = {'targets':[{'kind':'chat','id':'234567','display_name':'Example Team'}]}
    elif method == 'send_as_user.resolve' and p['target']['kind'] == 'reply':
        original = '@_user_1  DB_PASSWORD=samplevalue  ' + '界' * (180 if p['target']['id'] == 'om_long' else 4100)
        assert p['hints']['text_excerpt'] == original[:4000]
        assert p['hints']['chat_id'] == 'oc_team' and p['hints']['create_time_ms'] == 1234567890000
        r = {'account_id':account['account_id'],'account_display_name':'Example','target':{
            'kind':'reply','canonical_id':'345678','open_chat_id':'oc_team','display_name':'Example Team',
            'external':False,'reply_in_thread':False,'reply_preview':original if len(original)>4000 else None,
            'provider_target_ref':{'kind':'reply','message_id':'345678','chat_id':'234567'}}}
    elif method == 'send_as_user.resolve':
        assert p['target']['kind'] == 'chat'
        assert p['hints']['chat_id'] == (None if p['target']['id'].isdecimal() else p['target']['id'])
        chat = p['target']['id']
        if chat == '234567': chat = 'oc_team'
        if chat == 'oc_error':
            sys.stderr.write('synthetic-private'*20000)
            answer['error'] = {'code':-32001,'message':'synthetic-private','data':{'error_code':'target_unresolvable'}}
        r = {'account_id':account['account_id'],'account_display_name':'Example','target':{
            'kind':'chat','canonical_id':'234567','open_chat_id':chat,'display_name':'Example Team',
            'external':chat == 'oc_external','provider_target_ref':ref,'reply_in_thread':False}}
        if chat == 'oc_bad_ref': r['target']['provider_target_ref'] = {'bad':'x'*2048}
        if chat == 'oc_mismatch': r['target']['open_chat_id'] = 'oc_other'
    elif method == 'send_as_user.send':
        assert p['expected_account_id'] == account['account_id'] and p['provider_target_ref'] == ref
        assert p['ticket_id'] and p['idempotency_key'].startswith('fsu-')
        body = p['payload']
        assert body['msg_type']=='post' and body['title']=='Example'
        assert json.loads(body['frozen_content_json'])['zh_cn']['content'][0][0]['text'] == body['text']
        assert body['payload_sha256']==hashlib.sha256(body['frozen_content_json'].encode()).hexdigest()
        if body['text'] == 'Timeout':
            import time
            time.sleep(60)
        elif body['text'] == 'Bad response':
            r = {'status':'sent','message_id':'-123456'}
        elif body['text'] == 'Unknown\n\nAI draft':
            r = {'status':'unknown','error_code':'send_outcome_unknown','message':'synthetic-private'}
        else:
            assert body['text']=='**Draft**\n\nAI draft'
            r = {'status':'sent','message_id':'345678'}
    else:
        raise AssertionError(method)
    if 'error' not in answer: answer['result'] = r
    print(json.dumps(answer),flush=True)
"#,
    )
    .unwrap();
    fs::set_permissions(dir.join("run"), fs::Permissions::from_mode(0o700)).unwrap();
}

fn click(id: &str, payload: &Value) -> Vec<u8> {
    serde_json::to_vec(&json!({
        "schema":"2.0", "header":{"event_id":uuid::Uuid::new_v4().to_string(),"event_type":"card.action.trigger"},
        "event":{"operator":{"open_id":OWNER},"context":{"open_message_id":id,"open_chat_id":"oc_dm"},
            "action":{"value":payload}}
    }))
    .unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn external_provider_is_opt_in_and_only_the_frozen_owner_card_can_deliver() {
    let root = std::path::Path::new("/tmp").join(format!("provider-{}", uuid::Uuid::new_v4().simple()));
    install_example(&root);
    let state = ServerState::new(root.clone(), None);
    let svc = state.feishu();
    let recorder = RecordingMessenger::new();
    svc.set_messenger(recorder.clone());
    let data = root.join("plugin-data/example");
    let calls = || std::fs::read_to_string(data.join("calls")).unwrap_or_default();
    let deliveries = || calls().lines().filter(|m| *m == "send_as_user.send").count();
    let providers = svc.handle_settings_rpc("feishu.send_as_user.providers", &json!({})).await.unwrap();
    assert_eq!(providers["providers"][1]["id"], "plugin:example");
    let mut cfg = FeishuConfigDto {
        enabled: true,
        app_id: "cli_sample".into(),
        app_secret: "example".into(),
        owner_open_id: OWNER.into(),
        bridge: Some(json!({"send_as_user_provider":"plugin:example"})),
        ..Default::default()
    };
    svc.replace_config_quietly(cfg.clone());
    let call = |args: Value| async move { svc.handle_feishu_cli("user_send", &args, None).await };
    assert!(call(json!({"action":"auth_login"})).await.is_err());
    assert!(!data.exists());
    let settings = cfg.bridge.as_mut().unwrap();
    settings["allow_send_as_user"] = true.into();
    settings["send_as_user_footer"] = "AI draft".into();
    settings["send_as_user_allowed_targets"] = json!(["oc_team"]);
    svc.replace_config_quietly(cfg.clone());

    let login = call(json!({"action":"auth_login","deliver_dm":true,"force":true})).await.unwrap();
    assert_eq!(login["qr_content"], "sample");
    assert_eq!(login["dm_card_sent"], true);
    assert!(login.get("qr_png_base64").is_none());
    let (card_id, _) = button(&recorder, "send_as_user_login_cancel").unwrap();
    assert!(
        matches!(&recorder.sent()[0],Sent::Post{card,..} if card["config"]["enable_forward"]==false && card.to_string().contains("img_sample"))
    );
    until(|| {
        recorder.sent().iter().any(|s| {
            matches!(s,Sent::Patch{message_id,card} if message_id==&card_id
        && !card.to_string().contains("img_sample") && card.to_string().contains("Example"))
        })
    })
    .await;
    let done = call(json!({"action":"auth_poll","login_id":login["login_id"]})).await.unwrap();
    assert_eq!(done["status"], "completed");
    let qr = call(json!({"action":"auth_login"})).await.unwrap();
    assert_eq!(call(json!({"action":"auth_cancel","login_id":qr["login_id"]})).await.unwrap()["cancelled"], true);
    assert_eq!(call(json!({"action":"auth_import","credential":"sample"})).await.unwrap()["status"], "completed");
    assert_eq!(call(json!({"action":"targets","query":"Team","limit":2})).await.unwrap()["targets"][0]["id"], "234567");
    let draft = |chat: &str, text: &str| {
        json!({"action":"send","as_user":true,"chat_id":chat,
        "mode":"post","title":"Example","text":text})
    };
    let err = call(draft("oc_error", "Body")).await.unwrap_err();
    assert_eq!(err.code, "not_found");
    assert!(!err.message.contains("synthetic-private"));
    for (chat, expected) in [
        ("oc_external", "external_chat_blocked"),
        ("oc_other", "target_not_allowlisted"),
        ("oc_known", "external_chat_blocked"),
    ] {
        recorder.chats.lock().names.insert("oc_known".into(), "Other".into());
        recorder.chats.lock().external.insert("oc_known".into(), true);
        assert_eq!(call(draft(chat, "Body")).await.unwrap_err().reply()["reason"], expected);
    }
    assert_eq!(deliveries(), 0);
    for (body, expected) in [("**Draft**", "sent"), ("Unknown", "unknown")] {
        let ticket = call(draft("oc_team", body)).await.unwrap();
        assert_eq!(ticket["provider"], "plugin:example");
        assert!(!ticket.to_string().contains("opaque"));
        let (id, mut payload) = button(&recorder, "send_as_user_approve").unwrap();
        let ack = svc.handle_inbound_payload(&click(&id, &payload)).await.unwrap();
        assert_eq!(ack["card"]["type"], "raw");
        until(|| recorder.sent().iter().any(|s| matches!(s,Sent::Patch{message_id,..} if message_id==&id))).await;
        let report = call(json!({"action":"status","ticket_id":ticket["ticket_id"]})).await.unwrap();
        assert_eq!(report["status"], expected);
        if expected == "sent" {
            assert_eq!(report["message_id"], "345678");
        } else {
            assert_eq!(report["retryable"], false);
            assert!(report.get("retry_deadline").is_none());
            let Sent::Patch { card, .. } = recorder.sent().pop().unwrap() else { panic!() };
            assert!(!card.to_string().contains("send_as_user_retry"));
            assert!(!card.to_string().contains("synthetic-private"));
            assert!(card.to_string().contains("send_as_user_abandon"));
            payload["op"] = "send_as_user_retry".into();
            payload["attempt"] = "1".into();
            assert_eq!(svc.handle_inbound_payload(&click(&id, &payload)).await.unwrap()["toast"]["type"], "warning");
        }
    }
    let pending = call(draft("oc_team", "**Draft**")).await.unwrap();
    let (id, payload) = button(&recorder, "send_as_user_approve").unwrap();
    std::fs::write(data.join("changed"), "").unwrap();
    let switching = call(json!({"action":"auth_login","deliver_dm":true,"force":true})).await.unwrap();
    let (qr_card, _) = button(&recorder, "send_as_user_login_cancel").unwrap();
    until(|| {
        recorder.sent().iter().any(|s| {
            matches!(s, Sent::Patch{message_id,card}
        if message_id == &qr_card && card.to_string().contains("123457") && !card.to_string().contains("img_sample"))
        })
    })
    .await;
    let result = call(json!({"action":"auth_poll","login_id":switching["login_id"]})).await.unwrap();
    assert_eq!(result["status"], "completed");
    assert_eq!(call(json!({"action":"status","ticket_id":pending["ticket_id"]})).await.unwrap()["status"], "cancelled");
    assert_eq!(svc.handle_inbound_payload(&click(&id, &payload)).await.unwrap()["toast"]["type"], "warning");

    for revoke in [true, false] {
        call(draft("oc_team", "**Draft**")).await.unwrap();
        let (id, payload) = button(&recorder, "send_as_user_approve").unwrap();
        if revoke {
            call(json!({"action":"auth_revoke"})).await.unwrap();
        } else {
            cfg.bridge.as_mut().unwrap()["send_as_user_provider"] = "builtin:openapi".into();
            svc.replace_config_quietly(cfg.clone());
        }
        assert_eq!(svc.handle_inbound_payload(&click(&id, &payload)).await.unwrap()["toast"]["type"], "warning");
    }
    assert_eq!(deliveries(), 2);
    assert!(recorder.personal_posts.lock().is_empty());
    state.shutdown_all();
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn plugin_timeout_or_invalid_receipt_never_retries_and_dm_cancel_clears_qr() {
    let root = std::path::Path::new("/tmp").join(format!("provider-{}", uuid::Uuid::new_v4().simple()));
    install_example(&root);
    let state = ServerState::new(root.clone(), None);
    let svc = state.feishu();
    let recorder = RecordingMessenger::new();
    svc.set_messenger(recorder.clone());
    svc.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_sample".into(),
        app_secret: "example".into(),
        owner_open_id: OWNER.into(),
        bridge: Some(json!({"send_as_user_provider":"plugin:example","allow_send_as_user":true,
            "send_as_user_allowed_targets":["oc_team"]})),
        ..Default::default()
    });
    let call = |args: Value| async move { svc.handle_feishu_cli("user_send", &args, None).await };
    call(json!({"action":"auth_login","deliver_dm":true})).await.unwrap();
    let (card, payload) = button(&recorder, "send_as_user_login_cancel").unwrap();
    let wrong = svc.handle_inbound_payload(&click("om_wrong", &payload)).await.unwrap();
    assert_eq!(wrong["toast"]["type"], "warning");
    svc.handle_inbound_payload(&click(&card, &payload)).await.unwrap();
    until(|| {
        recorder.sent().iter().any(|s| {
            matches!(s,Sent::Patch{message_id,card:body} if message_id==&card
        && !body.to_string().contains("img_sample"))
        })
    })
    .await;
    let cancelled = call(json!({"action":"auth_poll","login_id":payload["login_id"]})).await.unwrap();
    assert_eq!(cancelled["status"], "cancelled");
    for id in ["oc_bad_ref", "oc_mismatch", "ou_wrong", "example", "012345"] {
        let result = call(json!({"action":"send","as_user":true,"chat_id":id,"text":"example","dry_run":true})).await;
        assert!(result.is_err());
    }
    for text in ["Timeout", "Bad response"] {
        let ticket = call(json!({"action":"send","as_user":true,"chat_id":"234567",
            "mode":"post","title":"Example","text":text}))
        .await
        .unwrap();
        assert_eq!(ticket["target"]["open_chat_id"], "oc_team");
        let (id, payload) = button(&recorder, "send_as_user_approve").unwrap();
        svc.handle_inbound_payload(&click(&id, &payload)).await.unwrap();
        tokio::time::timeout(Duration::from_secs(22), async {
            loop {
                let report = call(json!({"action":"status","ticket_id":ticket["ticket_id"]})).await.unwrap();
                if report["status"] != "sending" {
                    assert_eq!(report["status"], "unknown");
                    assert_eq!(report["retryable"], false);
                    break;
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        })
        .await
        .unwrap();
    }
    let calls = std::fs::read_to_string(root.join("plugin-data/example/calls")).unwrap();
    assert_eq!(calls.lines().filter(|m| *m == "send_as_user.send").count(), 2);
    assert_eq!(calls.lines().filter(|m| *m == "plugin.initialize").count(), 2);
    state.shutdown_all();
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn long_reply_uses_original_text_for_matching_and_only_a_redacted_preview_for_consent() {
    let root = std::path::Path::new("/tmp").join(format!("provider-{}", uuid::Uuid::new_v4().simple()));
    install_example(&root);
    let state = ServerState::new(root.clone(), None);
    let svc = state.feishu();
    let recorder = RecordingMessenger::new();
    svc.set_messenger(recorder.clone());
    svc.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_sample".into(),
        app_secret: "example".into(),
        owner_open_id: OWNER.into(),
        bridge: Some(json!({"send_as_user_provider":"plugin:example","allow_send_as_user":true})),
        ..Default::default()
    });
    for (id, count) in [("om_long", 180), ("om_limit", 4100)] {
        let text = format!("@_user_1  DB_PASSWORD=samplevalue  {}", "界".repeat(count));
        recorder.set_message_items(
            id,
            vec![json!({
                "message_id":id, "chat_id":"oc_team", "create_time":"1234567890000", "msg_type":"text",
                "body":{"content":json!({"text":text}).to_string()}
            })],
        );
        let args = json!({"action":"send","as_user":true,"reply_to":id,"text":"Reply"});
        let ticket = svc.handle_feishu_cli("user_send", &args, None).await.unwrap();
        assert_eq!(ticket["target"]["reply_to"], "345678");
        let preview = ticket["target"]["reply_preview"].as_str().unwrap();
        assert_eq!(preview.chars().count(), 120);
        assert!(preview.contains("[REDACTED_SECRET]"));
        assert!(ticket["target"].get("text_excerpt").is_none());
        assert!(!ticket.to_string().contains("samplevalue"));
        let Sent::Post { card, .. } = recorder.sent().pop().unwrap() else { panic!() };
        assert!(card.to_string().contains(preview));
        assert!(!card.to_string().contains("samplevalue"));
    }
    state.shutdown_all();
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn dm_login_retries_only_consecutive_transient_failures_and_cancels_on_failure() {
    for (plan, expected) in [
        (
            "upstream_unavailable upstream_unavailable scanned upstream_unavailable upstream_unavailable completed",
            "completed",
        ),
        ("upstream_unavailable upstream_unavailable upstream_unavailable upstream_unavailable", "failed"),
        ("login_not_found", "failed"),
        ("not_authorized", "failed"),
        ("expired", "expired"),
    ] {
        let root = std::path::Path::new("/tmp").join(format!("provider-{}", uuid::Uuid::new_v4().simple()));
        install_example(&root);
        std::fs::write(root.join("plugins/example/poll-plan"), plan).unwrap();
        let state = ServerState::new(root.clone(), None);
        let svc = state.feishu();
        let recorder = RecordingMessenger::new();
        svc.set_messenger(recorder.clone());
        svc.replace_config_quietly(FeishuConfigDto {
            enabled: true,
            app_id: "cli_sample".into(),
            app_secret: "example".into(),
            owner_open_id: OWNER.into(),
            bridge: Some(json!({"send_as_user_provider":"plugin:example","allow_send_as_user":true})),
            ..Default::default()
        });
        let args = json!({"action":"auth_login","deliver_dm":true,"force":true});
        let login = svc.handle_feishu_cli("user_send", &args, None).await.unwrap();
        let (card_id, _) = button(&recorder, "send_as_user_login_cancel").unwrap();
        until(|| recorder.sent().iter().any(|s| matches!(s, Sent::Patch { message_id, .. } if message_id == &card_id)))
            .await;
        let result = svc
            .handle_feishu_cli("user_send", &json!({"action":"auth_poll","login_id":login["login_id"]}), None)
            .await
            .unwrap();
        assert_eq!(result["status"], expected, "{plan}");
        assert_eq!(recorder.sent().len(), 2);
        let Sent::Patch { card, .. } = recorder.sent().pop().unwrap() else { panic!() };
        assert!(!card.to_string().contains("img_sample"));
        let calls = std::fs::read_to_string(root.join("plugin-data/example/calls")).unwrap();
        assert_eq!(calls.matches("send_as_user.auth_login_poll").count(), plan.split_whitespace().count());
        assert_eq!(calls.matches("send_as_user.auth_login_cancel").count(), usize::from(expected != "completed"));
        state.shutdown_all();
        std::fs::remove_dir_all(root).unwrap();
    }
}
