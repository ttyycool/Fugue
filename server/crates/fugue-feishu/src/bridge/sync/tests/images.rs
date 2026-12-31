//! The images of this computer a reply names, in its card (`sync::images`): uploaded once,
//! never holding the reply up, and text as before whenever Feishu does not get or take them.

use std::io::Write;
use std::path::Path;

use super::*;

/// A PNG of one colour, `width` x `height`.
fn png(width: u32, height: u32, shade: u8) -> Vec<u8> {
    let chunk = |kind: &[u8], data: &[u8]| {
        let mut crc = flate2::Crc::new();
        crc.update(kind);
        crc.update(data);
        [&(data.len() as u32).to_be_bytes(), kind, data, &crc.sum().to_be_bytes()].concat()
    };
    let row = [&[0u8], vec![shade; width as usize].as_slice()].concat();
    let mut pixels = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::fast());
    pixels.write_all(&row.repeat(height as usize)).unwrap();
    let header = [&width.to_be_bytes()[..], &height.to_be_bytes(), &[8, 0, 0, 0, 0]].concat();
    [b"\x89PNG\r\n\x1a\n".as_slice(), &chunk(b"IHDR", &header), &chunk(b"IDAT", &pixels.finish().unwrap()), &chunk(b"IEND", b"")].concat()
}

fn wait_for_images(fx: &Fx, image_wait: Duration) {
    let timing = SyncTiming { image_wait, ..fx.svc.sync.timing() };
    fx.svc.set_sync_timing(timing);
}

/// A topic whose agent is at work, and the card its turn goes into.
async fn working(fx: &Fx) -> String {
    let card = bound(fx).await.streaming_message_id;
    fx.bridge.set_phase(BLOCK, Phase::Working, 1);
    card
}

/// The agent has replied `reply`; the cards follow.
async fn replies(fx: &Fx, reply: &str) {
    let reply = format!("⏺ {}", reply.replace('\n', "\n  "));
    let rows: Vec<&str> = ["> look", ""].into_iter().chain(reply.split('\n')).collect();
    set_record(fx, BLOCK, &rows);
    fx.svc.sync_tick().await;
}

/// The image elements of a card sent, as `key size`.
fn images_of(card: &str) -> Vec<String> {
    let card: Value = serde_json::from_str(card).unwrap();
    let elements = card["body"]["elements"].as_array().unwrap();
    elements.iter().filter(|e| e["tag"] == "img").map(|e| format!("{} {}", e["img_key"].as_str().unwrap(), e["size"].as_str().unwrap())).collect()
}

fn last_patch(fx: &Fx, card: &str) -> String {
    fx.feishu.patches_of(card).last().cloned().expect("the card was updated")
}

/// Whether a card sent, which is JSON, has `text` in it (a Windows path's `\` is written `\\` there).
fn says(card: &str, text: &str) -> bool {
    card.contains(json!(text).to_string().trim_matches('"'))
}

fn write(path: &Path, bytes: &[u8]) -> String {
    std::fs::write(path, bytes).unwrap();
    path.to_string_lossy().into_owned()
}

#[tokio::test]
async fn an_image_a_reply_names_shows_in_its_card_and_is_uploaded_once() {
    let fx = fixture();
    let card = working(&fx).await;
    let bytes = png(1440, 900, 40);
    let shot = write(&fx.dir.join("shot.png"), &bytes);

    replies(&fx, &format!("Saved to {shot}.")).await;
    let sent = last_patch(&fx, &card);
    assert_eq!(images_of(&sent), ["img_1 278px 174px"]);
    assert!(says(&sent, &format!("Saved to {shot}.")), "its path stays: {sent}");
    assert_eq!(*fx.feishu.uploads.lock(), [("cli_sync".to_string(), "image.png".to_string(), bytes)]);

    // The turn goes on, and ends.
    for more in ["And more.", "And more. And more."] {
        replies(&fx, &format!("Saved to {shot}.\n\n{more}")).await;
        assert_eq!(images_of(&last_patch(&fx, &card)), ["img_1 278px 174px"]);
    }
    fx.bridge.set_phase(BLOCK, Phase::Done, 1);
    fx.svc.sync_tick().await;
    let done = last_patch(&fx, &card);
    assert!(done.contains("<at id=") && images_of(&done).len() == 1, "{done}");
    assert_eq!(fx.feishu.uploads.lock().len(), 1);
    assert!(fx.feishu.replies().is_empty() && fx.feishu.posts().is_empty(), "one card all along");
}

