//! Images, files and voice messages made into prompts. Ported from the app's
//! FeishuSendAndAttachmentsTests (parsing, file name sanitizer, upload file types, a bound
//! topic's file and audio delivery with a guest blocked before any download) and
//! FeishuInboundImageTests (downloader checks, quoting a cached image, the error card, an
//! image opening the launcher), against the server's handlers with a recording Feishu.

use std::time::{Duration, SystemTime};

use serde_json::{json, Value};

use super::*;
use crate::bridge::launcher_flow_tests::{deliver, fixture, Fixture, OWNER};
use crate::bridge::messenger::Sent;
use crate::inbound::{parse_inbound_payload, FeishuInboundEvent};

const ROOT: &str = "om_topic_root";
const GUEST: &str = "ou_5c1d9e8f7a6b5c4d3e2f1a0b9c8d7e6f";

fn bound() -> Fixture {
    let fx = fixture();
    fx.svc.bind_launched_block("block:w1", "session:work", "oc_dm".into(), ROOT.into(), Some("om_topic_card".into()), "Codex");
    fx
}

fn event(event_id: &str, message_id: &str, sender: &str, chat_type: &str, msg_type: &str, content: Value, parent: Option<&str>) -> Value {
    let mut message = json!({
        "message_id": message_id, "chat_id": "oc_dm", "chat_type": chat_type,
        "message_type": msg_type, "content": content.to_string()
    });
    if let Some(parent) = parent {
        message["root_id"] = json!(ROOT);
        message["parent_id"] = json!(parent);
    }
    json!({
        "schema": "2.0",
        "header": { "event_id": event_id, "event_type": "im.message.receive_v1" },
        "event": { "sender": { "sender_id": { "open_id": sender }, "sender_type": "user" }, "message": message }
    })
}

/// What was typed, a prompt's text and the Enter that follows it in its own write (`agent_input`)
/// joined again: "text\r". An Enter typed alone stays "\r".
fn writes(fx: &Fixture) -> Vec<String> {
    let mut typed: Vec<String> = Vec::new();
    for (_, data) in fx.bridge.writes.lock().iter() {
        match typed.last_mut() {
            Some(last) if data == "\r" && !last.ends_with('\r') && !last.starts_with('\u{1b}') => last.push('\r'),
            _ => typed.push(data.clone()),
        }
    }
    typed
}

fn pdf() -> ResourceBody {
    ResourceBody { content_type: "application/pdf".into(), bytes: b"%PDF-1.4\n".to_vec() }
}

fn png() -> ResourceBody {
    ResourceBody { content_type: "image/png; charset=binary".into(), bytes: vec![0x89, 0x50, 0x4E, 0x47, 1, 2] }
}

#[test]
fn parses_file_and_audio_messages() {
    let file = parse_inbound_payload(
        event("evt_file_1", "om_file_1", OWNER, "p2p", "file", json!({"file_key": "file_v3_abc", "file_name": "quarterly-report.pdf"}), Some(ROOT))
            .to_string()
            .as_bytes(),
    );
    let Some(FeishuInboundEvent::Message(file)) = file else { panic!("a message") };
    assert_eq!(file.message_type, "file");
    assert_eq!(file.file_attachments.len(), 1);
    assert_eq!(file.file_attachments[0].file_key, "file_v3_abc");
    assert_eq!(file.file_attachments[0].file_name.as_deref(), Some("quarterly-report.pdf"));
    assert_eq!(file.file_attachments[0].kind, FeishuAttachmentKind::File);
    assert_eq!(file.file_attachments[0].message_id, "om_file_1");

    let audio = parse_inbound_payload(
        event("evt_audio_1", "om_audio_1", OWNER, "p2p", "audio", json!({"file_key": "file_v3_voice", "duration": 3400}), None)
            .to_string()
            .as_bytes(),
    );
    let Some(FeishuInboundEvent::Message(audio)) = audio else { panic!("a message") };
    assert_eq!(audio.file_attachments[0].kind, FeishuAttachmentKind::Audio);
    assert_eq!(audio.file_attachments[0].duration_ms, Some(3400));

}

