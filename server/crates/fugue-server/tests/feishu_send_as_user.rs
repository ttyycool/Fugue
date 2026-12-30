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
        bridge: Some(json!({"allow_send_as_user":true})),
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
    assert_eq!(cli(vec!["send", "--as-user", "--chat", "oc_example", "--dry-run", "Draft"]).await.unwrap(), 0);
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