#[tokio::test]
async fn a_file_written_again_is_uploaded_again_and_so_is_one_for_another_bot() {
    let fx = fixture();
    let card = working(&fx).await;
    let shot = write(&fx.dir.join("shot.png"), &png(100, 80, 1));
    replies(&fx, &format!("See {shot}")).await;
    assert_eq!(images_of(&last_patch(&fx, &card)), ["img_1 100px 80px"]);

    write(Path::new(&shot), &png(60, 90, 2));
    replies(&fx, &format!("See {shot}\n\nAgain.")).await;
    assert_eq!(images_of(&last_patch(&fx, &card)), ["img_2 60px 90px"]);

    let mut other = fx.svc.get_config();
    other.app_id = "cli_other".into();
    fx.svc.replace_config_quietly(other);
    replies(&fx, &format!("See {shot}\n\nAgain and again.")).await;
    assert_eq!(images_of(&last_patch(&fx, &card)), ["img_3 60px 90px"]);
    let bots: Vec<String> = fx.feishu.uploads.lock().iter().map(|(bot, ..)| bot.clone()).collect();
    assert_eq!(bots, ["cli_sync", "cli_sync", "cli_other"]);
}

#[tokio::test]
async fn an_image_feishu_does_not_get_stays_a_path_and_is_not_tried_with_every_update() {
    let fx = fixture();
    let card = working(&fx).await;
    let shot = write(&fx.dir.join("shot.png"), &png(100, 80, 1));
    *fx.feishu.refusing_uploads.lock() = Some("Feishu API error (http=400, code=99991672): Access denied".into());
    for reply in ["One.", "One. Two.", "One. Two. Three."] {
        replies(&fx, &format!("See {shot}\n\n{reply}")).await;
        let sent = last_patch(&fx, &card);
        assert!(images_of(&sent).is_empty() && says(&sent, &shot) && says(&sent, reply), "{sent}");
    }
    assert_eq!(fx.feishu.uploads.lock().len(), 1);
    fx.feishu.clear();
    fx.bridge.set_phase(BLOCK, Phase::Working, 1);
    fx.svc.sync_tick().await;
    assert!(fx.feishu.sent().is_empty(), "nothing is waited for: {:?}", fx.feishu.sent());
}

#[tokio::test]
async fn a_slow_upload_does_not_hold_the_reply_and_its_image_is_added_once() {
    let fx = fixture();
    let card = working(&fx).await;
    wait_for_images(&fx, Duration::from_millis(30));
    let gate = Arc::new(tokio::sync::Semaphore::new(0));
    *fx.feishu.slow_uploads.lock() = Some(Arc::clone(&gate));
    let shot = write(&fx.dir.join("shot.png"), &png(100, 80, 1));

    fx.bridge.set_phase(BLOCK, Phase::Done, 1);
    let started = std::time::Instant::now();
    replies(&fx, &format!("See {shot}")).await;
    assert!(started.elapsed() < Duration::from_secs(5), "the reply waited {:?}", started.elapsed());
    let sent = last_patch(&fx, &card);
    assert!(images_of(&sent).is_empty() && says(&sent, &shot), "{sent}");

    // Nothing more goes out while it is on its way, whatever time that takes.
    fx.feishu.clear();
    fx.svc.sync_tick().await;
    assert!(fx.feishu.sent().is_empty(), "{:?}", fx.feishu.sent());

    let_through(&gate, 1).await;
    fx.svc.sync_tick().await;
    assert_eq!(fx.feishu.patches_of(&card).len(), 1);
    assert_eq!(images_of(&last_patch(&fx, &card)), ["img_1 100px 80px"]);
    assert_eq!(fx.feishu.sent().len(), 1, "that card alone is updated: {:?}", fx.feishu.sent());

    fx.feishu.clear();
    fx.svc.sync_tick().await;
    assert!(fx.feishu.sent().is_empty(), "once: {:?}", fx.feishu.sent());
    assert_eq!(fx.feishu.uploads.lock().len(), 1);
}