#[test]
fn file_names_are_sanitized_and_upload_types_inferred() {
    assert_eq!(sanitized_file_name(Some("../../secret/report:2026.pdf"), "application/pdf", FeishuAttachmentKind::File), "report_2026.pdf");
    assert_eq!(sanitized_file_name(None, "audio/ogg", FeishuAttachmentKind::Audio), "voice.opus");
    assert_eq!(sanitized_file_name(Some(".."), "application/zip", FeishuAttachmentKind::File), "attachment.zip");
    assert_eq!(sanitized_file_name(Some("memo"), "audio/mpeg", FeishuAttachmentKind::Audio), "memo.mp3");
    let long = format!("{}.txt", "a".repeat(200));
    assert_eq!(sanitized_file_name(Some(&long), "text/plain", FeishuAttachmentKind::File), format!("{}.txt", "a".repeat(100)));
    for (name, expected) in [("a.pdf", "pdf"), ("a.docx", "doc"), ("a.xlsx", "xls"), ("a.pptx", "ppt"), ("a.opus", "opus"), ("a.mp4", "mp4"), ("a.zip", "stream")] {
        assert_eq!(upload_file_type(std::path::Path::new(name)), expected, "{name}");
    }
    assert_eq!(
        resource_path("om_1/../bad", "img?foo=1#bar", "image").unwrap(),
        "/open-apis/im/v1/messages/om_1%2F..%2Fbad/resources/img%3Ffoo%3D1%23bar?type=image"
    );
    assert!(resource_path(" ", "img_1", "image").is_none());
    assert!(resource_path("om_1", "", "image").is_none());
}

#[test]
fn prompts_name_images_files_and_voice_messages_as_the_app_does() {
    fugue_conversations::i18n::set_thread_language(fugue_conversations::i18n::Language::English);
    let file = DownloadedAttachment {
        path: "/m/a/1234-design.pdf".into(),
        file_name: "design.pdf".into(),
        content_type: "application/pdf".into(),
        byte_count: 3,
        kind: FeishuAttachmentKind::File,
        duration_ms: None,
    };
    let voice = DownloadedAttachment {
        path: "/m/a/voice.opus".into(),
        file_name: "voice.opus".into(),
        content_type: "audio/ogg".into(),
        byte_count: 3,
        kind: FeishuAttachmentKind::Audio,
        duration_ms: Some(4200),
    };
    let img = vec!["/m/i/a.png".to_string()];
    assert_eq!(compose_prompt("", &img, &[]), "Please inspect this image: /m/i/a.png");
    assert_eq!(compose_prompt("", &[], std::slice::from_ref(&file)), "Please inspect this attachment:\n[Attached file (design.pdf): /m/a/1234-design.pdf]");
    assert_eq!(
        compose_prompt("summarize", &img, &[file.clone(), voice.clone(), file.clone()]),
        "summarize\n/m/i/a.png\n[Attached file (design.pdf): /m/a/1234-design.pdf]\n[Attached audio (4.2s): /m/a/voice.opus]"
    );
    assert_eq!(
        compose_prompt("", &[], &[DownloadedAttachment { duration_ms: None, ..voice }]),
        "Please inspect this attachment:\n[Attached audio: /m/a/voice.opus]"
    );
}

