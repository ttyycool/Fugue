//! Replies in the server's topics: the owner's commands, collaborators with grants, read-only
//! guests, and the grants RPCs. Ported from the app's FeishuBridgeSyncTests
//! (`testThreeTierPermissionModelGrantQuotaExpiryAndRevoke`), FeishuBridgeSlashAndShareTests
//! (`/esc`) and FeishuBridgeTests (`/web` in a topic), against the server's handlers.

use serde_json::{json, Value};

use super::launcher_flow_tests::{card_action, deliver, fixture, Fixture, OWNER};
use super::messenger::Sent;
use fugue_conversations::i18n::l;

const ROOT: &str = "om_topic_root";
const GUEST: &str = "ou_5c1d9e8f7a6b5c4d3e2f1a0b9c8d7e6f";

fn bound() -> Fixture {
    let fx = fixture();
    fx.svc.bind_launched_block("block:w1", "session:work", "oc_group".into(), ROOT.into(), Some("om_topic_card".into()), "Codex");
    fx
}

fn reply(event: &str, message_id: &str, sender: &str, text: &str, mentions: &[(&str, &str)]) -> Value {
    let mut content = text.to_string();
    let mut list = Vec::new();
    for (i, (open_id, name)) in mentions.iter().enumerate() {
        let key = format!("@_user_{}", i + 1);
        content = format!("{key} {content}");
        list.push(json!({ "key": key, "id": { "open_id": open_id }, "name": name }));
    }
    json!({
        "schema": "2.0",
        "header": { "event_id": event, "event_type": "im.message.receive_v1" },
        "event": {
            "sender": { "sender_id": { "open_id": sender }, "sender_type": "user" },
            "message": {
                "message_id": message_id, "root_id": ROOT, "parent_id": ROOT, "chat_id": "oc_group",
                "chat_type": "group", "message_type": "text",
                "content": json!({ "text": content }).to_string(), "mentions": list
            }
        }
    })
}

fn writes(fx: &Fixture) -> Vec<String> {
    fx.bridge.writes.lock().iter().map(|(_, d)| d.clone()).collect()
}

fn topic_cards(fx: &Fixture) -> Vec<String> {
    fx.feishu
        .sent()
        .into_iter()
        .filter_map(|s| match s {
            Sent::Reply { root, card, .. } if root == ROOT => Some(card.to_string()),
            _ => None,
        })
        .collect()
}

#[tokio::test]
async fn the_owners_reply_is_typed_into_the_topics_terminal() {
    let fx = bound();
    deliver(&fx, reply("ev1", "om_r1", OWNER, "run the tests", &[])).await;
    // The text, then Enter once the terminal shows it (`agent_input`).
    assert_eq!(writes(&fx), vec!["run the tests", "\r"]);
}

#[tokio::test]
async fn a_guest_who_mentions_the_bot_is_told_once_that_the_thread_is_read_only() {
    let fx = bound();
    deliver(&fx, reply("ev1", "om_r1", GUEST, "let me in", &[(super::launcher_flow_tests::BOT, "Fugue")])).await;
    deliver(&fx, reply("ev2", "om_r2", GUEST, "please", &[(super::launcher_flow_tests::BOT, "Fugue")])).await;
    assert!(writes(&fx).is_empty(), "nothing typed for a guest");
    let cards = topic_cards(&fx);
    assert_eq!(cards.len(), 1, "told once: {cards:?}");
    assert!(cards[0].contains("Read-Only Shared Thread"));
    assert!(cards[0].contains(GUEST), "the notice mentions the guest");
    // Without a mention a guest's chatter is ignored.
    deliver(&fx, reply("ev3", "om_r3", "ou_other_guest", "hello", &[])).await;
    assert_eq!(topic_cards(&fx).len(), 1);
}