/// The late image belongs to the card that was recalled; the one sent in its place has its own.
#[tokio::test]
async fn a_late_image_goes_to_the_card_that_is_there() {
    let fx = fixture_with(json!({ "repost_finished_turn_cards": true }));
    let first = working(&fx).await;
    wait_for_images(&fx, Duration::from_millis(30));
    let gate = Arc::new(tokio::sync::Semaphore::new(0));
    *fx.feishu.slow_uploads.lock() = Some(Arc::clone(&gate));
    let shot = write(&fx.dir.join("shot.png"), &png(100, 80, 1));
    replies(&fx, &format!("See {shot}")).await;
    fx.bridge.set_phase(BLOCK, Phase::Done, 1);
    fx.svc.sync_tick().await;
    let (_, again, _) = fx.feishu.replies().last().cloned().expect("the finished card was sent again");
    assert!(fx.feishu.sent().contains(&Sent::Delete { id: first.clone() }));

    fx.feishu.clear();
    let_through(&gate, 1).await;
    fx.svc.sync_tick().await;
    assert_eq!(images_of(&last_patch(&fx, &again)), ["img_1 100px 80px"]);
    assert_eq!(fx.feishu.sent().len(), 1, "{:?}", fx.feishu.sent());
}

/// The `uploads` that wait at the gate go through.
async fn let_through(gate: &tokio::sync::Semaphore, uploads: usize) {
    gate.add_permits(uploads);
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while gate.available_permits() > 0 && std::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    tokio::time::sleep(Duration::from_millis(20)).await;
}

/// A card of a turn at work, sent while its image waits for a permit of the gate; the feed cleared.
async fn waiting_for_its_image(fx: &Fx) -> (String, Arc<tokio::sync::Semaphore>) {
    let card = working(fx).await;
    wait_for_images(fx, Duration::from_millis(30));
    let gate = Arc::new(tokio::sync::Semaphore::new(0));
    *fx.feishu.slow_uploads.lock() = Some(Arc::clone(&gate));
    let shot = write(&fx.dir.join("shot.png"), &png(100, 80, 1));
    replies(fx, &format!("See {shot}")).await;
    assert!(images_of(&last_patch(fx, &card)).is_empty());
    fx.feishu.clear();
    (card, gate)
}

/// The image is there now, and a pass follows.
async fn image_arrives(fx: &Fx, gate: &tokio::sync::Semaphore) {
    let_through(gate, 1).await;
    fx.svc.sync_tick().await;
}

#[tokio::test]
async fn an_image_that_comes_after_the_agent_exited_leaves_its_card_exited() {
    let fx = fixture();
    let (card, gate) = waiting_for_its_image(&fx).await;
    fx.bridge.edit(BLOCK, |b| b.exited = Some(0));
    fx.svc.sync_tick().await;
    assert!(last_patch(&fx, &card).contains("Exited"), "{}", last_patch(&fx, &card));
    fx.feishu.clear();
    image_arrives(&fx, &gate).await;
    let shown = last_patch(&fx, &card);
    assert!(shown.contains("Exited") && images_of(&shown).len() == 1, "{shown}");
    assert_eq!(fx.feishu.sent().len(), 1, "{:?}", fx.feishu.sent());
}

#[tokio::test]
async fn an_image_that_comes_after_its_topic_ended_changes_no_card() {
    // Unbound, its cards left as they are.
    let fx = fixture();
    let (_, gate) = waiting_for_its_image(&fx).await;
    fx.svc.unbind_block(BLOCK);
    fx.bridge.remove(BLOCK);
    image_arrives(&fx, &gate).await;
    assert!(fx.feishu.sent().is_empty(), "{:?}", fx.feishu.sent());

    // Exited, and the card could not be told so.
    let fx = fixture();
    let (card, gate) = waiting_for_its_image(&fx).await;
    fx.feishu.fail_patches(&card, Some(1), "Feishu API error (http=400, code=230099): fake failure");
    fx.bridge.edit(BLOCK, |b| b.exited = Some(0));
    fx.svc.sync_tick().await;
    fx.feishu.clear();
    image_arrives(&fx, &gate).await;
    assert!(fx.feishu.patches_of(&card).is_empty(), "it would go back to working: {:?}", fx.feishu.sent());
}