#[test]
fn saved_media_are_private_and_stale_files_are_swept() {
    let dir = std::env::temp_dir().join(format!("fugue-media-{}", uuid::Uuid::new_v4().simple()));
    let store = MediaStore::new(&dir);
    std::fs::create_dir_all(&store.images_dir).unwrap();
    let stale = store.images_dir.join("feishu-img-stale.png");
    std::fs::write(&stale, [0x89, 0x50]).unwrap();
    let old = std::fs::File::options().write(true).open(&stale).unwrap();
    old.set_modified(SystemTime::now() - Duration::from_secs(7200)).unwrap();
    drop(old);

    let path = store.save_image(&png()).unwrap();
    assert_eq!(path.extension().unwrap(), "png");
    assert_eq!(std::fs::read(&path).unwrap(), png().bytes);
    assert!(!stale.exists(), "files older than an hour are swept");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        assert_eq!(std::fs::metadata(&store.images_dir).unwrap().permissions().mode() & 0o777, 0o700);
    }
    let json_body = ResourceBody { content_type: "application/json".into(), bytes: b"{\"code\":99991672}".to_vec() };
    assert_eq!(store.save_image(&json_body), Err(DownloadError::UnexpectedContentType("application/json".into())));
    assert_eq!(store.save_image(&ResourceBody { content_type: "image/webp".into(), bytes: vec![] }), Err(DownloadError::EmptyBody));

    let reference = FeishuFileReference {
        message_id: "om_1".into(),
        file_key: "file_1".into(),
        file_name: Some("../notes.md".into()),
        kind: FeishuAttachmentKind::File,
        duration_ms: None,
    };
    let saved = store.save_attachment(&ResourceBody { content_type: "text/markdown".into(), bytes: b"# hi".to_vec() }, &reference).unwrap();
    assert_eq!(saved.file_name, "notes.md");
    assert!(saved.path.file_name().unwrap().to_string_lossy().ends_with("-notes.md"));
    assert_eq!(saved.path.parent().unwrap(), store.attachments_dir);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn download_errors_read_as_the_apps() {
    fugue_conversations::i18n::set_thread_language(fugue_conversations::i18n::Language::English);
    assert!(DownloadError::HttpStatus(403).describe(true).contains("im:resource"));
    assert_eq!(DownloadError::TooLarge(50 * 1_048_576).describe(false), "Attachment exceeds the 50 MB size limit.");
    assert_eq!(DownloadError::HttpStatus(500).describe(false), "Feishu attachment download failed with HTTP 500.");
    fugue_conversations::i18n::set_thread_language(fugue_conversations::i18n::Language::SimplifiedChinese);
    assert!(DownloadError::HttpStatus(403).describe(false).contains("飞书拒绝下载附件"));
}

#[tokio::test]
async fn the_owners_file_and_voice_message_reach_the_topic_and_a_guests_is_never_downloaded() {
    let fx = bound();
    fx.feishu.set_resource("om_guest_file", "file_secret", Ok(pdf()));
    fx.feishu.set_resource("om_owner_file", "file_pdf_1", Ok(pdf()));
    fx.feishu.set_resource("om_owner_audio", "file_aud_1", Ok(ResourceBody { content_type: "audio/ogg".into(), bytes: vec![1, 2, 3] }));

    let mut guest = event("ev_g", "om_guest_file", GUEST, "group", "file", json!({"file_key": "file_secret", "file_name": "secret.txt"}), Some(ROOT));
    guest["event"]["message"]["chat_id"] = json!("oc_dm");
    deliver(&fx, guest).await;
    assert!(fx.feishu.fetched_resources().is_empty(), "a guest is turned away before any download");
    assert!(writes(&fx).is_empty());

    deliver(&fx, event("ev_f", "om_owner_file", OWNER, "p2p", "file", json!({"file_key": "file_pdf_1", "file_name": "design.pdf"}), Some(ROOT))).await;
    deliver(&fx, event("ev_a", "om_owner_audio", OWNER, "p2p", "audio", json!({"file_key": "file_aud_1", "duration": 4200}), Some(ROOT))).await;
    assert_eq!(fx.feishu.fetched_resources(), vec!["om_owner_file/file_pdf_1", "om_owner_audio/file_aud_1"]);
    let typed = writes(&fx);
    assert_eq!(typed.len(), 2, "{typed:?}");
    assert!(typed[0].starts_with("Please inspect this attachment:\n[Attached file (design.pdf): "), "{}", typed[0]);
    assert!(typed[0].ends_with("-design.pdf]\r"));
    assert!(typed[1].contains("[Attached audio (4.2s): "), "{}", typed[1]);
    let path = typed[0].split(": ").nth(1).unwrap().trim_end_matches("]\r");
    assert_eq!(std::fs::read(path).unwrap(), pdf().bytes, "the file is where the prompt says");
}