#[tokio::test]
async fn a_counted_grant_lets_a_collaborator_prompt_until_it_runs_out() {
    let fx = bound();
    deliver(&fx, reply("ev1", "om_g", OWNER, "/grant 2", &[(GUEST, "Alice")])).await;
    let cards = topic_cards(&fx);
    assert_eq!(cards.len(), 1, "{:?}", fx.feishu.sent());
    let grants = fx.svc.handle_grants_rpc("feishu.grants.list", &json!({})).unwrap();
    assert_eq!(grants["grants"].as_array().unwrap().len(), 1, "{grants}");
    assert_eq!(grants["grants"][0]["granteeOpenID"], json!(GUEST));
    assert_eq!(grants["grants"][0]["remainingMessages"], json!(2));
    assert_eq!(grants["grants"][0]["blockID"], json!("block:w1"));
    let revision = grants["revision"].as_u64().unwrap();

    deliver(&fx, reply("ev2", "om_c1", GUEST, "first", &[])).await;
    deliver(&fx, reply("ev3", "om_c2", GUEST, "second", &[])).await;
    deliver(&fx, reply("ev4", "om_c3", GUEST, "third", &[])).await;
    assert_eq!(writes(&fx), vec!["first", "\r", "second", "\r"], "two messages, then the grant is used up");
    assert!(fx.svc.status().grants_revision > revision);
    let after = fx.svc.handle_grants_rpc("feishu.grants.list", &json!({})).unwrap();
    assert!(after["grants"].as_array().unwrap().is_empty());
}

#[tokio::test]
async fn a_collaborator_may_not_use_the_owners_commands() {
    let fx = bound();
    deliver(&fx, reply("ev1", "om_g", OWNER, "/grant", &[(GUEST, "Alice")])).await;
    deliver(&fx, reply("ev2", "om_c1", GUEST, "/esc stop that", &[])).await;
    deliver(&fx, reply("ev3", "om_c2", GUEST, "/grant", &[("ou_friend", "Bob")])).await;
    assert!(writes(&fx).is_empty());
    let notices: Vec<String> = topic_cards(&fx).into_iter().filter(|c| c.contains("Permission Notice")).collect();
    assert_eq!(notices.len(), 2);
    let grants = fx.svc.handle_grants_rpc("feishu.grants.list", &json!({})).unwrap();
    assert_eq!(grants["grants"].as_array().unwrap().len(), 1, "Bob got nothing");
}

#[tokio::test]
async fn ungrant_takes_access_away() {
    let fx = bound();
    deliver(&fx, reply("ev1", "om_g", OWNER, "/grant", &[(GUEST, "Alice")])).await;
    deliver(&fx, reply("ev2", "om_u", OWNER, "/ungrant", &[(GUEST, "Alice")])).await;
    deliver(&fx, reply("ev3", "om_c1", GUEST, "still here?", &[])).await;
    assert!(writes(&fx).is_empty());
}

#[tokio::test]
async fn esc_interrupts_and_then_types_the_follow_up() {
    let fx = bound();
    deliver(&fx, reply("ev1", "om_e", OWNER, "/esc do it differently", &[])).await;
    assert_eq!(writes(&fx), vec!["\u{1b}", "do it differently", "\r"]);
    deliver(&fx, reply("ev2", "om_e2", OWNER, "/esc", &[])).await;
    assert_eq!(writes(&fx).len(), 4, "a bare /esc only interrupts");
}

#[tokio::test]
async fn web_sends_the_owner_a_writable_link_in_direct_messages() {
    let fx = bound();
    deliver(&fx, reply("ev1", "om_w", OWNER, "/web", &[])).await;
    let dm = fx.feishu.sent().into_iter().find_map(|s| match s {
        Sent::Post { receive_id, receive_id_type, card, .. } if receive_id == OWNER => Some((receive_id_type, card)),
        _ => None,
    });
    let (kind, card) = dm.expect("a direct message with the link");
    assert_eq!(kind, "open_id");
    assert!(card.to_string().contains("http"), "{card}");
    assert!(writes(&fx).is_empty(), "/web is not typed");
}

