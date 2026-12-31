//! The user OAuth hosted by a scratch server with no Terminal app: the owner's `/auth login` in
//! a direct message gets the authorization link, the pasted callback saves the token, and
//! `fugue feishu auth status|token` (`feishu.cli`) report it. Feishu (messages and OAuth
//! endpoints) is faked, so nothing leaves the machine.

use fugue_feishu::bridge::messenger::{FeishuMessenger, RecordingMessenger, Sent};
use fugue_feishu::bridge::user_oauth::{OAuthError, OAuthTransport, TokenResponse, UserInfo};
use fugue_protocol::{FeishuConfigDto, FeishuDomain};
use fugue_server::ServerState;
use futures_util::future::BoxFuture;
use serde_json::{json, Value};
use std::sync::Arc;

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";

struct FakeOAuth;

impl OAuthTransport for FakeOAuth {
    fn exchange_code<'a>(&'a self, code: &'a str, _: &'a str, verifier: &'a str, _: &'a str, _: &'a str, _: FeishuDomain)
        -> BoxFuture<'a, Result<TokenResponse, OAuthError>> {
        assert_eq!(code, "pasted_code");
        assert!(!verifier.is_empty(), "PKCE verifier sent");
        Box::pin(async {
            Ok(TokenResponse {
                access_token: "u-token".into(),
                refresh_token: "ur-token".into(),
                token_type: "Bearer".into(),
                expires_in: 7200,
                refresh_expires_in: Some(604800),
                scope: "offline_access im:message:readonly".into(),
            })
        })
    }
    fn refresh<'a>(&'a self, _: &'a str, _: &'a str, _: &'a str, _: FeishuDomain) -> BoxFuture<'a, Result<TokenResponse, OAuthError>> {
        Box::pin(async { Err(OAuthError::NotAuthorized) })
    }
    fn user_info<'a>(&'a self, _: &'a str, _: FeishuDomain) -> BoxFuture<'a, Result<UserInfo, OAuthError>> {
        Box::pin(async { Ok(UserInfo { open_id: OWNER.into(), name: Some("Dana".into()) }) })
    }
}

fn dm(event: &str, text: &str) -> Value {
    json!({
        "schema": "2.0",
        "header": { "event_id": event, "event_type": "im.message.receive_v1" },
        "event": {
            "sender": { "sender_id": { "open_id": OWNER }, "sender_type": "user" },
            "message": { "message_id": format!("om_{event}"), "chat_id": "oc_dm", "chat_type": "p2p", "message_type": "text",
                "content": json!({ "text": text }).to_string() }
        }
    })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn auth_login_in_feishu_then_a_pasted_callback_stores_the_token_in_the_server() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::env::temp_dir().join(format!("fg-oauth-{short}"));
    let state = ServerState::new(root.join("state"), None);
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        language: Some("en".into()),
        ..FeishuConfigDto::default()
    });
    fugue_conversations::i18n::set_language(fugue_conversations::i18n::Language::English);
    let recorder = RecordingMessenger::new();
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);
    feishu.user_oauth().set_transport(Arc::new(FakeOAuth));
    feishu.user_oauth().set_loopback_enabled(false);

    feishu.handle_inbound_payload(dm("ev1", "/auth login").to_string().as_bytes()).await;
    let card = recorder
        .sent()
        .into_iter()
        .find_map(|s| match s {
            Sent::Reply { card, .. } => Some(card.to_string()),
            _ => None,
        })
        .expect("the authorization card");
    assert!(card.contains("accounts.feishu.cn/open-apis/authen/v1/authorize"), "{card}");
    let after = &card[card.find("state=").expect("a state in the link") + "state=".len()..];
    let state_param: String = after.chars().take_while(|c| c.is_ascii_hexdigit()).collect();
    assert_eq!(state_param.len(), 64);

    let paste = format!("http://127.0.0.1:14580/oauth/feishu/callback?code=pasted_code&state={state_param}");
    feishu.handle_inbound_payload(dm("ev2", &paste).to_string().as_bytes()).await;
    assert!(recorder.sent().iter().any(|s| matches!(s, Sent::Reply { card, .. } if card.to_string().contains("Authorized Feishu user OAuth for Dana"))));

    let status = fugue_server::feishu_cli::rpc(&state, &json!({ "subcommand": "auth", "args": { "auth_action": "status" } })).await.unwrap();
    assert_eq!(status["reply"]["authorized"], json!(true), "{status}");
    let token = fugue_server::feishu_cli::rpc(&state, &json!({ "subcommand": "auth", "args": { "auth_action": "token" } })).await.unwrap();
    assert_eq!(token["reply"]["access_token"], json!("u-token"));
    assert!(root.join("state/secrets/feishu-user-oauth.json").exists());
    assert!(feishu.status().user_oauth_revision > 1);

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