#[tokio::test]
async fn a_reply_quoting_an_image_reuses_it_and_fetches_one_it_never_saw() {
    let fx = bound();
    fx.feishu.set_resource("om_img", "img_1", Ok(png()));
    deliver(&fx, event("ev1", "om_img", OWNER, "p2p", "image", json!({"image_key": "img_1"}), Some(ROOT))).await;
    // Quoting the image just sent: the cached file, no second download.
    deliver(&fx, event("ev2", "om_q1", OWNER, "p2p", "text", json!({"text": "what is this?"}), Some("om_img"))).await;
    assert_eq!(fx.feishu.fetched_resources(), vec!["om_img/img_1"]);
    let typed = writes(&fx);
    assert_eq!(typed.len(), 2, "{typed:?}");
    let first_path = typed[0].rsplit(' ').next().unwrap().trim_end_matches('\r').to_string();
    assert_eq!(typed[1], format!("what is this? {first_path}\r"));

    // Quoting an older message the server never saw: it is fetched and its file downloaded.
    fx.feishu.set_message_items(
        "om_old",
        vec![json!({"message_id": "om_old", "msg_type": "file", "body": {"content": "{\"file_key\":\"file_old\",\"file_name\":\"log.txt\"}"}})],
    );
    fx.feishu.set_resource("om_old", "file_old", Ok(ResourceBody { content_type: "text/plain".into(), bytes: b"boom".to_vec() }));
    deliver(&fx, event("ev3", "om_q2", OWNER, "p2p", "text", json!({"text": "why?"}), Some("om_old"))).await;
    let typed = writes(&fx);
    assert!(typed[2].starts_with("why?\n[Attached file (log.txt): "), "{}", typed[2]);

    // Replying to one of the topic's own cards brings nothing along.
    deliver(&fx, event("ev4", "om_q3", OWNER, "p2p", "text", json!({"text": "go on"}), Some("om_topic_card"))).await;
    assert_eq!(writes(&fx)[3], "go on\r");
}

#[tokio::test]
async fn a_failed_download_posts_the_error_card_and_types_nothing() {
    let fx = bound();
    fx.feishu.set_resource("om_img", "img_1", Err(DownloadError::HttpStatus(403)));
    deliver(&fx, event("ev1", "om_img", OWNER, "p2p", "image", json!({"image_key": "img_1"}), Some(ROOT))).await;
    assert!(writes(&fx).is_empty());
    let card = fx
        .feishu
        .sent()
        .into_iter()
        .find_map(|s| match s {
            Sent::Reply { root, card, .. } if root == ROOT => Some(card.to_string()),
            _ => None,
        })
        .expect("an error card in the topic");
    assert!(card.contains("Image Download Failed"), "{card}");
    assert!(card.contains("im:resource"), "{card}");

    // A file too large: the attachment card.
    fx.feishu.set_resource("om_big", "file_big", Err(DownloadError::TooLarge(MAX_ATTACHMENT_BYTES)));
    deliver(&fx, event("ev2", "om_big", OWNER, "p2p", "file", json!({"file_key": "file_big", "file_name": "big.bin"}), Some(ROOT))).await;
    assert!(writes(&fx).is_empty());
    assert!(fx.feishu.sent().iter().any(|s| matches!(s, Sent::Reply { card, .. } if card.to_string().contains("Attachment Download Failed") && card.to_string().contains("50 MB"))));
}

#[tokio::test]
async fn esc_with_an_image_downloads_it_before_interrupting() {
    let fx = bound();
    let post = |event_id: &str, message_id: &str, key: &str| {
        event(
            event_id,
            message_id,
            OWNER,
            "p2p",
            "post",
            json!({"title": "", "content": [[{"tag": "text", "text": "/esc look"}, {"tag": "img", "image_key": key}]]}),
            Some(ROOT),
        )
    };
    fx.feishu.set_resource("om_e1", "img_bad", Err(DownloadError::HttpStatus(500)));
    deliver(&fx, post("ev1", "om_e1", "img_bad")).await;
    assert!(writes(&fx).is_empty(), "no interrupt when the image cannot be had");
    fx.feishu.set_resource("om_e2", "img_ok", Ok(png()));
    deliver(&fx, post("ev2", "om_e2", "img_ok")).await;
    let typed = writes(&fx);
    assert_eq!(typed[0], "\u{1b}");
    assert!(typed[1].starts_with("look ") && typed[1].ends_with(".png\r"), "{typed:?}");
}

