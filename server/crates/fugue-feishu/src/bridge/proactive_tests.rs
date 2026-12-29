//! `fugue feishu send|chats|status` in the server. Ported from the app's
//! FeishuSendAndAttachmentsTests (`testProactiveSendRoutesBoundThreadTopLevelAndCrossChat
//! SafelyWithMedia`), FeishuScheduleRoutingTests (`testLongBodyChunkingPreservesCodeFences
//! AndStaysWithinFeishuLimits`) and FeishuScheduleReviewFixesTests (`testF8ChunkedSendMidway
//! FailureReportsPartialCountMessageIDsAndRetryWarning`), with a recording Feishu.

use serde_json::{json, Value};

use super::*;
use crate::bridge::launcher_flow_tests::{fixture, Fixture, OWNER};
use crate::bridge::messenger::Sent;
use crate::im::FeishuDiscoveredChat;

const ROOT: &str = "om_topic_root";

fn bound() -> Fixture {
    let fx = fixture();
    fx.svc.bind_launched_block("block:w1", "session:work", "oc_origin_group".into(), ROOT.into(), Some("om_topic_card".into()), "Codex");
    fx
}

fn files(fx: &Fixture) -> (String, String) {
    let img = fx.dir.join("chart.png");
    let pdf = fx.dir.join("summary.pdf");
    std::fs::write(&img, [0x89, 0x50, 0x4E, 0x47]).unwrap();
    std::fs::write(&pdf, b"%PDF-1.4\n").unwrap();
    (img.to_string_lossy().into_owned(), pdf.to_string_lossy().into_owned())
}

#[tokio::test]
async fn a_send_goes_to_the_terminals_topic_unless_told_otherwise() {
    let fx = bound();
    fx.feishu.set_chats(Some(vec![
        FeishuDiscoveredChat { chat_id: "oc_origin_group".into(), name: "Origin Group".into(), chat_mode: "group".into() },
        FeishuDiscoveredChat { chat_id: "oc_target_group".into(), name: "Digest Group".into(), chat_mode: "group".into() },
    ]));
    let (img, pdf) = files(&fx);

    // 1. From inside the bound terminal: a card in its topic.
    let thread = fx
        .svc
        .handle_feishu_cli("send", &json!({"text": "Daily summary ready", "title": "Status", "mentions": [OWNER]}), Some("block:w1"))
        .await
        .unwrap();
    assert_eq!(thread["delivery"], json!("thread"));
    assert_eq!(thread["reply_to"], json!(ROOT));
    let reply = fx.feishu.sent().into_iter().rev().find_map(|s| match s {
        Sent::Reply { root, in_thread, card, .. } => Some((root, in_thread, card)),
        _ => None,
    });
    let (root, in_thread, card) = reply.expect("a card in the topic");
    assert_eq!((root.as_str(), in_thread), (ROOT, true));
    assert!(card.to_string().contains("Daily summary ready") && card.to_string().contains(OWNER));

    // 2. --chat with --top-level --no-quote, an image and a file: top level in that chat, never
    // the terminal's topic.
    let cross = fx
        .svc
        .handle_feishu_cli(
            "send",
            &json!({"text": "Morning AI News Digest", "title": "AI Daily", "chat_id": "oc_target_group", "top_level": true,
                    "no_quote": true, "images": [img], "files": [pdf]}),
            Some("block:w1"),
        )
        .await
        .unwrap();
    assert_eq!(cross["delivery"], json!("top_level"));
    assert_eq!(cross["receive_id"], json!("oc_target_group"));
    assert_eq!(cross["message_ids"].as_array().unwrap().len(), 3);
    assert_eq!(cross["uploaded_images"][0]["path"], json!(img));
    assert!(cross["uploaded_files"][0]["file_key"].as_str().unwrap().starts_with("file_fake_"));
    let sent = fx.feishu.sent();
    assert!(sent.iter().any(|s| matches!(s, Sent::Post { receive_id, .. } if receive_id == "oc_target_group")));
    let media: Vec<(MessageTarget, String)> = sent
        .iter()
        .filter_map(|s| match s {
            Sent::Message { target, msg_type, .. } => Some((target.clone(), msg_type.clone())),
            _ => None,
        })
        .collect();
    let top = MessageTarget::TopLevel { receive_id: "oc_target_group".into(), receive_id_type: "chat_id".into() };
    assert_eq!(media, vec![(top.clone(), "image".to_string()), (top, "file".to_string())]);
    assert_eq!(sent.iter().filter(|s| matches!(s, Sent::Upload { .. })).count(), 2);

    // 3. Text mode to a person.
    let dm = fx.svc.handle_feishu_cli("send", &json!({"text": "Ping", "mode": "text", "open_id": "ou_peer_1"}), Some("block:w1")).await.unwrap();
    assert_eq!(dm["mode"], json!("text"));
    let last = fx.feishu.sent().into_iter().rev().find_map(|s| match s {
        Sent::Message { target, msg_type, content, .. } => Some((target, msg_type, content)),
        _ => None,
    });
    assert_eq!(
        last.unwrap(),
        (MessageTarget::TopLevel { receive_id: "ou_peer_1".into(), receive_id_type: "open_id".into() }, "text".to_string(), json!({"text": "Ping"}))
    );

    // 4. chats and status.
    let chats = fx.svc.handle_feishu_cli("chats", &json!({}), None).await.unwrap();
    assert_eq!(chats["count"], json!(2));
    assert_eq!(chats["chats"][1], json!({"chat_id": "oc_target_group", "name": "Digest Group"}));
    let status = fx.svc.handle_feishu_cli("status", &json!({}), Some("block:w1")).await.unwrap();
    assert_eq!(status["enabled"], json!(true));
    assert_eq!(status["current_pane_topic"]["root_message_id"], json!(ROOT));
    assert_eq!(status["current_pane_topic"]["chat_id"], json!("oc_origin_group"));
    assert_eq!(status["bound_topics_count"], json!(1));
}