#[tokio::test]
async fn a_card_that_could_not_be_updated_gets_no_late_image() {
    let fx = fixture();
    let (card, gate) = waiting_for_its_image(&fx).await;
    // The card is closed as a prompt comes, which Feishu does not take.
    fx.feishu.fail_patches(&card, Some(1), "network down");
    deliver_prompt(&fx, "next").await;
    fx.feishu.clear();
    image_arrives(&fx, &gate).await;
    assert!(fx.feishu.patches_of(&card).is_empty(), "{:?}", fx.feishu.sent());
}

#[tokio::test]
async fn a_late_image_waits_while_something_else_works_on_the_topic() {
    let fx = fixture();
    let (card, gate) = waiting_for_its_image(&fx).await;
    assert!(fx.svc.sync.locks.try_lock(BLOCK, "a prompt"));
    image_arrives(&fx, &gate).await;
    assert!(fx.feishu.sent().is_empty(), "{:?}", fx.feishu.sent());
    assert!(fx.svc.sync.locks.describe_holder(BLOCK).contains("a prompt"), "its lock is left to it");

    fx.svc.sync.locks.unlock(BLOCK);
    fx.svc.sync_tick().await;
    assert_eq!(images_of(&last_patch(&fx, &card)), ["img_1 100px 80px"]);
    assert!(!fx.svc.sync.locks.is_locked(BLOCK));
}

#[tokio::test]
async fn an_image_and_more_text_come_in_one_update() {
    let fx = fixture();
    let (card, gate) = waiting_for_its_image(&fx).await;
    let_through(&gate, 1).await;
    replies(&fx, &format!("See {}\n\nAnd more.", fx.dir.join("shot.png").display())).await;
    assert_eq!(fx.feishu.patches_of(&card).len(), 1, "{:?}", fx.feishu.sent());
    let shown = last_patch(&fx, &card);
    assert!(shown.contains("And more.") && images_of(&shown).len() == 1, "{shown}");
}

/// Topics are synced one after another: slow images of several do not add up.
#[tokio::test]
async fn the_topics_of_one_pass_wait_for_images_no_longer_than_one() {
    let fx = fixture();
    let blocks: Vec<String> = (0..4).map(|n| format!("block:agent-{n}")).collect();
    for block in &blocks {
        fx.bridge.add(block, Some("claude"));
    }
    fx.svc.sync_tick().await;
    wait_for_images(&fx, Duration::from_secs(1));
    let gate = Arc::new(tokio::sync::Semaphore::new(0));
    *fx.feishu.slow_uploads.lock() = Some(Arc::clone(&gate));
    for (n, block) in blocks.iter().enumerate() {
        let shot = write(&fx.dir.join(format!("{n}.png")), &png(100, 80, n as u8));
        fx.bridge.set_phase(block, Phase::Working, 1);
        set_record(&fx, block, &["> look", "", &format!("⏺ See {shot}")]);
    }
    fx.feishu.clear();
    let started = std::time::Instant::now();
    fx.svc.sync_tick().await;
    assert!(started.elapsed() < Duration::from_millis(2_500), "{:?}", started.elapsed());
    let sent = cards_text(&fx);
    assert!((0..4).all(|n| sent.contains(&format!("{n}.png"))), "every reply went out: {sent}");

    fx.feishu.clear();
    let_through(&gate, 4).await;
    fx.svc.sync_tick().await;
    assert_eq!(fx.feishu.sent().len(), 4, "{:?}", fx.feishu.sent());
    assert_eq!(cards_text(&fx).matches("img_key").count(), 4);
}