#[tokio::test]
async fn the_owners_new_file_opens_the_launcher_with_it_in_the_prompt() {
    let fx = fixture();
    fx.feishu.set_resource("om_new_file", "file_new", Ok(pdf()));
    let mut msg = event("ev1", "om_new_file", OWNER, "p2p", "file", json!({"file_key": "file_new", "file_name": "brief.pdf"}), None);
    msg["event"]["message"]["chat_id"] = json!("oc_dm");
    deliver(&fx, msg).await;
    let card = fx
        .feishu
        .sent()
        .into_iter()
        .find_map(|s| match s {
            Sent::Post { card, .. } | Sent::Reply { card, .. } => Some(card.to_string()),
            _ => None,
        })
        .expect("the launcher card");
    assert!(card.contains("[Attached file (brief.pdf): "), "{card}");

    // A new image that cannot be downloaded: the error card, no launcher.
    let fx = fixture();
    fx.feishu.set_resource("om_new_img", "img_x", Err(DownloadError::HttpStatus(500)));
    deliver(&fx, event("ev1", "om_new_img", OWNER, "p2p", "image", json!({"image_key": "img_x"}), None)).await;
    let sent = fx.feishu.sent();
    assert_eq!(sent.len(), 1, "{sent:?}");
    assert!(format!("{sent:?}").contains("Image Download Failed"));
}

/// The IM client's reading of a resource response, against a local HTTP server.
#[tokio::test]
async fn resource_responses_are_checked_and_capped() {
    use axum::http::header::CONTENT_TYPE;
    use axum::routing::get;
    let app = axum::Router::new()
        .route("/png", get(|| async { ([(CONTENT_TYPE, "image/png")], vec![0x89u8, 0x50, 0x4E, 0x47]) }))
        .route("/json", get(|| async { ([(CONTENT_TYPE, "application/json")], "{\"code\":1}") }))
        .route("/big", get(|| async { ([(CONTENT_TYPE, "image/jpeg")], vec![0xAAu8; 64]) }))
        .route("/empty", get(|| async { ([(CONTENT_TYPE, "image/webp")], Vec::<u8>::new()) }))
        .route("/denied", get(|| async { (axum::http::StatusCode::FORBIDDEN, "no") }));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let http = reqwest::Client::new();
    let get = |path: &str| http.get(format!("http://{addr}{path}")).send();
    let read = crate::im::read_capped_resource;
    assert_eq!(read(get("/png").await.unwrap(), true, 1024).await.unwrap().bytes, vec![0x89, 0x50, 0x4E, 0x47]);
    assert_eq!(read(get("/json").await.unwrap(), true, 1024).await, Err(DownloadError::UnexpectedContentType("application/json".into())));
    assert!(read(get("/json").await.unwrap(), false, 1024).await.is_ok(), "a file may be any type");
    assert_eq!(read(get("/big").await.unwrap(), true, 16).await, Err(DownloadError::TooLarge(16)));
    assert_eq!(read(get("/empty").await.unwrap(), true, 16).await, Err(DownloadError::EmptyBody));
    assert_eq!(read(get("/denied").await.unwrap(), true, 16).await, Err(DownloadError::HttpStatus(403)));
}

/// A reply quoting a file outside any topic opens the launcher with the downloaded file in its
/// context (`handleUnboundQuotedOrForwardedMessage`, through H1's quoted-message snapshot).
#[tokio::test]
async fn a_quoted_file_outside_a_topic_reaches_the_launchers_context() {
    let fx = fixture();
    fx.feishu.set_message_items(
        "om_old",
        vec![json!({"message_id": "om_old", "msg_type": "file", "body": {"content": "{\"file_key\":\"file_old\",\"file_name\":\"log.txt\"}"}})],
    );
    fx.feishu.set_resource("om_old", "file_old", Ok(ResourceBody { content_type: "text/plain".into(), bytes: b"boom".to_vec() }));
    let mut quote = event("ev_q", "om_q", OWNER, "p2p", "text", json!({"text": "why did it fail?"}), None);
    quote["event"]["message"]["parent_id"] = json!("om_old");
    quote["event"]["message"]["root_id"] = json!("om_old");
    deliver(&fx, quote).await;
    assert_eq!(fx.feishu.fetched_resources(), vec!["om_old/file_old"]);
    let card = fx
        .feishu
        .sent()
        .into_iter()
        .find_map(|s| match s {
            Sent::Post { card, .. } | Sent::Reply { card, .. } => Some(card.to_string()),
            _ => None,
        })
        .expect("the launcher card");
    assert!(card.contains("[Attached file (log.txt): "), "{card}");
}