#[tokio::test]
async fn a_send_outside_any_topic_goes_to_the_bots_target_and_bad_requests_are_refused() {
    let fx = fixture();
    let plain = fx.svc.handle_feishu_cli("send", &json!({"text": "hello"}), None).await.unwrap();
    assert_eq!(plain["delivery"], json!("top_level"));
    assert_eq!(plain["receive_id"], json!(OWNER));
    assert_eq!(plain["receive_id_type"], json!("open_id"));

    let both = fx.svc.handle_feishu_cli("send", &json!({"text": "x", "chat_id": "oc_a", "open_id": "ou_b"}), None).await.unwrap_err();
    assert_eq!(both.message, "Specify either --chat or --open-id, not both");
    assert_eq!(both.code, "bad_request");
    let empty = fx.svc.handle_feishu_cli("send", &json!({}), None).await.unwrap_err();
    assert_eq!(empty.message, "Provide message text, --image, or --file");
    let missing = fx.svc.handle_feishu_cli("send", &json!({"images": ["/no/such/file.png"]}), None).await.unwrap_err();
    assert_eq!(missing.message, "Cannot find image file: /no/such/file.png");
    assert!(fx.feishu.sent().len() == 1, "nothing sent for refused requests");

    // A reply to a known topic root goes inside the topic; to another message, quoting it.
    fx.svc.bind_launched_block("block:w1", "session:work", "oc_dm".into(), ROOT.into(), None, "Codex");
    let r = fx.svc.handle_feishu_cli("send", &json!({"text": "x", "reply_to": ROOT}), None).await.unwrap();
    assert_eq!(r["delivery"], json!("thread"));
    let r = fx.svc.handle_feishu_cli("send", &json!({"text": "x", "reply_to": "om_other"}), None).await.unwrap();
    assert_eq!(r["delivery"], json!("reply"));
    // `fugue feishu title` sets the topic's title on its root cards (`feishu.topic.title`).
    let title = fx.svc.handle_feishu_cli("title", &json!({"title": "Release prep"}), Some("block:w1")).await.unwrap();
    assert_eq!(title["title"], json!("Release prep"));
    assert_eq!(title["pane_id"], json!("block:w1"));
    assert!(title.get("ok").is_none());
    let unbound = fx.svc.handle_feishu_cli("title", &json!({"title": "x"}), Some("block:none")).await.unwrap_err();
    assert_eq!(unbound.code, "not_found");
    let nowhere = fx.svc.handle_feishu_cli("title", &json!({"title": "x"}), None).await.unwrap_err();
    assert_eq!(nowhere.code, "bad_request");

    // Without credentials nothing is sent.
    let fx = fixture();
    let mut cfg = fx.svc.get_config();
    cfg.app_secret.clear();
    fx.svc.replace_config_quietly(cfg);
    let err = fx.svc.handle_feishu_cli("send", &json!({"text": "x"}), None).await.unwrap_err();
    assert_eq!((err.message.as_str(), err.code), ("Feishu bot credentials are not configured", "permission_denied"));
}

#[test]
fn long_bodies_split_at_breaks_and_keep_code_fences_balanced() {
    let fenced = "Intro line.\n\n```swift\nlet alpha = 1111111111111111\nlet beta = 2222222222222222\nlet gamma = 3333333333333333\nlet delta = 4444444444444444\n```\n\nOutro line.";
    let chunks = split_body_for_delivery(fenced, 85, true);
    assert!(chunks.len() > 1, "{chunks:?}");
    for chunk in &chunks {
        let fences = chunk.split('\n').filter(|l| l.trim().starts_with("```")).count();
        assert_eq!(fences % 2, 0, "balanced fences:\n{chunk}");
    }
    assert!(chunks[0].contains("Intro line."));
    assert!(chunks.last().unwrap().contains("Outro line."));

    let text = (1..=300).map(|i| format!("Line {i}: {}", "abcdef0123456789".repeat(10))).collect::<Vec<_>>().join("\n");
    let parts = split_body_for_delivery(&text, MAX_TEXT_MESSAGE_CHUNK_BYTES, false);
    assert!(parts.len() >= 3);
    assert!(parts.iter().all(|p| p.len() <= MAX_TEXT_MESSAGE_CHUNK_BYTES));
    assert_eq!(parts.join("\n").len(), text.len(), "cut at line breaks, nothing lost");
    // Multi-byte text is never cut inside a character.
    let cjk = "这是一段包含中文的长内容。".repeat(500);
    for part in split_body_for_delivery(&cjk, 1000, false) {
        assert!(part.len() <= 1000);
    }

    let dense = "\"".repeat(22_000);
    let cards = build_proactive_card_chunks(Some("Quotes"), &dense, &[], MAX_CARD_MARKDOWN_CHUNK_BYTES, MAX_ENCODED_CARD_BYTES);
    assert!(cards.len() > 1);
    assert!(cards.iter().all(|c| c.len() <= MAX_ENCODED_CARD_BYTES));
}