/// A press of one of the topic card's buttons, and what the bot answers and sends to whoever pressed.
async fn press(fx: &Fixture, event: &str, operator: &str, op: &str) -> (String, String, usize) {
    let mut payload = card_action(event, "om_topic_card", json!({ "op": op, "block": "block:w1" }), None);
    payload["event"]["operator"]["open_id"] = json!(operator);
    payload["event"]["context"]["open_chat_id"] = json!("oc_group");
    let toast = deliver(fx, payload).await.expect("an answer")["toast"].clone();
    let links = fx.feishu.sent().into_iter().filter(|s| matches!(s, Sent::Post { receive_id, card, .. }
        if receive_id == operator && card.to_string().contains("/s/"))).count();
    (toast["type"].as_str().unwrap().into(), toast["content"].as_str().unwrap().into(), links)
}

#[tokio::test]
async fn the_web_terminal_button_sends_a_link_to_whoever_may_have_one() {
    let fx = bound();
    // Without the Mac app too: the button is the server's.
    assert!(!fx.svc.status().app_inbound_connected);
    let sent = |writable: bool| {
        l(if writable {
            "Sent one-time writable web terminal link to your Direct Message."
        } else {
            "Sent read-only web terminal link to your Direct Message."
        })
    };
    let gone = l("Agent window is no longer open.");
    assert_eq!(press(&fx, "ev0", OWNER, "open_web_terminal").await, ("warning".into(), gone, 0));
    fx.bridge.run_agent(Some("codex"));
    assert_eq!(press(&fx, "ev1", OWNER, "open_web_terminal").await, ("success".into(), sent(true), 1));
    let refused = l("Only the session owner or granted collaborators (/grant @member) can open the web terminal.");
    assert_eq!(press(&fx, "ev2", GUEST, "open_web_terminal").await, ("warning".into(), refused, 0));

    // A collaborator's link and a guest's (where the owner allows guests) are read-only.
    deliver(&fx, reply("ev3", "om_g", OWNER, "/grant 2", &[(GUEST, "Alice")])).await;
    assert_eq!(press(&fx, "ev4", GUEST, "open_web_terminal").await, ("success".into(), sent(false), 1));
    let mut cfg = fx.svc.get_config();
    cfg.bridge = Some(json!({ "allow_guest_read_only_web_terminal": true, "allow_inbound_control": false }));
    fx.svc.replace_config_quietly(cfg);
    assert_eq!(press(&fx, "ev5", "ou_someone", "open_web_terminal").await, ("success".into(), sent(false), 1));
    // Without inbound control the owner may only look.
    assert_eq!(press(&fx, "ev6", OWNER, "open_web_terminal").await.1, sent(false));
    assert!(writes(&fx).is_empty());
}

#[tokio::test]
async fn a_button_this_version_does_not_know_is_answered() {
    let fx = bound();
    let reply_in_thread = l("Please reply directly in this topic thread to send prompts.");
    assert_eq!(press(&fx, "ev1", OWNER, "an_older_op").await, ("info".into(), reply_in_thread, 0));
    let owner_only = l("Only the paired Fugue owner can control this session.");
    assert_eq!(press(&fx, "ev2", GUEST, "an_older_op").await, ("warning".into(), owner_only, 0));
    let mut cfg = fx.svc.get_config();
    cfg.bridge = Some(json!({ "allow_inbound_control": false }));
    fx.svc.replace_config_quietly(cfg);
    let off = l("Inbound prompt control is disabled in Fugue settings.");
    assert_eq!(press(&fx, "ev3", OWNER, "an_older_op").await, ("warning".into(), off, 0));
}