#[tokio::test]
async fn only_files_that_are_images_are_uploaded() {
    let fx = fixture();
    let card = working(&fx).await;
    let key = write(&fx.dir.join("key.png"), b"-----BEGIN OPENSSH PRIVATE KEY-----");
    let empty = write(&fx.dir.join("empty.png"), b"");
    let folder = fx.dir.join("folder.png");
    std::fs::create_dir(&folder).unwrap();
    let gone = fx.dir.join("gone.png");
    replies(&fx, &format!("{key} {empty} {} {}", folder.display(), gone.display())).await;
    let sent = last_patch(&fx, &card);
    assert!(images_of(&sent).is_empty() && says(&sent, &key), "{sent}");
    assert!(fx.feishu.uploads.lock().is_empty());

    // The same picture under two names is one, and one that is no image takes no place.
    let shot = write(&fx.dir.join("shot.png"), &png(100, 80, 1));
    #[cfg(unix)]
    {
        let link = fx.dir.join("latest.png");
        std::os::unix::fs::symlink(&shot, &link).unwrap();
        replies(&fx, &format!("{key}\n\n{}\n\n![Shot]({shot})", link.display())).await;
        assert_eq!(images_of(&last_patch(&fx, &card)), ["img_1 100px 80px"]);
        assert_eq!(fx.feishu.uploads.lock().len(), 1);
    }
}

#[tokio::test]
async fn a_path_in_a_terminal_of_another_host_is_not_read_here() {
    let fx = fixture();
    let shot = write(&fx.dir.join("shot.png"), &png(100, 80, 1));
    let cfg = fx.svc.get_config();
    let card = json!({ "body": { "elements": [{ "tag": "markdown", "content": "header" }, { "tag": "markdown", "content": shot }] } });
    fx.svc.patch_session_card(&cfg, "block:agent-1@build-box", "om_remote", &card).await.unwrap();
    assert_eq!(fx.feishu.patches_of("om_remote"), [card.to_string()]);
    assert!(fx.feishu.uploads.lock().is_empty());

    fx.svc.patch_session_card(&cfg, BLOCK, "om_here", &card).await.unwrap();
    assert_eq!(images_of(&last_patch(&fx, "om_here")).len(), 1, "the same card of a terminal here has it");
}

#[tokio::test]
async fn a_card_refused_with_its_image_goes_out_once_more_as_it_was() {
    let fx = fixture();
    let card = working(&fx).await;
    let shot = write(&fx.dir.join("shot.png"), &png(100, 80, 1));
    *fx.feishu.refusing_images.lock() = Some(0);
    let before = fx.feishu.attempts(&card);
    replies(&fx, &format!("![Shot]({shot})")).await;
    assert_eq!((fx.feishu.attempts(&card) - before, *fx.feishu.refusing_images.lock()), (2, Some(1)));
    let sent = last_patch(&fx, &card);
    assert!(images_of(&sent).is_empty() && says(&sent, &format!("![Shot]({shot})")), "what `card_images` makes text of: {sent}");

    // Nor is it tried again with the updates after.
    replies(&fx, &format!("![Shot]({shot})\n\nDone.")).await;
    fx.svc.sync_tick().await;
    assert_eq!((fx.feishu.attempts(&card) - before, *fx.feishu.refusing_images.lock()), (3, Some(1)));
    assert!(fx.feishu.replies().is_empty() && fx.feishu.posts().is_empty(), "no card is sent anew");
}

#[tokio::test]
async fn a_card_without_images_goes_out_as_it_was_made() {
    let fx = fixture();
    let cfg = fx.svc.get_config();
    let card = json!({ "schema": "2.0", "body": { "elements": [{ "tag": "markdown", "content": "h" }, { "tag": "markdown", "content": "See /tmp/none-of-these/a.png and ![b](/tmp/none-of-these/b.png)" }] } });
    fx.svc.patch_session_card(&cfg, BLOCK, "om_card", &card).await.unwrap();
    assert_eq!(fx.feishu.patches_of("om_card"), [card.to_string()]);
}

/// macOS redraws what Feishu would refuse for its size.
#[cfg(target_os = "macos")]
#[tokio::test]
async fn an_image_too_large_for_feishu_is_redrawn_smaller() {
    let fx = fixture();
    let card = working(&fx).await;
    wait_for_images(&fx, Duration::from_secs(20));
    let long = write(&fx.dir.join("long.png"), &png(600, 12_600, 1));
    replies(&fx, &format!("See {long}")).await;
    assert_eq!(images_of(&last_patch(&fx, &card)), ["img_1 278px 320px"]);
    let (_, name, bytes) = fx.feishu.uploads.lock()[0].clone();
    assert_eq!((name.as_str(), fugue_conversations::turn_images::image_dimensions(&bytes)), ("image.jpg", Some((381, 8_000))));
}