#[tokio::test]
async fn a_long_report_goes_as_numbered_cards_in_order_with_the_mention_on_the_first() {
    let fx = bound();
    let report = (1..=240)
        .map(|i| format!("## Section {i}\n{}", "这是一段包含中文和 Markdown 的长报告内容。".repeat(4)))
        .collect::<Vec<_>>()
        .join("\n\n");
    assert!(report.len() > 40_000);
    let resp = fx
        .svc
        .handle_feishu_cli("send", &json!({"text": report, "title": "Long Report", "mentions": [OWNER]}), Some("block:w1"))
        .await
        .unwrap();
    let ids = resp["message_ids"].as_array().unwrap();
    assert!(ids.len() >= 3);
    let cards: Vec<String> = fx
        .feishu
        .sent()
        .into_iter()
        .filter_map(|s| match s {
            Sent::Reply { root, in_thread: true, card, .. } if root == ROOT => Some(card.to_string()),
            _ => None,
        })
        .collect();
    assert_eq!(cards.len(), ids.len());
    for (i, card) in cards.iter().enumerate() {
        assert!(card.len() <= MAX_ENCODED_CARD_BYTES, "card {} is {} B", i + 1, card.len());
        assert!(card.contains(&format!("Long Report ({}/{})", i + 1, ids.len())), "{card}");
        assert_eq!(card.contains(OWNER), i == 0, "only the first card mentions");
    }
    assert!(cards[0].contains("Section 1\\n"));
    assert!(cards.last().unwrap().contains("Section 240"));
}

#[tokio::test]
async fn a_chunk_failing_midway_reports_what_was_sent_and_warns_against_a_retry() {
    let fx = fixture();
    let paragraph = "Line of report data with useful metrics and details.\n".repeat(40);
    let body = vec![paragraph; 24].join("\n\n");
    let total = build_proactive_card_chunks(Some("Long Report"), &body, &[], MAX_CARD_MARKDOWN_CHUNK_BYTES, MAX_ENCODED_CARD_BYTES).len();
    assert!(total >= 3);
    fx.feishu.fail_sends_after(Some(2));
    let failure = fx
        .svc
        .handle_feishu_cli("send", &json!({"text": body, "title": "Long Report", "chat_id": "oc_target_f8"}), None)
        .await
        .unwrap_err();
    assert!(failure.message.contains(&format!("Failed on chunk 3/{total} (already sent 2/{total} chunks; sent message_ids: [om_fake_1, om_fake_2])")), "{}", failure.message);
    assert!(failure.message.contains("Do not retry the entire message"));
    let reply = failure.reply();
    assert_eq!(reply["ok"], json!(false));
    assert_eq!(reply["partial_send"], json!(true));
    assert_eq!(reply["sent_chunks"], json!(2.0));
    assert_eq!(reply["total_chunks"], json!(total as f64));
    assert_eq!(reply["failed_chunk"], json!(3.0));
    assert_eq!(reply["sent_message_ids"], json!(["om_fake_1", "om_fake_2"]));
    assert_eq!(reply["message_ids"], json!(["om_fake_1", "om_fake_2"]));
    assert!(reply["retry_warning"].is_string());
    assert_eq!(failure.rpc_value()["failure"]["code"], json!("internal_error"));

    // The first chunk failing is a plain failure.
    let fx = fixture();
    fx.feishu.fail_sends_after(Some(0));
    let first = fx.svc.handle_feishu_cli("send", &json!({"text": "x", "mode": "text"}), None).await.unwrap_err();
    assert!(first.details.is_none());
    assert!(first.message.contains("fake failure"));
}

#[tokio::test]
async fn chats_fall_back_to_the_known_ones_and_fail_without_any() {
    let fx = fixture();
    fx.feishu.set_chats(None);
    let err = fx.svc.handle_feishu_cli("chats", &json!({}), None).await.unwrap_err();
    assert_eq!(err.code, "internal_error");
    fx.svc.set_discovered_chats(vec![FeishuDiscoveredChat { chat_id: "oc_k".into(), name: "Known".into(), chat_mode: "group".into() }]);
    let chats: Value = fx.svc.handle_feishu_cli("chats", &json!({}), None).await.unwrap();
    assert_eq!(chats["chats"], json!([{"chat_id": "oc_k", "name": "Known"}]));
}