#[tokio::test]
async fn the_grants_rpcs_apply_revoke_and_import_once() {
    let fx = bound();
    let svc = &fx.svc;
    let added = json!([{ "id": "chat:oc_group:ou_x", "granteeOpenID": "ou_x", "granteeName": "X", "scope": "chat",
                         "chatID": "oc_group", "createdAt": 800000000.0 }]);
    let reply = svc.handle_grants_rpc("feishu.grants.apply", &json!({ "added": added })).unwrap();
    assert_eq!(reply["grants"].as_array().unwrap().len(), 1);
    // The app's grants are taken only while the server has none.
    let import = svc
        .handle_grants_rpc("feishu.grants.import", &json!({ "grants": [], "pane_blocks": {} }))
        .unwrap();
    assert_eq!(import["imported"], json!(false));
    let reply = svc.handle_grants_rpc("feishu.grants.revoke", &json!({ "id": "chat:oc_group:ou_x" })).unwrap();
    assert_eq!(reply["removed"], json!(1));
    let app = json!([{ "id": "topic:9a1b…:ou_y", "granteeOpenID": "ou_y", "granteeName": "Y", "scope": "topic",
                       "chatID": "oc_group", "rootMessageID": ROOT,
                       "paneID": "6F1C3B2A-0D4E-4F5A-9B8C-7D6E5F4A3B2C", "createdAt": 800000000.0 }]);
    let import = svc
        .handle_grants_rpc(
            "feishu.grants.import",
            &json!({ "grants": app, "pane_blocks": { "6F1C3B2A-0D4E-4F5A-9B8C-7D6E5F4A3B2C": "block:w1" } }),
        )
        .unwrap();
    assert_eq!(import["imported"], json!(true), "{import}");
    assert_eq!(import["grants"][0]["blockID"], json!("block:w1"));
    let all = svc.handle_grants_rpc("feishu.grants.revoke", &json!({ "all": true })).unwrap();
    assert_eq!(all["removed"], json!(1));
    // The imported grant reaches the topic: Y may now prompt.
}

#[tokio::test]
async fn relay_opens_a_relay_launcher_whose_submit_hands_the_context_over() {
    let fx = bound();
    deliver(&fx, reply("ev1", "om_rel", OWNER, "/relay review the change", &[])).await;
    assert!(writes(&fx).is_empty(), "/relay is not typed");
    let (card_id, card) = fx
        .feishu
        .sent()
        .into_iter()
        .find_map(|s| match s {
            Sent::Post { card, id, .. } => Some((id, card)),
            _ => None,
        })
        .expect("the relay launcher");
    let text = card.to_string();
    assert!(text.contains("Agent Relay"), "{text}");
    assert!(text.contains("relay_role"));
    assert!(text.contains("review the change"));

    let submit = super::launcher_flow_tests::card_action(
        "ev2",
        &card_id,
        json!({ "op": "launcher_submit" }),
        Some(json!({ "launcher_form": { "relay_role": "debugFailure" } })),
    );
    let answer = deliver(&fx, submit).await.unwrap();
    assert_eq!(answer["toast"]["type"], json!("success"), "{answer}");
    let launch = fx.bridge.launches.lock()[0].clone();
    let prompt = launch["prompt"].as_str().unwrap();
    assert!(prompt.starts_with("[Fugue Agent Relay from"), "{prompt}");
    assert!(prompt.contains("block:w1"));
    assert!(prompt.contains("Handoff instruction: review the change"));
    assert!(launch["label"].as_str().unwrap().contains(" · "), "{launch}");
    let packet = fx.dir.join("repo/.fugue/relay/latest.md");
    assert!(packet.exists(), "the packet is written into the source's directory");
}

#[tokio::test]
async fn a_reply_in_a_topic_whose_session_exited_is_told_so() {
    let fx = fixture();
    fx.svc.topics.write().record_exited_root_message_ids(&[ROOT]);
    deliver(&fx, reply("ev1", "om_late", OWNER, "are you there?", &[])).await;
    assert!(writes(&fx).is_empty());
    let cards = topic_cards(&fx);
    assert_eq!(cards.len(), 1, "{:?}", fx.feishu.sent());
    assert!(cards[0].contains("Session Exited"));
    // A guest who does not mention the bot gets nothing.
    deliver(&fx, reply("ev2", "om_guest", GUEST, "hm", &[])).await;
    assert_eq!(topic_cards(&fx).len(), 1);
}
