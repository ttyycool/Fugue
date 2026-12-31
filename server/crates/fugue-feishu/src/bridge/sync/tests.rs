//! The streaming sync inside the service, ported from the app's sync tests
//! (`FeishuBridgeSyncTests`, `FeishuBridgeFinishedTurnTests`, `FeishuBridgeAgentEvidenceTests`,
//! `FeishuBridgeSendFailureTests`): auto-binding, segment cards, turn completion, reposts, exit
//! and resume, send failures, question cards and the app's hand-over. Feishu is a recording fake
//! and the terminals a fake bridge whose screens the tests write.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{anyhow, Result};
use fugue_protocol::{BlockActivity, BlockSnapshot, FeishuConfigDto, LayoutNode, Phase, SessionSnapshot, WindowSnapshot};
use futures_util::future::BoxFuture;
use parking_lot::Mutex;
use serde_json::{json, Value};
use tokio::sync::broadcast;

use super::track_a::{TrackAReading, TrackASource};
use super::*;
use crate::bridge::messenger::FeishuMessenger;
use crate::{FeishuService, ServerBridge};

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";
const BLOCK: &str = "block:agent-1";

// MARK: - Fakes

#[derive(Default)]
struct FakeBridge {
    blocks: Mutex<Vec<BlockSnapshot>>,
    screens: Mutex<HashMap<String, String>>,
    viewports: Mutex<HashMap<String, String>>,
    writes: Mutex<Vec<(String, Vec<u8>)>>,
}

fn snapshot(id: &str, agent: Option<&str>) -> BlockSnapshot {
    let mut b: BlockSnapshot = serde_json::from_value(json!({
        "block_id": id, "window_id": format!("window:{id}"), "session_id": "session:work", "title": "claude",
        "label": null, "program_name": "claude", "cwd": "/tmp/repo", "cols": 100, "rows": 30, "cell_width": 8,
        "cell_height": 16, "pid": 4242, "foreground_group": 4242, "starting": false, "exited": null,
        "output_seq": 1, "statuses": {}
    }))
    .unwrap();
    b.agent = agent.map(str::to_string);
    if agent.is_none() {
        b.program_name = "zsh".into();
        b.title = "zsh".into();
    }
    b
}

impl FakeBridge {
    fn add(&self, id: &str, agent: Option<&str>) {
        self.blocks.lock().push(snapshot(id, agent));
    }
    fn edit(&self, id: &str, f: impl FnOnce(&mut BlockSnapshot)) {
        if let Some(b) = self.blocks.lock().iter_mut().find(|b| b.block_id == id) {
            f(b);
            b.output_seq += 1;
        }
    }
    fn set_screen(&self, id: &str, text: &str) {
        self.screens.lock().insert(id.into(), text.into());
        self.edit(id, |_| {});
    }
    fn set_viewport(&self, id: &str, text: &str) {
        self.viewports.lock().insert(id.into(), text.into());
    }
    fn set_phase(&self, id: &str, phase: Phase, turn: u64) {
        self.edit(id, |b| {
            let mut a = BlockActivity::idle(0);
            a.phase = phase;
            a.turn = turn;
            a.own_turn = turn;
            b.activity = Some(a);
        });
    }
    fn remove(&self, id: &str) {
        self.blocks.lock().retain(|b| b.block_id != id);
    }
}

impl ServerBridge for FakeBridge {
    fn list_sessions(&self) -> Vec<SessionSnapshot> {
        let blocks = self.blocks.lock().clone();
        vec![SessionSnapshot {
            session_id: "session:work".into(),
            label: "Work".into(),
            cwd: "/tmp".into(),
            active_window_id: None,
            revision: 0,
            windows: blocks
                .into_iter()
                .map(|b| WindowSnapshot {
                    window_id: b.window_id.clone(),
                    session_id: "session:work".into(),
                    label: String::new(),
                    focused_block_id: b.block_id.clone(),
                    layout: LayoutNode::Terminal { block_id: b.block_id.clone() },
                    floating: Vec::new(),
                    zoomed_block_id: None,
                    blocks: vec![b],
                    activity: None,
                    muted: false,
                    recent_focus: Vec::new(),
                })
                .collect(),
        }]
    }
    fn get_block(&self, block_id: &str) -> Option<BlockSnapshot> {
        self.blocks.lock().iter().find(|b| b.block_id == block_id).cloned()
    }
    fn create_block(&self, _: Option<&str>, _: Option<&str>, _: Option<Vec<String>>, _: Option<String>) -> Result<BlockSnapshot> {
        Err(anyhow!("not in these tests"))
    }
    fn write_block(&self, block_id: &str, data: &[u8]) -> Result<()> {
        self.writes.lock().push((block_id.into(), data.to_vec()));
        Ok(())
    }
    fn resize_block(&self, _: &str, _: u16, _: u16) -> Result<()> {
        Ok(())
    }
    fn capture_plain(&self, block_id: &str, _: bool) -> Result<String> {
        self.get_block(block_id).ok_or_else(|| anyhow!("gone"))?;
        Ok(self.screens.lock().get(block_id).cloned().unwrap_or_default())
    }
    fn capture_viewport(&self, block_id: &str, _: bool) -> Result<String> {
        let viewport = self.viewports.lock().get(block_id).cloned();
        Ok(viewport.unwrap_or_else(|| self.screens.lock().get(block_id).cloned().unwrap_or_default()))
    }
    fn capture_vt(&self, _: &str) -> Result<Vec<u8>> {
        Ok(Vec::new())
    }
    fn subscribe_raw_output(&self, _: &str) -> Result<broadcast::Receiver<Vec<u8>>> {
        Err(anyhow!("not in these tests"))
    }
}

/// A sent message: posts get `om_root_<n>`, replies `om_seg_<n>`.
#[derive(Debug, Clone, PartialEq)]
enum Sent {
    Post { to: String, id: String, card: Value },
    Reply { root: String, id: String, card: Value },
    Patch { id: String, card: Value },
    Delete { id: String },
    Text { to: String, text: String },
    Reaction { to: String },
}

#[derive(Default)]
struct Feishu {
    sent: Mutex<Vec<Sent>>,
    posts: Mutex<usize>,
    replies: Mutex<usize>,
    /// Patches of a card that fail: remaining count (`None`: always) and the error.
    failing_patches: Mutex<HashMap<String, (Option<u32>, String)>>,
    patch_attempts: Mutex<HashMap<String, u32>>,
    /// The reply call (1-based) that fails, and the error.
    failing_reply: Mutex<Option<(usize, String)>>,
    /// While set, every new card fails with it.
    refusing_cards: Mutex<Option<String>>,
    /// Signal the next patch and leave it pending until its caller is cancelled.
    stall_patch: Mutex<Option<tokio::sync::oneshot::Sender<()>>>,
    /// What happens while the next card is updated.
    on_patch: Mutex<Option<Box<dyn FnOnce() + Send>>>,
    /// The images uploaded: the bot, the name and the bytes. The n-th gets the key `img_<n>`.
    uploads: Mutex<Vec<(String, String, Vec<u8>)>>,
    /// While set, every upload fails with it.
    refusing_uploads: Mutex<Option<String>>,
    /// While set, uploads wait for a permit.
    slow_uploads: Mutex<Option<Arc<tokio::sync::Semaphore>>>,
    /// Cards with an image element are refused; how many were.
    refusing_images: Mutex<Option<u32>>,
}

impl Feishu {
    fn sent(&self) -> Vec<Sent> {
        self.sent.lock().clone()
    }
    fn clear(&self) {
        self.sent.lock().clear();
    }
    fn replies(&self) -> Vec<(String, String, Value)> {
        self.sent()
            .into_iter()
            .filter_map(|s| match s {
                Sent::Reply { root, id, card } => Some((root, id, card)),
                _ => None,
            })
            .collect()
    }
    fn posts(&self) -> Vec<(String, String, Value)> {
        self.sent()
            .into_iter()
            .filter_map(|s| match s {
                Sent::Post { to, id, card } => Some((to, id, card)),
                _ => None,
            })
            .collect()
    }
    fn patches_of(&self, id: &str) -> Vec<String> {
        self.sent()
            .into_iter()
            .filter_map(|s| match s {
                Sent::Patch { id: pid, card } if pid == id => Some(card.to_string()),
                _ => None,
            })
            .collect()
    }
    fn attempts(&self, id: &str) -> u32 {
        self.patch_attempts.lock().get(id).copied().unwrap_or(0)
    }
    /// Feishu's answer to a card with an image element while it takes none.
    fn image_refusal(&self, card: &Value) -> Option<anyhow::Error> {
        let mut refused = self.refusing_images.lock();
        let count = refused.as_mut().filter(|_| card.to_string().contains("\"img_key\""))?;
        *count += 1;
        Some(anyhow!("Feishu API error (http=400, code=230099): Failed to create card content, ext=ErrCode: 200570; ErrMsg: card contains invalid image keys; "))
    }
    fn fail_patches(&self, id: &str, times: Option<u32>, error: &str) {
        self.failing_patches.lock().insert(id.into(), (times, error.into()));
    }
}

impl FeishuMessenger for Feishu {
    fn post_card<'a>(&'a self, _: &'a FeishuConfigDto, receive_id: &'a str, _: &'a str, card: &'a Value) -> BoxFuture<'a, Result<String>> {
        let n = {
            let mut p = self.posts.lock();
            *p += 1;
            *p
        };
        let id = format!("om_root_{n}");
        self.sent.lock().push(Sent::Post { to: receive_id.into(), id: id.clone(), card: card.clone() });
        Box::pin(async move { Ok(id) })
    }
    fn reply_card<'a>(&'a self, _: &'a FeishuConfigDto, message_id: &'a str, card: &'a Value, _: bool) -> BoxFuture<'a, Result<String>> {
        let n = {
            let mut r = self.replies.lock();
            *r += 1;
            *r
        };
        if let Some(error) = self.image_refusal(card) {
            return Box::pin(async move { Err(error) });
        }
        if let Some(error) = self.refusing_cards.lock().clone() {
            return Box::pin(async move { Err(anyhow!(error)) });
        }
        if let Some((call, error)) = self.failing_reply.lock().clone() {
            if call == n {
                return Box::pin(async move { Err(anyhow!(error)) });
            }
        }
        let id = format!("om_seg_{n}");
        self.sent.lock().push(Sent::Reply { root: message_id.into(), id: id.clone(), card: card.clone() });
        Box::pin(async move { Ok(id) })
    }
    fn patch_card<'a>(&'a self, _: &'a FeishuConfigDto, message_id: &'a str, card: &'a Value) -> BoxFuture<'a, Result<()>> {
        *self.patch_attempts.lock().entry(message_id.into()).or_default() += 1;
        if let Some(started) = self.stall_patch.lock().take() {
            let _ = started.send(());
            return Box::pin(std::future::pending());
        }
        if let Some(happens) = self.on_patch.lock().take() {
            happens();
        }
        if let Some(error) = self.image_refusal(card) {
            return Box::pin(async move { Err(error) });
        }
        let failure = {
            let mut failing = self.failing_patches.lock();
            match failing.get_mut(message_id) {
                Some((Some(0), _)) => None,
                Some((Some(n), e)) => {
                    *n -= 1;
                    Some(e.clone())
                }
                Some((None, e)) => Some(e.clone()),
                None => None,
            }
        };
        if let Some(error) = failure {
            return Box::pin(async move { Err(anyhow!(error)) });
        }
        self.sent.lock().push(Sent::Patch { id: message_id.into(), card: card.clone() });
        Box::pin(async { Ok(()) })
    }
    fn reply_text<'a>(&'a self, _: &'a FeishuConfigDto, message_id: &'a str, text: &'a str, _: bool) -> BoxFuture<'a, Result<String>> {
        self.sent.lock().push(Sent::Text { to: message_id.into(), text: text.into() });
        Box::pin(async { Ok("om_text".to_string()) })
    }
    fn add_reaction<'a>(&'a self, _: &'a FeishuConfigDto, message_id: &'a str, _: &'a str) -> BoxFuture<'a, Result<()>> {
        self.sent.lock().push(Sent::Reaction { to: message_id.into() });
        Box::pin(async { Ok(()) })
    }
    fn delete_message<'a>(&'a self, _: &'a FeishuConfigDto, message_id: &'a str) -> BoxFuture<'a, Result<()>> {
        self.sent.lock().push(Sent::Delete { id: message_id.into() });
        Box::pin(async { Ok(()) })
    }
    fn upload_image<'a>(&'a self, cfg: &'a FeishuConfigDto, name: &'a str, data: Vec<u8>) -> BoxFuture<'a, Result<String>> {
        let n = {
            let mut uploads = self.uploads.lock();
            uploads.push((cfg.app_id.clone(), name.into(), data));
            uploads.len()
        };
        let (refusal, slow) = (self.refusing_uploads.lock().clone(), self.slow_uploads.lock().clone());
        Box::pin(async move {
            if let Some(slow) = slow {
                slow.acquire().await?.forget();
            }
            refusal.map_or_else(|| Ok(format!("img_{n}")), |error| Err(anyhow!(error)))
        })
    }
}

#[derive(Default)]
struct FakeTrackA(Mutex<HashMap<String, TrackAReading>>);

impl TrackASource for FakeTrackA {
    fn read(&self, block: &BlockSnapshot, _: bool) -> Option<TrackAReading> {
        self.0.lock().get(&block.block_id).cloned()
    }
}

struct Fx {
    svc: Arc<FeishuService>,
    bridge: Arc<FakeBridge>,
    feishu: Arc<Feishu>,
    track_a: Arc<FakeTrackA>,
    dir: PathBuf,
}

impl Drop for Fx {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn config(bridge: Value) -> FeishuConfigDto {
    FeishuConfigDto {
        enabled: true,
        app_id: "cli_sync".into(),
        app_secret: "sec_sync".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        bridge: Some(bridge),
        ..FeishuConfigDto::default()
    }
}

fn fixture_with(bridge_settings: Value) -> Fx {
    crate::i18n::set_language(crate::i18n::Language::English);
    let dir = std::env::temp_dir().join(format!("fugue-feishu-sync-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    let bridge = Arc::new(FakeBridge::default());
    let svc = FeishuService::new(dir.clone(), Arc::clone(&bridge) as Arc<dyn ServerBridge>);
    let feishu = Arc::new(Feishu::default());
    svc.set_messenger(Arc::clone(&feishu) as Arc<dyn FeishuMessenger>);
    svc.replace_config_quietly(config(bridge_settings));
    let track_a = Arc::new(FakeTrackA::default());
    svc.set_track_a_source(Some(Arc::clone(&track_a) as Arc<dyn TrackASource>));
    svc.set_sync_timing(SyncTiming {
        min_patch_interval: 0.0,
        send_retry_delays: [Duration::ZERO; 3],
        auto_bind_delay: 0.0,
        ..SyncTiming::default()
    });
    Fx { svc, bridge, feishu, track_a, dir }
}

fn fixture() -> Fx {
    fixture_with(json!({}))
}

fn lines(text: &[&str]) -> String {
    text.join("\n")
}

/// An agent block auto-bound to a topic, its first card sent; the feed cleared.
async fn bound(fx: &Fx) -> TopicBinding {
    fx.bridge.add(BLOCK, Some("claude"));
    fx.bridge.set_screen(BLOCK, "Claude Code ready");
    fx.svc.sync_tick().await;
    let binding = fx.svc.topics.read().binding(BLOCK).cloned().expect("auto-bound");
    fx.feishu.clear();
    binding
}

fn binding(fx: &Fx) -> Option<TopicBinding> {
    fx.svc.topics.read().binding(BLOCK).cloned()
}

#[tokio::test]
async fn desktop_pane_menu_streams_resyncs_and_finalizes_only_the_named_pane() {
    let fx = fixture_with(json!({"auto_bind_agent_panes": false}));
    fx.bridge.add(BLOCK, Some("codex"));
    fx.bridge.add("block:shell", None);
    fx.bridge.set_screen(BLOCK, "Codex ready");
    let agent = json!({"block_id": BLOCK});
    let shell = json!({"block_id": "shell"});
    let call = |method, params| fx.svc.handle_pane_rpc(method, params);
    assert_eq!(call("feishu.pane.info", &shell).await.unwrap(), json!({"enabled":true,"agent":false,"bound":false}));
    assert!(call("feishu.pane.bind", &shell).await.is_err());
    assert!(call("feishu.pane.sync", &agent).await.is_err());
    assert!(fx.feishu.posts().is_empty());
    call("feishu.pane.bind", &agent).await.unwrap();
    let root = binding(&fx).unwrap().root_message_id;
    assert!(call("feishu.pane.bind", &agent).await.is_err());
    call("feishu.pane.sync", &agent).await.unwrap();
    assert_eq!(binding(&fx).unwrap().root_message_id, root);
    assert_eq!(fx.feishu.posts().len(), 1);
    fx.bridge.edit(BLOCK, |b| b.agent = None);
    assert_eq!(call("feishu.pane.info", &agent).await.unwrap(), json!({"enabled":true,"agent":false,"bound":true}));
    assert!(call("feishu.pane.sync", &agent).await.is_err());
    call("feishu.pane.unbind", &agent).await.unwrap();
    assert!(binding(&fx).is_none());
    assert_eq!(fx.feishu.posts().len(), 1);
}

#[tokio::test]
async fn desktop_pane_menu_rechecks_configuration_and_removed_targets() {
    let fx = fixture();
    let params = json!({"block_id": BLOCK});
    assert!(fx.svc.handle_pane_rpc("feishu.pane.bind", &params).await.is_err());
    fx.bridge.add(BLOCK, Some("claude"));
    let mut cfg = config(json!({}));
    cfg.app_secret = "  ".into();
    fx.svc.replace_config_quietly(cfg);
    assert_eq!(fx.svc.handle_pane_rpc("feishu.pane.info", &params).await.unwrap(), json!({"enabled":false}));
    assert!(fx.svc.handle_pane_rpc("feishu.pane.bind", &params).await.is_err());
    assert!(fx.feishu.posts().is_empty());
}

// MARK: - Auto-binding

#[tokio::test]
async fn an_agent_block_gets_a_topic_with_a_root_card_and_a_segment_card() {
    let fx = fixture();
    fx.bridge.add(BLOCK, Some("claude"));
    fx.bridge.add("block:shell", None);
    fx.bridge.set_screen(BLOCK, "Claude Code ready");
    fx.svc.sync_tick().await;

    let posts = fx.feishu.posts();
    assert_eq!(posts.len(), 1, "one root card, for the agent block only: {posts:?}");
    let (to, root, card) = &posts[0];
    assert_eq!(to, OWNER, "the default target is the owner's direct chat");
    assert!(card.to_string().contains("Claude Code"));
    let replies = fx.feishu.replies();
    assert_eq!(replies.len(), 1, "the first segment card goes into the topic");
    assert_eq!(&replies[0].0, root);
    assert!(replies[0].2.to_string().contains("\"schema\":\"2.0\""), "a Card 2.0 segment card");

    let b = binding(&fx).expect("bound");
    assert_eq!(&b.root_message_id, root);
    assert_eq!(b.streaming_message_id, replies[0].1);
    assert!(fx.svc.status().server_owned_blocks.contains(&BLOCK.to_string()));

    // Dedupe: later passes stream into the same topic.
    fx.svc.sync_tick().await;
    assert_eq!(fx.feishu.posts().len(), 1);
}

#[tokio::test]
async fn auto_binding_waits_for_the_agent_to_hold_and_follows_the_setting() {
    let fx = fixture();
    fx.svc.set_sync_timing(SyncTiming { auto_bind_delay: 30.0, min_patch_interval: 0.0, ..SyncTiming::default() });
    fx.bridge.add(BLOCK, Some("codex"));
    fx.svc.sync_tick().await;
    assert!(fx.feishu.posts().is_empty(), "a block whose agent just appeared waits (the launcher binds it first)");

    let off = fixture_with(json!({ "auto_bind_agent_panes": false }));
    off.bridge.add(BLOCK, Some("codex"));
    off.svc.sync_tick().await;
    assert!(off.feishu.posts().is_empty(), "auto-binding off");
}

#[tokio::test]
async fn an_older_app_that_streams_its_own_topics_keeps_auto_binding() {
    let fx = fixture();
    let (tx, _rx) = tokio::sync::mpsc::channel(4);
    fx.svc.subscribe_app_inbound(1, tx);
    fx.bridge.add(BLOCK, Some("claude"));
    fx.svc.sync_tick().await;
    assert!(fx.feishu.posts().is_empty(), "an app that never handed its topics over auto-binds itself");

    fx.svc.import_app_topics(&json!({ "defaults": {}, "pane_blocks": {} })).unwrap();
    fx.svc.sync_tick().await;
    assert_eq!(fx.feishu.posts().len(), 1, "after the hand-over the server auto-binds");
}

#[tokio::test]
async fn a_scheduled_runs_block_is_never_auto_bound_and_its_topic_streams_segment_cards() {
    let fx = fixture();
    fx.bridge.add(BLOCK, Some("claude"));
    fx.svc.bind_launched_block(BLOCK, "session:work", "oc_group".into(), "om_launcher".into(), None, "Claude");
    set_record(&fx, BLOCK, &["> run the nightly suite", "", "⏺ All 42 tests passed."]);
    fx.svc.sync_tick().await;
    assert!(fx.feishu.posts().is_empty(), "the launcher's topic is the block's only topic");
    let replies = fx.feishu.replies();
    assert_eq!(replies.len(), 1);
    assert_eq!(replies[0].0, "om_launcher");
    let card = replies[0].2.to_string();
    assert!(card.contains("All 42 tests passed."), "{card}");
    assert!(card.contains("\"schema\":\"2.0\""));
}

// MARK: - Streaming

#[tokio::test]
async fn output_patches_the_active_card_and_new_turns_open_new_cards() {
    let fx = fixture();
    let b = bound(&fx).await;
    let first_card = b.streaming_message_id.clone();
    fx.bridge.set_phase(BLOCK, Phase::Working, 1);
    set_record(&fx, BLOCK, &["Claude Code ready", "> first question", "", "⏺ First answer is here."]);
    fx.svc.sync_tick().await;
    let patches = fx.feishu.patches_of(&first_card);
    assert!(patches.last().is_some_and(|p| p.contains("First answer is here.")), "{patches:?}");

    set_record(&fx, BLOCK, &[
            "Claude Code ready",
            "> first question",
            "",
            "⏺ First answer is here.",
            "",
            "> second question",
            "",
            "⏺ Second answer arrives.",
        ]);
    fx.svc.sync_tick().await;
    let replies = fx.feishu.replies();
    assert!(replies.iter().any(|(_, _, card)| card.to_string().contains("Second answer arrives.")), "{replies:?}");
    let b = binding(&fx).unwrap();
    assert_ne!(b.streaming_message_id, first_card, "the new turn streams into a new card");
    assert!(b.matches_message_id(&first_card), "replies to the earlier card still reach the block");
}

#[tokio::test]
async fn track_a_lines_drive_the_card_instead_of_the_noisy_screen() {
    let fx = fixture();
    bound(&fx).await;
    fx.track_a.0.lock().insert(
        BLOCK.into(),
        TrackAReading {
            lines: vec!["> summarize".into(), "".into(), "  The transcript says hello.".into()],
            session_key: Some("claude:abc".into()),
            modified_at: None,
            usage: None,
            ..Default::default()
        },
    );
    fx.bridge.set_phase(BLOCK, Phase::Working, 1);
    fx.bridge.set_screen(BLOCK, "✻ Spinning… (esc to interrupt) garbage redraw");
    fx.svc.sync_tick().await;
    let sent: String = fx.feishu.sent().iter().map(|s| format!("{s:?}")).collect();
    assert!(sent.contains("The transcript says hello."), "{sent}");
    assert!(!sent.contains("garbage redraw"));
    assert_eq!(binding(&fx).unwrap().agent_session_key.as_deref(), Some("claude:abc"));
}

/// Codex's working line ("• Working (57s • esc to interrupt)") ticks every second. It starts
/// with "•" like an answer, so each tick used to look like new output: a new card ("第 N 段")
/// with an @-mention every few seconds (user report 2026-12-12).
#[tokio::test]
async fn codexs_ticking_working_line_neither_starts_cards_nor_shows_in_them() {
    let fx = fixture();
    fx.bridge.add(BLOCK, Some("codex"));
    fx.bridge.set_screen(BLOCK, ">_ OpenAI Codex");
    fx.svc.sync_tick().await;
    if binding(&fx).is_none() {
        return; // auto-binding needs the launcher here; covered by the segmenter test below
    }
    fx.feishu.clear();
    let screen = |elapsed: &str| {
        lines(&[
            ">_ OpenAI Codex",
            "",
            "› Design the Deck icon",
            "",
            "• I will look at the inputs first.",
            "",
            &format!("• Working ({elapsed} • esc to interrupt)"),
            "",
            "› Ask Codex to do anything",
            "",
            "  gpt · ~/deck-icon · Context 2% used",
        ])
    };
    fx.bridge.set_phase(BLOCK, Phase::Working, 1);
    for elapsed in ["57s", "1m 02s", "1m 07s", "1m 11s"] {
        fx.bridge.set_screen(BLOCK, &screen(elapsed));
        fx.svc.sync_tick().await;
    }
    let cards = fx.feishu.replies().len() + fx.feishu.posts().len();
    assert!(cards <= 1, "one card for the turn, not one per tick: {cards}");
    let sent: String = fx.feishu.sent().iter().map(|s| format!("{s:?}")).collect();
    assert!(!sent.contains("esc to interrupt"), "the working line is screen chrome: {sent}");
}

// MARK: - A prompt from Feishu and the end of its turn

async fn deliver_prompt(fx: &Fx, prompt: &str) {
    fx.svc.note_prompt_delivered_to_topic(BLOCK, prompt, Some(OWNER)).await;
}

#[tokio::test]
async fn a_prompt_seals_the_last_card_and_its_turn_ends_with_an_at_mention() {
    let fx = fixture();
    let b = bound(&fx).await;
    set_record(&fx, BLOCK, &["Claude Code ready", "> earlier", "", "⏺ Earlier reply."]);
    fx.svc.sync_tick().await;
    fx.feishu.clear();

    deliver_prompt(&fx, "fix the bug").await;
    let after_prompt = binding(&fx).unwrap();
    assert_eq!(after_prompt.pending_turn_prompt.as_deref(), Some("fix the bug"));
    assert_eq!(after_prompt.activity_state, TopicActivityState::Working);
    let sealed = fx.feishu.patches_of(&b.streaming_message_id);
    assert!(sealed.last().is_some_and(|c| c.contains("Earlier reply.")), "the last turn's card is sealed with its text");
    let fresh = fx.feishu.replies();
    assert_eq!(fresh.len(), 1, "a fresh card for the new turn");
    assert!(fresh[0].2.to_string().contains("fix the bug"), "it shows the pending prompt");
    let progress_card = fresh[0].1.clone();
    assert_eq!(after_prompt.streaming_message_id, progress_card);

    fx.bridge.set_phase(BLOCK, Phase::Working, 2);
    set_record(&fx, BLOCK, &["Claude Code ready", "> earlier", "", "⏺ Earlier reply.", "", "> fix the bug", "", "⏺ Fixed the bug and ran the tests."]);
    fx.svc.sync_tick().await;
    let working = binding(&fx).unwrap();
    assert!(working.pending_turn_prompt.is_none(), "output replaced the pending prompt");
    assert!(working.pending_completion_notify_open_id.is_some());

    fx.bridge.set_phase(BLOCK, Phase::Done, 2);
    fx.svc.sync_tick().await;
    let done = binding(&fx).unwrap();
    assert_eq!(done.activity_state, TopicActivityState::Done);
    assert!(done.pending_completion_notify_open_id.is_none(), "the completion mention was delivered");
    let last = fx.feishu.patches_of(&progress_card);
    let final_card = last.last().expect("the turn's card was patched");
    assert!(final_card.contains(&format!("<at id={OWNER}></at>")), "{final_card}");
    assert!(final_card.contains("Fixed the bug and ran the tests."));
    assert!(!fx.feishu.sent().iter().any(|s| matches!(s, Sent::Delete { .. })), "patched in place by default");

    // The next pass mentions nobody again.
    fx.feishu.clear();
    fx.svc.sync_tick().await;
    assert!(!fx.feishu.sent().iter().any(|s| format!("{s:?}").contains("<at id=")));
}

/// `testSyncEngineAttachesUsageTimingAndScriptFooterOnFinishedCard` (without the script): the
/// turn's last card shows the model, context, quota windows and reply time the record reports.
async fn finished_turn_card_with_usage(settings: Value, usage: Option<crate::bridge::card_footer::UsageSnapshot>) -> String {
    let fx = fixture_with(settings);
    bound(&fx).await;
    deliver_prompt(&fx, "summarize changes").await;
    let progress_card = binding(&fx).unwrap().streaming_message_id;
    fx.track_a.0.lock().insert(
        BLOCK.into(),
        TrackAReading {
            lines: vec!["> summarize changes".into(), "".into(), "  Done summarizing.".into()],
            session_key: Some("claude:abc".into()),
            modified_at: None,
            usage,
            ..Default::default()
        },
    );
    fx.bridge.set_phase(BLOCK, Phase::Working, 2);
    fx.svc.sync_tick().await;
    fx.bridge.set_phase(BLOCK, Phase::Done, 2);
    fx.svc.sync_tick().await;
    fx.feishu.patches_of(&progress_card).last().cloned().expect("the turn's card was patched")
}

#[tokio::test]
async fn the_finished_turns_card_shows_the_usage_the_agents_record_reports() {
    use crate::bridge::card_footer::{QuotaWindow, UsageSnapshot};
    let usage = UsageSnapshot {
        model: Some("claude-opus-4-6-20260101".into()),
        input_tokens: Some(15_000),
        output_tokens: Some(900),
        context_used_tokens: Some(15_900),
        context_window_tokens: Some(200_000),
        quota_windows: vec![QuotaWindow { window_minutes: 300, used_percent: 25, resets_at: Some(Utc::now() + chrono::Duration::hours(2)) }],
        turn_duration_seconds: Some(12.4),
        ..Default::default()
    };
    // Usage and reply timing are always shown: with nothing stored, and with the retired
    // switches (`show_card_usage`, `show_reply_timing`) stored off by an older client.
    for stored in [json!({}), json!({"show_card_usage": false, "show_reply_timing": false})] {
        let shown = finished_turn_card_with_usage(stored.clone(), Some(usage.clone())).await;
        assert!(shown.contains("Done summarizing."), "{stored}: {shown}");
        assert!(shown.contains("claude-opus-4-6 · ctx 8% (15.9k/200k) · 5h 25%"), "{stored}: {shown}");
        assert!(shown.contains("⏱ "), "{stored}: {shown}");
    }

    let none = finished_turn_card_with_usage(json!({}), None).await;
    assert!(!none.contains("ctx "), "{none}");
}

#[tokio::test]
async fn with_repost_on_the_finished_turn_goes_out_again_and_the_progress_card_is_recalled() {
    let fx = fixture_with(json!({ "repost_finished_turn_cards": true }));
    let b = bound(&fx).await;
    deliver_prompt(&fx, "fix the bug").await;
    let progress = binding(&fx).unwrap().streaming_message_id;
    fx.bridge.set_phase(BLOCK, Phase::Working, 1);
    fx.bridge.set_screen(BLOCK, &lines(&["Claude Code ready", "> fix the bug", "", "⏺ Fixed."]));
    fx.svc.sync_tick().await;
    assert!(!fx.feishu.sent().iter().any(|s| matches!(s, Sent::Delete { .. })), "nothing is recalled while the turn runs");

    fx.bridge.set_phase(BLOCK, Phase::Done, 1);
    fx.svc.sync_tick().await;
    let deletes: Vec<String> = fx.feishu.sent().into_iter().filter_map(|s| match s { Sent::Delete { id } => Some(id), _ => None }).collect();
    assert_eq!(deletes, vec![progress.clone()]);
    let (root, final_id, card) = fx.feishu.replies().last().cloned().unwrap();
    assert_eq!(root, b.root_message_id, "the new card stays in the thread");
    assert!(card.to_string().contains(&format!("<at id={OWNER}></at>")));
    let done = binding(&fx).unwrap();
    assert_eq!(done.streaming_message_id, final_id);
    assert!(done.matches_message_id(&final_id));

    fx.svc.sync_tick().await;
    let deletes = fx.feishu.sent().iter().filter(|s| matches!(s, Sent::Delete { .. })).count();
    assert_eq!(deletes, 1, "the turn is reposted once");
}

#[tokio::test]
async fn a_reply_typed_from_feishu_runs_the_hook() {
    let fx = fixture();
    let b = bound(&fx).await;
    let payload = json!({
        "schema": "2.0",
        "header": { "event_id": "evt_1", "event_type": "im.message.receive_v1", "create_time": "1", "token": "", "app_id": "cli", "tenant_key": "t" },
        "event": {
            "sender": { "sender_id": { "open_id": OWNER }, "sender_type": "user" },
            "message": {
                "message_id": "om_prompt", "root_id": b.root_message_id, "parent_id": b.root_message_id,
                "chat_id": "oc_dm", "chat_type": "p2p", "message_type": "text",
                "content": json!({ "text": "run the tests" }).to_string(), "mentions": []
            }
        }
    });
    fx.svc.handle_inbound_payload(payload.to_string().as_bytes()).await;
    let typed: Vec<Vec<u8>> = fx.bridge.writes.lock().iter().map(|w| w.1.clone()).collect();
    assert_eq!(typed, vec![b"run the tests".to_vec(), b"\r".to_vec()], "the text, then its Enter");
    let after = binding(&fx).unwrap();
    assert_eq!(after.pending_turn_prompt.as_deref(), Some("run the tests"));
    assert_eq!(after.pending_completion_notify_open_id.as_deref(), Some(OWNER));
}

#[tokio::test]
async fn a_pending_prompt_counts_as_working_until_its_window_closes() {
    let fx = fixture();
    fx.svc.set_sync_timing(SyncTiming { min_patch_interval: 0.0, pending_turn_bridge_window: 0.2, auto_bind_delay: 0.0, ..SyncTiming::default() });
    bound(&fx).await;
    deliver_prompt(&fx, "hello").await;
    fx.svc.sync_tick().await;
    assert_eq!(binding(&fx).unwrap().activity_state, TopicActivityState::Working);
    tokio::time::sleep(Duration::from_millis(300)).await;
    fx.svc.sync_tick().await;
    let b = binding(&fx).unwrap();
    assert!(b.pending_turn_prompt.is_none(), "the window closed without output");
    assert_eq!(b.activity_state, TopicActivityState::Idle);
    assert!(b.pending_completion_notify_open_id.is_none(), "a turn that never ran is not announced");
}

// MARK: - Exit and resume

#[tokio::test]
async fn an_exited_agent_ends_its_topic_and_a_resume_of_its_conversation_continues_it() {
    let fx = fixture();
    fx.track_a.0.lock().insert(
        BLOCK.into(),
        TrackAReading { lines: vec!["> hi".into(), "".into(), "  Session output preserved".into()], session_key: Some("claude:s1".into()), modified_at: None, usage: None, ..Default::default() },
    );
    let b = bound(&fx).await;
    fx.bridge.set_phase(BLOCK, Phase::Working, 1);
    fx.bridge.set_screen(BLOCK, "Claude Code ready\nmore");
    fx.svc.sync_tick().await;
    let segment = binding(&fx).unwrap().streaming_message_id;
    fx.feishu.clear();

    fx.bridge.edit(BLOCK, |blk| blk.exited = Some(0));
    fx.svc.sync_tick().await;
    assert!(binding(&fx).is_none(), "the topic ends with the agent");
    let root_patch = fx.feishu.patches_of(&b.root_message_id).pop().expect("root patched");
    assert!(root_patch.contains("Exited"), "{root_patch}");
    let seg_patch = fx.feishu.patches_of(&segment).pop().expect("segment patched");
    assert!(seg_patch.contains("Exited") && seg_patch.contains("Session output preserved"), "{seg_patch}");
    assert!(fx.svc.topics.read().is_exited_root_message_id(&b.root_message_id));
    assert!(fx.svc.topics.read().archived_by_session_key().contains_key("claude:s1"));

    // The conversation resumes in a new block: the same topic continues, no new root.
    fx.bridge.remove(BLOCK);
    fx.feishu.clear();
    fx.bridge.add("block:agent-2", Some("claude"));
    fx.track_a.0.lock().insert(
        "block:agent-2".into(),
        TrackAReading { lines: vec!["> hi".into(), "".into(), "  Session output preserved".into()], session_key: Some("claude:s1".into()), modified_at: None, usage: None, ..Default::default() },
    );
    fx.svc.sync_tick().await;
    assert!(fx.feishu.posts().is_empty(), "no new root for a resumed conversation");
    let revived = fx.svc.topics.read().binding("block:agent-2").cloned().expect("revived");
    assert_eq!(revived.root_message_id, b.root_message_id);
    assert!(!fx.svc.topics.read().is_exited_root_message_id(&b.root_message_id));
    assert!(fx.feishu.patches_of(&b.root_message_id).iter().any(|c| !c.contains("Exited")), "the root is live again");
    assert!(fx.feishu.replies().is_empty(), "history is not replayed into the topic");
}

fn turn(id: &str, kind: crate::dual_track::TranscriptTurnKind, text: &str) -> crate::dual_track::TranscriptTurn {
    crate::dual_track::TranscriptTurn {
        id: id.into(),
        kind,
        text: text.into(),
        thinking: None,
        tools: Vec::new(),
        steps: Vec::new(),
        images: Vec::new(),
    }
}

/// A reading of conversation `key` with these turns, as the agents' files give it.
fn record(key: &str, turns: Vec<crate::dual_track::TranscriptTurn>) -> TrackAReading {
    TrackAReading {
        lines: super::track_a::render_virtual_screen(&turns, false),
        session_key: Some(key.into()),
        turns: Some(turns),
        ..Default::default()
    }
}

/// The agent's record now holds this conversation, in the shape the screen-driven tests wrote
/// it before cards were made from records alone: `> prompt` is a user turn, `⏺ reply` the
/// assistant's, an indented row continues the reply. Other rows (a banner) are no turn.
fn set_record(fx: &Fx, block: &str, conversation: &[&str]) {
    use crate::dual_track::TranscriptTurnKind::{Assistant, User};
    let mut turns: Vec<crate::dual_track::TranscriptTurn> = Vec::new();
    for (i, row) in conversation.iter().enumerate() {
        if let Some(prompt) = row.strip_prefix("> ") {
            turns.push(turn(&format!("u-{i}"), User, prompt));
        } else if let Some(reply) = row.strip_prefix("⏺ ") {
            turns.push(turn(&format!("a-{i}"), Assistant, reply));
        } else if let (Some(more), Some(last)) = (row.strip_prefix("  "), turns.last_mut().filter(|t| t.kind == Assistant)) {
            last.text.push('\n');
            last.text.push_str(more);
        }
    }
    fx.track_a.0.lock().insert(block.into(), record("claude:s1", turns));
    fx.bridge.edit(block, |_| {});
}

fn cards_text(fx: &Fx) -> String {
    fx.feishu.sent().iter().map(|s| format!("{s:?}")).collect()
}

/// User report 2026-12-17: a conversation relaunched in a new tab revived its topic, and the
/// reply to the prompt sent seven seconds later never reached Feishu. The screen path holds new
/// output back for 15 seconds after a revive, in case the screen replays history; the record
/// says which turns are new, so nothing new is held back and nothing old is replayed.
#[tokio::test]
async fn a_revived_topic_streams_the_next_turn_and_its_reply_at_once() {
    use crate::dual_track::TranscriptTurnKind::{Assistant, User};
    let fx = fixture();
    fx.track_a.0.lock().insert(BLOCK.into(), record("claude:s1", Vec::new()));
    let b = bound(&fx).await;
    fx.bridge.edit(BLOCK, |blk| blk.exited = Some(0));
    fx.svc.sync_tick().await;
    assert!(binding(&fx).is_none(), "the topic ends with the agent");
    fx.bridge.remove(BLOCK);
    fx.feishu.clear();

    // The same conversation, with no turns yet, in a new tab: the topic is revived.
    fx.bridge.add("block:agent-2", Some("claude"));
    fx.bridge.set_screen("block:agent-2", "Claude Code ready");
    fx.track_a.0.lock().insert("block:agent-2".into(), record("claude:s1", Vec::new()));
    fx.svc.sync_tick().await;
    let revived = fx.svc.topics.read().binding("block:agent-2").cloned().expect("revived");
    assert_eq!(revived.root_message_id, b.root_message_id);
    fx.feishu.clear();

    let prompt = turn("claude-u-10", User, "print reasoning effort value");
    fx.track_a.0.lock().insert("block:agent-2".into(), record("claude:s1", vec![prompt.clone()]));
    fx.bridge.set_phase("block:agent-2", Phase::Working, 1);
    fx.svc.sync_tick().await;
    assert!(cards_text(&fx).contains("print reasoning effort value"), "{}", cards_text(&fx));

    let reply = turn("claude-a-20", Assistant, "Reasoning effort for this session: **80**");
    fx.track_a.0.lock().insert("block:agent-2".into(), record("claude:s1", vec![prompt, reply]));
    fx.bridge.set_phase("block:agent-2", Phase::Idle, 1);
    fx.svc.sync_tick().await;
    let sent = cards_text(&fx);
    assert!(sent.contains("Reasoning effort for this session"), "the reply reaches the card: {sent}");
}

#[tokio::test]
async fn a_revived_topic_replays_no_history_and_streams_only_later_turns() {
    use crate::dual_track::TranscriptTurnKind::{Assistant, User};
    let fx = fixture();
    let history = vec![turn("claude-u-1", User, "old question"), turn("claude-a-2", Assistant, "Old answer.")];
    fx.track_a.0.lock().insert(BLOCK.into(), record("claude:s1", history.clone()));
    bound(&fx).await;
    fx.bridge.edit(BLOCK, |blk| blk.exited = Some(0));
    fx.svc.sync_tick().await;
    fx.bridge.remove(BLOCK);
    fx.feishu.clear();

    fx.bridge.add("block:agent-2", Some("claude"));
    fx.bridge.set_screen("block:agent-2", "Claude Code ready\n> old question\n⏺ Old answer.");
    fx.track_a.0.lock().insert("block:agent-2".into(), record("claude:s1", history.clone()));
    fx.svc.sync_tick().await;
    fx.svc.sync_tick().await;
    assert!(fx.feishu.replies().is_empty(), "history is not replayed: {:?}", fx.feishu.sent());

    let mut later = history;
    later.push(turn("claude-u-3", User, "new question"));
    later.push(turn("claude-a-4", Assistant, "New answer."));
    fx.track_a.0.lock().insert("block:agent-2".into(), record("claude:s1", later));
    fx.bridge.set_phase("block:agent-2", Phase::Working, 2);
    fx.svc.sync_tick().await;
    let sent = cards_text(&fx);
    assert!(sent.contains("New answer."), "{sent}");
    assert!(!sent.contains("Old answer."), "only the turn after the revive: {sent}");
}

// MARK: - Antigravity's two logs across an upgrade

/// An Antigravity conversation's own files, read as `AgentFilesTrackA` reads them
/// (`dual_track::try_extract_structured_turns`): the log the rule picks
/// (`deck_log::agy::log_path`), its turns as the summary shapes them, the session named by its
/// folder.
struct AgyFilesTrackA {
    logs: PathBuf,
}

impl TrackASource for AgyFilesTrackA {
    fn read(&self, block: &BlockSnapshot, include_thinking: bool) -> Option<TrackAReading> {
        if block.agent.as_deref() != Some("agy") {
            return None;
        }
        let path = crate::deck_log::agy::log_path(&self.logs.join(fugue_agents::logs::agy::FULL_TRANSCRIPT));
        if !path.is_file() {
            return None;
        }
        let turns = crate::dual_track::log_turns_for_test("agy", &path).unwrap_or_default();
        let id = super::track_a::session_id_from_path("track_a_antigravity", &path.to_string_lossy())?;
        Some(TrackAReading {
            lines: super::track_a::render_virtual_screen(&turns, include_thinking),
            session_key: Some(format!("agy:{id}")),
            turns: Some(turns),
            ..Default::default()
        })
    }
}

/// The server started again on the same state (`fx.dir`) and terminals: a new service, whose
/// topics are the ones saved, and nothing of the old one's memory. Feishu is a fresh recording.
fn restarted(fx: &Fx, track_a: Arc<dyn TrackASource>) -> (Arc<FeishuService>, Arc<Feishu>) {
    {
        let mut topics = fx.svc.topics.write();
        assert!(topics.flush());
        topics.wait_for_saves();
    }
    let svc = FeishuService::new(fx.dir.clone(), Arc::clone(&fx.bridge) as Arc<dyn ServerBridge>);
    let feishu = Arc::new(Feishu::default());
    // Feishu goes on counting: a new card never has an earlier one's id.
    *feishu.posts.lock() = *fx.feishu.posts.lock();
    *feishu.replies.lock() = *fx.feishu.replies.lock();
    svc.set_messenger(Arc::clone(&feishu) as Arc<dyn FeishuMessenger>);
    svc.replace_config_quietly(fx.svc.get_config());
    svc.set_track_a_source(Some(track_a));
    svc.set_sync_timing(fx.svc.sync.timing());
    (svc, feishu)
}

fn agy_record(step: usize, kind: &str, fields: Value) -> Value {
    let mut record = json!({"step_index": step, "type": kind, "status": "DONE", "created_at": "2026-12-20T08:00:00Z"});
    record.as_object_mut().unwrap().extend(fields.as_object().unwrap().clone());
    record
}

/// The first two turns of an Antigravity conversation: the first with a reply longer than the
/// compact log keeps.
fn agy_first_turns() -> Vec<Value> {
    use crate::deck_log::agy::tests::long_text;
    vec![
        agy_record(0, "USER_INPUT", json!({"content": "<USER_REQUEST>\nfirst question\n</USER_REQUEST>"})),
        agy_record(1, "PLANNER_RESPONSE", json!({"thinking": "Look first.", "tool_calls": [
            {"name": "run_command", "args": {"CommandLine": "make test", "WaitMsBeforeAsync": 500, "toolSummary": "Run the tests"}}]})),
        agy_record(2, "GENERIC", json!({"content": format!("Command exited with code 0.\n\nCommand output:\n{}", long_text("OUTPUT", 6000))})),
        agy_record(3, "PLANNER_RESPONSE", json!({"content": long_text("FIRST", 9000)})),
        agy_record(4, "USER_INPUT", json!({"content": "<USER_REQUEST>\nsecond question\n</USER_REQUEST>"})),
        agy_record(5, "PLANNER_RESPONSE", json!({"content": "Second answer."})),
    ]
}

/// An Antigravity terminal on its first tick: the agent, Antigravity's names, bound.
async fn bound_agy(fx: &Fx, logs: &std::path::Path) -> TopicBinding {
    fx.track_a.0.lock().clear();
    fx.svc.set_track_a_source(Some(Arc::new(AgyFilesTrackA { logs: logs.to_path_buf() })));
    fx.bridge.add(BLOCK, Some("agy"));
    fx.bridge.edit(BLOCK, |b| {
        b.program_name = "agy".into();
        b.title = "Antigravity".into();
    });
    fx.bridge.set_phase(BLOCK, Phase::Working, 1);
    fx.svc.sync_tick().await;
    binding(fx).expect("the agy terminal gets its topic")
}

/// Every card sent: what each new one and each update showed.
fn sent_cards(feishu: &Feishu) -> Vec<String> {
    feishu
        .sent()
        .into_iter()
        .filter_map(|s| match s {
            Sent::Post { card, .. } | Sent::Reply { card, .. } | Sent::Patch { card, .. } => Some(card.to_string()),
            _ => None,
        })
        .collect()
}

#[tokio::test(start_paused = true)]
async fn interrupted_sync_reloads_mid_patch_and_streams_the_next_agy_turn() {
    use crate::deck_log::agy::tests::write_agy_logs;
    let fx = fixture();
    let logs = fx.dir.join("gemini/brain/example/.system_generated/logs");
    let turns = agy_first_turns();
    write_agy_logs(&logs, &turns[..1], true, true);
    let initial = bound_agy(&fx, &logs).await;
    assert_eq!(initial.activity_state, TopicActivityState::Working);
    let first = initial.shown.unwrap().turn_id.unwrap();

    write_agy_logs(&logs, &turns[..2], true, true);
    let (started, pending) = tokio::sync::oneshot::channel();
    *fx.feishu.stall_patch.lock() = Some(started);
    let svc = fx.svc.clone();
    let pump = tokio::spawn(async move { svc.sync_tick().await });
    let task = pump.abort_handle();
    *fx.svc.card_pump_task.lock() = Some(pump);
    tokio::time::timeout(Duration::from_secs(5), pending).await.unwrap().unwrap();
    assert!(fx.svc.sync.locks.describe_holder(BLOCK).contains("held by sync"));

    // Reload without starting any network tasks. The replacement pump uses the same service.
    let cfg = fx.svc.get_config();
    fx.svc.replace_config_quietly(FeishuConfigDto::default());
    fx.svc.reconcile_runtime();
    tokio::time::sleep(Duration::from_millis(1)).await;
    assert!(task.is_finished());
    tokio::time::advance(Duration::from_secs(7200)).await;
    fx.svc.replace_config_quietly(cfg);
    write_agy_logs(&logs, &turns, true, true);
    fx.bridge.set_phase(BLOCK, Phase::Done, 2);
    fx.bridge.add("block:other", Some("codex"));
    fx.svc.sync_tick().await;
    assert!(fx.svc.topics.read().binding("block:other").is_some());
    assert!(!fx.svc.sync.locks.is_locked(BLOCK), "{}", fx.svc.sync.locks.describe_holder(BLOCK));
    // The long first answer and the next turn exceed the limit of two new cards per pass.
    fx.svc.sync_tick().await;
    let resumed = binding(&fx).unwrap();
    assert_eq!(resumed.activity_state, TopicActivityState::Done);
    let shown = resumed.shown.unwrap();
    assert_ne!(shown.turn_id.unwrap(), first);
    assert_eq!(shown.last_card, LastCard::Done);
    assert!(cards_text(&fx).contains("Second answer."));
}

#[tokio::test(start_paused = true)]
async fn interrupted_sync_times_out_a_stalled_patch_and_retries_on_the_next_tick() {
    let fx = fixture();
    let mut topic = bound(&fx).await;
    let ctx = fx.svc.block_context(BLOCK).unwrap();
    // A forced refresh of an idle topic, with no new terminal output to trigger another tick.
    assert_eq!(fx.svc.sync.pane(BLOCK).last_synced, Some(ctx.revision()));
    topic.tab_title = "Old title".into();
    fx.svc.topics.write().set_binding(topic);
    let (started, mut pending) = tokio::sync::oneshot::channel();
    *fx.feishu.stall_patch.lock() = Some(started);
    let pass = fx.svc.sync_block(&ctx, true, false);
    let result = tokio::time::timeout(Duration::from_secs(180), pass).await.expect("the pass has its own deadline");
    pending.try_recv().unwrap();
    assert!(result.unwrap_err().to_string().contains("timed out"));
    assert!(!fx.svc.sync.locks.is_locked(BLOCK));
    fx.svc.sync_tick().await;
    assert_eq!(binding(&fx).unwrap().tab_title, ctx.tab_title());
}

#[tokio::test]
async fn interrupted_sync_contains_a_panicking_patch_and_continues_the_pass() {
    let fx = fixture();
    bound(&fx).await;
    fx.bridge.set_phase(BLOCK, Phase::Working, 1);
    fx.bridge.add("block:other", Some("codex"));
    *fx.feishu.on_patch.lock() = Some(Box::new(|| panic!("broken patch")));
    fx.svc.sync_tick().await;
    assert!(fx.svc.topics.read().binding("block:other").is_some());
    assert!(!fx.svc.sync.locks.is_locked(BLOCK));
    fx.svc.sync_tick().await;
    assert_eq!(binding(&fx).unwrap().activity_state, TopicActivityState::Working);
}

/// The server read Antigravity's compact log, whose ids count up from its byte offsets, until an
/// upgrade made it read the full log beside it (user report 2026-12-20: `<truncated N bytes>`
/// inside a reply): the same conversation's turns then have other ids. Nothing the sync keeps
/// across a restart holds them (the turns that are history are fixed again from the first read),
/// so after the upgrade no turn the topic already had is sent again, and the next turn streams,
/// read whole from the full log.
#[tokio::test]
async fn an_upgrade_onto_the_full_agy_log_neither_replays_nor_skips_turns() {
    use crate::deck_log::agy::tests::{long_text, write_agy_logs};
    let fx = fixture();
    let logs = fx.dir.join("gemini/brain/5b0c2a3e-7d41-4c8e-9f6a-2e1d3c4b5a69/.system_generated/logs");
    let turns = agy_first_turns();

    // The build before: the conversation read from the compact log (as the old reader did; an
    // agy that writes no full one is read the same way still).
    write_agy_logs(&logs, &turns[..1], false, true);
    let b = bound_agy(&fx, &logs).await;
    write_agy_logs(&logs, &turns[..4], false, true);
    fx.bridge.set_phase(BLOCK, Phase::Done, 1);
    fx.svc.sync_tick().await;
    write_agy_logs(&logs, &turns[..5], false, true);
    fx.bridge.set_phase(BLOCK, Phase::Working, 2);
    fx.svc.sync_tick().await;
    write_agy_logs(&logs, &turns, false, true);
    fx.bridge.set_phase(BLOCK, Phase::Done, 2);
    fx.svc.sync_tick().await;
    let before = cards_text(&fx);
    for shown in ["first question", "FIRST-HEAD", "<truncated", "second question", "Second answer."] {
        assert!(before.contains(shown), "{shown:?} before the upgrade: {before}");
    }
    assert!(!before.contains("FIRST-MIDDLE"), "the compact log cut it");
    let cards_before = fx.feishu.replies().len() + fx.feishu.posts().len();

    // The upgrade: the server starts again and reads the full log (the turns after the first
    // have other ids there; the compact log beside it is unchanged).
    let source = AgyFilesTrackA { logs: logs.clone() };
    let block = fx.bridge.get_block(BLOCK).unwrap();
    let user_ids = |r: TrackAReading| {
        r.turns.unwrap().into_iter().filter(|t| t.kind == crate::dual_track::TranscriptTurnKind::User).map(|t| t.id).collect::<Vec<_>>()
    };
    let ids_before = user_ids(source.read(&block, false).unwrap());
    write_agy_logs(&logs, &turns, true, false);
    let ids_after = user_ids(source.read(&block, false).unwrap());
    assert_eq!(ids_before.len(), 2);
    assert_eq!(ids_before[0], ids_after[0]);
    assert_ne!(ids_before[1], ids_after[1], "the second prompt has another id in the full log");
    let (svc, feishu) = restarted(&fx, Arc::new(AgyFilesTrackA { logs: logs.clone() }));
    svc.sync_tick().await;
    svc.sync_tick().await;
    assert_eq!(svc.topics.read().binding(BLOCK).map(|b| b.root_message_id.clone()), Some(b.root_message_id.clone()), "the same topic");
    assert!(feishu.posts().is_empty() && feishu.replies().is_empty(), "no card is sent again: {:?}", feishu.sent());
    for card in sent_cards(&feishu) {
        for old in ["first question", "FIRST-", "second question", "Second answer."] {
            assert!(!card.contains(old), "{old:?} is not shown again: {card}");
        }
    }

    // The next turn streams, whole, and only it.
    let mut more = turns.clone();
    more.push(agy_record(6, "USER_INPUT", json!({"content": "<USER_REQUEST>\nthird question\n</USER_REQUEST>"})));
    write_agy_logs(&logs, &more, true, true);
    fx.bridge.set_phase(BLOCK, Phase::Working, 3);
    svc.sync_tick().await;
    more.push(agy_record(7, "PLANNER_RESPONSE", json!({"content": long_text("THIRD", 9000)})));
    write_agy_logs(&logs, &more, true, true);
    fx.bridge.set_phase(BLOCK, Phase::Done, 3);
    svc.sync_tick().await;
    let after = sent_cards(&feishu);
    let shown = after.join("\n");
    assert!(shown.contains("third question") && shown.contains("THIRD-MIDDLE"), "the new turn, read whole: {shown}");
    assert!(!shown.contains("<truncated"), "{shown}");
    for card in &after {
        for old in ["first question", "FIRST-", "second question", "Second answer."] {
            assert!(!card.contains(old), "{old:?} is not shown again: {card}");
        }
    }
    assert!(feishu.posts().is_empty(), "{:?}", feishu.sent());
    assert!(
        feishu.replies().iter().all(|(_, _, card)| card.to_string().contains("THIRD-") || card.to_string().contains("third question")),
        "each new card is the new turn's (a long reply takes more than one): {:?}",
        feishu.replies()
    );
    let last_card = binding(&fx).unwrap().streaming_message_id;
    assert!(feishu.patches_of(&last_card).is_empty(), "and none of it goes into the card of the turn before");
    assert!(cards_before >= 2, "the turns before had their cards: {cards_before}");
}

/// The same upgrade while the agent works on a turn: the turn's card goes on with it (read whole
/// now), and no turn before it is sent again.
#[tokio::test]
async fn an_upgrade_onto_the_full_agy_log_mid_turn_goes_on_with_the_turn() {
    use crate::deck_log::agy::tests::{long_text, write_agy_logs};
    let fx = fixture();
    let logs = fx.dir.join("gemini/brain/5b0c2a3e-7d41-4c8e-9f6a-2e1d3c4b5a69/.system_generated/logs");
    let mut turns = agy_first_turns();
    turns.push(agy_record(6, "USER_INPUT", json!({"content": "<USER_REQUEST>\nthird question\n</USER_REQUEST>"})));
    turns.push(agy_record(7, "PLANNER_RESPONSE", json!({"thinking": "Working on it.", "tool_calls": [
        {"name": "edit_file", "args": {"Path": "/w/a.rs", "Target": "old()", "Replacement": long_text("EDIT", 5000)}}]})));

    write_agy_logs(&logs, &turns[..6], false, true);
    bound_agy(&fx, &logs).await;
    fx.bridge.set_phase(BLOCK, Phase::Done, 1);
    fx.svc.sync_tick().await;
    write_agy_logs(&logs, &turns, false, true);
    fx.bridge.set_phase(BLOCK, Phase::Working, 2);
    fx.svc.sync_tick().await;
    assert!(cards_text(&fx).contains("third question"), "{}", cards_text(&fx));
    let streaming = binding(&fx).unwrap().streaming_message_id;

    write_agy_logs(&logs, &turns, true, false);
    let (svc, feishu) = restarted(&fx, Arc::new(AgyFilesTrackA { logs: logs.clone() }));
    svc.sync_tick().await;
    turns.push(agy_record(8, "GENERIC", json!({"content": "Edited."})));
    turns.push(agy_record(9, "PLANNER_RESPONSE", json!({"content": long_text("THIRD", 9000)})));
    write_agy_logs(&logs, &turns, true, true);
    fx.bridge.set_phase(BLOCK, Phase::Done, 2);
    svc.sync_tick().await;

    assert!(feishu.posts().is_empty(), "{:?}", feishu.sent());
    assert!(feishu.replies().iter().all(|(_, _, card)| !card.to_string().contains("third question")), "the turn's prompt is not sent again in a new card: {:?}", feishu.replies());
    let shown = sent_cards(&feishu).join("\n");
    assert!(shown.contains("THIRD-MIDDLE"), "the reply reaches the topic, whole: {shown}");
    assert!(feishu.patches_of(&streaming).iter().any(|c| c.contains("third question")), "the turn's card goes on with it: {:?}", feishu.sent());
    for card in sent_cards(&feishu) {
        for old in ["first question", "FIRST-", "second question", "Second answer."] {
            assert!(!card.contains(old), "{old:?} is not shown again: {card}");
        }
    }
}

/// agy creates the compact log first and the full one a moment later: a new conversation's
/// first prompt can be read from the compact log before the full one exists, then from the full
/// one, in the same run. The prompt has the same id in both (both files start with it), so it is
/// streamed once, though the compact log cut it.
#[tokio::test]
async fn a_new_agy_conversation_that_moves_to_its_full_log_streams_its_prompt_once() {
    use crate::deck_log::agy::tests::write_agy_logs;
    let fx = fixture();
    let logs = fx.dir.join("gemini/brain/5b0c2a3e-7d41-4c8e-9f6a-2e1d3c4b5a69/.system_generated/logs");
    let prompt = format!("PROMPT-HEAD {} PROMPT-MIDDLE {} PROMPT-TAIL", "p".repeat(3000), "q".repeat(3000));
    let mut turns = vec![agy_record(0, "USER_INPUT", json!({"content": format!("<USER_REQUEST>\n{prompt}\n</USER_REQUEST>")}))];
    write_agy_logs(&logs, &turns, false, true);
    let b = bound_agy(&fx, &logs).await;
    fx.svc.sync_tick().await;
    assert!(cards_text(&fx).contains("PROMPT-HEAD"), "{}", cards_text(&fx));

    write_agy_logs(&logs, &turns, true, true);
    fx.svc.sync_tick().await;
    turns.push(agy_record(1, "PLANNER_RESPONSE", json!({"content": "Done with it."})));
    write_agy_logs(&logs, &turns, true, true);
    fx.bridge.set_phase(BLOCK, Phase::Done, 1);
    fx.svc.sync_tick().await;

    let shown = cards_text(&fx);
    assert!(shown.contains("PROMPT-MIDDLE") && shown.contains("Done with it."), "{shown}");
    let cards = fx.feishu.replies().len() + fx.feishu.posts().len();
    assert_eq!(cards, 2, "the root card and the turn's one card: {:?}", fx.feishu.sent());
    assert_eq!(binding(&fx).unwrap().root_message_id, b.root_message_id);
}

/// Cards are made from the agents' records alone. An agent the server reads no record of
/// (a program named `grok`) has a topic that shows its state and tells when its turn ends; what its screen
/// shows (banner, prompt, reply) is never copied to a card.
#[tokio::test]
async fn an_agent_with_no_record_shows_its_state_and_the_end_of_its_turn_never_its_screen() {
    let fx = fixture();
    fx.bridge.add(BLOCK, Some("grok"));
    fx.bridge.edit(BLOCK, |b| {
        b.program_name = "grok".into();
        b.title = "Grok".into();
    });
    fx.bridge.set_screen(BLOCK, &lines(&["grok v1.2 ready", "> fix the bug"]));
    fx.svc.sync_tick().await;
    let b = binding(&fx).expect("it gets its topic");
    let first = fx.feishu.replies();
    assert_eq!(first.len(), 1, "{first:?}");

    fx.bridge.set_phase(BLOCK, Phase::Working, 1);
    fx.bridge.set_screen(BLOCK, &lines(&["grok v1.2 ready", "> fix the bug", "", "⏺ Editing three files."]));
    fx.svc.sync_tick().await;
    assert!(fx.feishu.patches_of(&b.root_message_id).iter().any(|c| c.contains("Working")), "the root card follows its state");
    fx.bridge.set_phase(BLOCK, Phase::Done, 1);
    fx.bridge.set_screen(BLOCK, &lines(&["grok v1.2 ready", "> fix the bug", "", "⏺ Editing three files.", "⏺ Fixed it, the tests pass."]));
    fx.svc.sync_tick().await;

    let sent = cards_text(&fx);
    for screen_text in ["grok v1.2", "fix the bug", "Editing three files", "Fixed it"] {
        assert!(!sent.contains(screen_text), "{screen_text:?} reached a card: {sent}");
    }
    assert!(sent.contains(&format!("<at id={OWNER}></at>")), "the end of the turn still notifies: {sent}");
    assert_eq!(binding(&fx).unwrap().activity_state, TopicActivityState::Done);
    assert!(first[0].2.to_string().contains("keeps no conversation record"), "the card says why it is empty: {}", first[0].2);
}

/// The one thing read off the screen: a prompt the agent waits on (an approval, a picker), so
/// it can be seen and answered from Feishu. Also for an agent with no record.
#[tokio::test]
async fn a_prompt_the_agent_waits_on_is_still_shown_from_the_screen() {
    let fx = fixture();
    fx.bridge.add(BLOCK, Some("grok"));
    fx.bridge.edit(BLOCK, |b| b.program_name = "grok".into());
    fx.bridge.set_screen(BLOCK, "grok v1.2 ready");
    fx.svc.sync_tick().await;
    fx.feishu.clear();
    fx.bridge.set_screen(BLOCK, &lines(&["grok v1.2 ready", "⏺ Wrote notes.md", "", "Do you want to proceed?", "❯ 1. Yes", "  2. No"]));
    fx.svc.sync_tick().await;
    let sent = cards_text(&fx);
    assert!(sent.contains("Do you want to proceed?"), "{sent}");
    assert!(!sent.contains("Wrote notes.md") && !sent.contains("grok v1.2"), "only the prompt: {sent}");
}

/// The agents whose records the server reads show nothing of their screen either while a
/// record is not read: Claude Code before it registers its session shows no banner.
#[tokio::test]
async fn a_record_agent_whose_record_is_not_read_yet_shows_nothing_of_its_screen() {
    let fx = fixture();
    fx.bridge.add(BLOCK, Some("claude"));
    fx.bridge.set_screen(BLOCK, &lines(&["Claude Code v2.1.346", "Welcome back!", "> Try \"how does this work?\""]));
    fx.svc.sync_tick().await;
    fx.bridge.set_screen(BLOCK, &lines(&["Claude Code v2.1.346", "/model", "Select model", "  1. Opus 5.5", "  2. Sonnet 5.5"]));
    fx.svc.sync_tick().await;
    let sent = cards_text(&fx);
    for screen_text in ["Claude Code v2", "Welcome back", "how does this work", "Opus 5.5"] {
        assert!(!sent.contains(screen_text), "{screen_text:?} reached a card: {sent}");
    }
    assert_eq!(fx.feishu.replies().len(), 1, "the waiting card only: {:?}", fx.feishu.replies());
    assert!(fx.feishu.replies()[0].2.to_string().contains("Waiting for agent terminal output"));
}

/// A reading of a conversation the agent has not written yet: no record, so no key and no turns
/// (`dual_track::unwritten_conversation`).
fn unwritten() -> TrackAReading {
    TrackAReading { turns: Some(Vec::new()), ..Default::default() }
}

/// User report 2026-12-18: a new TRAE tab's topic got four cards of terminal text (the banner
/// and each page of `/model`'s picker as the user scrolled it) before the first prompt, and the
/// conversation itself as "segment 5". TRAE records nothing until the first prompt; until then
/// the conversation is empty, as Deck shows it, whatever the screen shows.
#[tokio::test]
async fn an_agent_that_has_written_no_conversation_gets_no_cards_from_its_screen() {
    use crate::dual_track::TranscriptTurnKind::{Assistant, User};
    let fx = fixture();
    fx.bridge.add(BLOCK, Some("traex"));
    fx.bridge.edit(BLOCK, |b| b.program_name = "traex".into());
    let banner = ["  █ ─ ─ █  TRAE CLI (v0.221.0)", "  ~/repos/shop-workspace", "  permissions: YOLO mode", "  Good morning"];
    fx.bridge.set_screen(BLOCK, &lines(&banner));
    fx.track_a.0.lock().insert(BLOCK.into(), unwritten());
    fx.svc.sync_tick().await;
    let b = binding(&fx).expect("the agent gets its topic");
    // `/model`, scrolled: each page replaces the one before.
    for page in [
        ["  Select Model", "  Seed-Code-UltraFast    Available for reasoning and image input    75% model load", "  Seed-Evolving    Available for reasoning and image input    30% model load"],
        ["  Select Model", "  GPT-6.1-Sol (current)    Available for reasoning and image input, beta    100% quota left", "  GPT-6-Astra    Available for reasoning and image input, beta    116% model load"],
        ["  Select Model", "  Seed-Dogfooding-2.0    Available for reasoning and image input, beta", "  Seed-Code    Available for image input"],
    ] {
        let mut screen: Vec<&str> = banner.to_vec();
        screen.extend(page);
        fx.bridge.set_screen(BLOCK, &lines(&screen));
        fx.svc.sync_tick().await;
    }
    // The topic's first card waits for the conversation; nothing on the screen is one.
    let waiting = fx.feishu.replies();
    assert_eq!(waiting.len(), 1, "{waiting:?}");
    let sent = cards_text(&fx);
    for screen_text in ["TRAE CLI", "Select Model", "model load", "Good morning"] {
        assert!(!sent.contains(screen_text), "{screen_text:?} reached a card: {sent}");
    }
    let first_card = waiting[0].1.clone();

    // The first prompt, answered within seconds: the record appears with the turn finished.
    let turns = vec![turn("codex-u-1", User, "test"), turn("codex-a-2", Assistant, "收到，能正常回复。")];
    fx.track_a.0.lock().insert(BLOCK.into(), record("traex:t1", turns));
    fx.bridge.set_screen(BLOCK, &lines(&["▍ test", "◆ 收到，能正常回复。", "❯ Summarize recent commits"]));
    fx.svc.sync_tick().await;
    assert_eq!(fx.feishu.replies().len(), 1, "the conversation goes in the topic's first card: {:?}", fx.feishu.replies());
    let card = fx.feishu.patches_of(&first_card).last().cloned().unwrap_or_default();
    assert!(card.contains("test") && card.contains("收到，能正常回复。"), "the first turn, though it had finished: {card}");
    assert!(!card.contains("Select Model") && !card.contains("TRAE CLI"), "{card}");
    assert_eq!(binding(&fx).unwrap().root_message_id, b.root_message_id);
}

/// `/clear` in Codex or TRAE starts a conversation that is not written until its first prompt.
/// The cards stay as they are meanwhile (the old conversation's last card is not emptied, the
/// screen is not followed), and the new conversation's first turn streams when its record
/// comes, though it finished before the read.
#[tokio::test]
async fn a_cleared_conversation_keeps_its_cards_and_the_next_ones_first_turn_streams() {
    use crate::dual_track::TranscriptTurnKind::{Assistant, User};
    let fx = fixture();
    fx.bridge.add(BLOCK, Some("codex"));
    fx.bridge.edit(BLOCK, |b| b.program_name = "codex".into());
    fx.bridge.set_screen(BLOCK, "Codex ready");
    let old = vec![turn("codex-u-1", User, "first question"), turn("codex-a-2", Assistant, "First answer.")];
    fx.track_a.0.lock().insert(BLOCK.into(), record("codex:a", old));
    fx.svc.sync_tick().await;
    assert_eq!(fx.feishu.replies().len(), 1, "{:?}", fx.feishu.replies());
    fx.feishu.clear();

    fx.track_a.0.lock().insert(BLOCK.into(), unwritten());
    fx.bridge.set_screen(BLOCK, &lines(&["OpenAI Codex (v0.178.0)", "model: gpt-6.1-sol", "› Ask Codex to do anything"]));
    fx.svc.sync_tick().await;
    fx.bridge.set_screen(BLOCK, &lines(&["OpenAI Codex (v0.178.0)", "model: gpt-6.1-sol", "Select Model", "› gpt-6.1-sol"]));
    fx.svc.sync_tick().await;
    let sent = cards_text(&fx);
    assert!(fx.feishu.replies().is_empty() && !sent.contains("OpenAI Codex"), "the screen is not followed: {sent}");

    let new = vec![turn("codex-u-9", User, "second question"), turn("codex-a-10", Assistant, "Second answer.")];
    fx.track_a.0.lock().insert(BLOCK.into(), record("codex:b", new));
    fx.bridge.set_screen(BLOCK, &lines(&["› second question", "• Second answer.", "› Ask Codex to do anything"]));
    fx.svc.sync_tick().await;
    let sent = cards_text(&fx);
    assert!(sent.contains("second question") && sent.contains("Second answer."), "{sent}");
    assert!(!sent.contains("First answer."), "the cleared conversation is not replayed: {sent}");
}

/// The footer's model and context are the conversation's own. A tab that goes on to another
/// conversation (`/new`, `/resume`) whose reading has no usage does not keep the numbers of the
/// one before: a Codex thread on `neon` showed the `astra` of the tab's earlier thread.
#[tokio::test]
async fn a_card_never_shows_the_model_of_the_conversation_the_tab_ran_before() {
    use crate::bridge::card_footer::UsageSnapshot;
    let model = |name: &str| UsageSnapshot { model: Some(name.into()), context_used_tokens: Some(20_000), context_window_tokens: Some(200_000), ..Default::default() };
    let reading = |key: &str, lines: &[&str], usage: Option<UsageSnapshot>| TrackAReading {
        lines: lines.iter().map(|l| l.to_string()).collect(),
        session_key: Some(key.into()),
        usage,
        ..Default::default()
    };
    let fx = fixture();
    bound(&fx).await;
    // One turn of `reading`, from its prompt to its finished card.
    let mut turn_no = 0;
    let mut finished_card = |prompt: &'static str, reading: TrackAReading| {
        turn_no += 1;
        let (fx, turn_no) = (&fx, turn_no);
        async move {
            deliver_prompt(fx, prompt).await;
            let card = binding(fx).unwrap().streaming_message_id;
            fx.track_a.0.lock().insert(BLOCK.into(), reading);
            fx.bridge.set_phase(BLOCK, Phase::Working, turn_no);
            fx.svc.sync_tick().await;
            fx.bridge.set_phase(BLOCK, Phase::Done, turn_no);
            fx.svc.sync_tick().await;
            fx.feishu.patches_of(&card).last().cloned().expect("the turn's card was patched")
        }
    };

    let first = finished_card("first task", reading("codex:a", &["> first task", "", "  First reply."], Some(model("gpt-6.3-astra")))).await;
    assert!(first.contains("First reply.") && first.contains("gpt-6.3-astra · ctx 10%"), "{first}");

    // The tab's next conversation, read without usage.
    let second = finished_card("second task", reading("codex:b", &["> second task", "", "  Second reply."], None)).await;
    assert!(second.contains("Second reply."), "{second}");
    assert!(!second.contains("astra") && !second.contains("ctx 10%"), "the earlier conversation's usage: {second}");

    // Its own usage shows once read, and stays while one read of it has none.
    let both = ["> second task", "", "  Second reply.", "", "> third task", "", "  Third reply."];
    let third = finished_card("third task", reading("codex:b", &both, Some(model("gemini-4-neon")))).await;
    assert!(third.contains("Third reply.") && third.contains("gemini-4-neon · ctx 10%"), "{third}");
    let all = [&both[..], &["", "> fourth task", "", "  Fourth reply."]].concat();
    let fourth = finished_card("fourth task", reading("codex:b", &all, None)).await;
    assert!(fourth.contains("Fourth reply.") && fourth.contains("gemini-4-neon · ctx 10%"), "{fourth}");
}

/// A conversation Deck starts with its prompt can finish before the topic is made: the first
/// card shows that turn, prompt and reply.
#[tokio::test]
async fn a_new_topic_shows_a_turn_that_finished_before_it_was_made() {
    use crate::dual_track::TranscriptTurnKind::{Assistant, User};
    let fx = fixture();
    fx.bridge.add(BLOCK, Some("claude"));
    fx.bridge.set_screen(BLOCK, "Claude Code ready");
    fx.track_a.0.lock().insert(
        BLOCK.into(),
        record("claude:s9", vec![turn("claude-u-1", User, "print reasoning effort value"), turn("claude-a-2", Assistant, "It is 80.")]),
    );
    fx.svc.sync_tick().await;
    let replies = fx.feishu.replies();
    assert_eq!(replies.len(), 1, "{replies:?}");
    let card = replies[0].2.to_string();
    assert!(card.contains("print reasoning effort value") && card.contains("It is 80."), "{card}");
}

#[tokio::test]
async fn an_agent_the_server_launched_gets_its_grace_before_its_topic_ends() {
    let fx = fixture();
    fx.bridge.add(BLOCK, None);
    fx.svc.bind_launched_block(BLOCK, "session:work", String::new(), "om_launcher".into(), None, "Codex");
    fx.svc.sync_tick().await;
    assert!(binding(&fx).is_some(), "the agent may still be starting");
    fx.svc.set_sync_timing(SyncTiming { launch_grace: 0.0, min_patch_interval: 0.0, ..SyncTiming::default() });
    fx.svc.sync_tick().await;
    assert!(binding(&fx).is_none(), "past the grace, a shell is not an agent");
}

/// The server names a block's agent only once the agent's terminal UI is open, which a slow
/// start can take past the grace. While the agent's own program is in front its topic waits
/// for it, at the launch and when the agent starts again in place; it ends when the program is
/// gone from the foreground.
#[tokio::test]
async fn a_topic_waits_for_an_agent_whose_terminal_ui_is_not_open_yet() {
    let fx = fixture();
    fx.bridge.add(BLOCK, None);
    fx.svc.bind_launched_block(BLOCK, "session:work", String::new(), "om_launcher".into(), None, "Claude");
    fx.svc.set_sync_timing(SyncTiming { launch_grace: 0.0, min_patch_interval: 0.0, ..SyncTiming::default() });
    // Past the grace its program runs, and the server does not name it the block's agent yet.
    fx.bridge.edit(BLOCK, |b| b.program_name = "claude".into());
    fx.svc.sync_tick().await;
    assert!(binding(&fx).is_some(), "the agent is still starting");
    // Its terminal UI opens.
    fx.bridge.edit(BLOCK, |b| b.agent = Some("claude".into()));
    fx.svc.sync_tick().await;
    assert_eq!(binding(&fx).expect("the session's topic").has_observed_foreground_agent, Some(true));
    // It starts again in place: for a moment its program runs with no terminal UI.
    fx.bridge.edit(BLOCK, |b| b.agent = None);
    fx.svc.sync_tick().await;
    assert!(binding(&fx).is_some(), "the agent is on its way back");
    // Back at the shell, the session is over.
    fx.bridge.edit(BLOCK, |b| b.program_name = "zsh".into());
    fx.svc.sync_tick().await;
    assert!(binding(&fx).is_none(), "the agent quit");
}

#[tokio::test]
async fn a_topic_whose_block_is_gone_is_finalized_with_its_last_text() {
    let fx = fixture();
    let b = bound(&fx).await;
    set_record(&fx, BLOCK, &["Claude Code ready", "> q", "", "⏺ Final words."]);
    fx.svc.sync_tick().await;
    let seg = binding(&fx).unwrap().streaming_message_id;
    fx.feishu.clear();
    fx.bridge.remove(BLOCK);
    fx.svc.sync_tick().await;
    assert!(binding(&fx).is_none());
    assert!(fx.feishu.patches_of(&b.root_message_id).pop().unwrap().contains("Exited"));
    assert!(fx.feishu.patches_of(&seg).pop().unwrap().contains("Final words."));
}

/// The exit cache (`FeishuExitCacheStore`): with the stream's memory gone (a server restart),
/// the exited card still shows the last text, read from the block's exit cache file.
#[tokio::test]
async fn after_a_restart_the_exit_card_shows_the_text_from_the_exit_cache() {
    let fx = fixture();
    let b = bound(&fx).await;
    set_record(&fx, BLOCK, &["Claude Code ready", "> q", "", "⏺ Cached words."]);
    fx.svc.sync_tick().await;
    let seg = binding(&fx).unwrap().streaming_message_id;
    fx.svc.exit_cache.flush();
    let file = fx.svc.exit_cache.file_path(BLOCK).unwrap();
    assert!(std::fs::read_to_string(&file).unwrap().contains("Cached words."), "written to disk");
    // A restart: the stream state and the cache's memory are gone; the binding and file remain.
    fx.svc.sync.forget_block(BLOCK);
    let restarted = super::super::exit_cache::ExitCacheStore::new(Some(&fx.dir));
    assert!(restarted.read(BLOCK).unwrap().contains("Cached words."));
    fx.svc.exit_cache.take_and_delete("block:unrelated", false);
    fx.feishu.clear();
    fx.bridge.remove(BLOCK);
    fx.svc.sync_tick().await;
    assert!(binding(&fx).is_none());
    assert!(fx.feishu.patches_of(&b.root_message_id).pop().unwrap().contains("Exited"));
    assert!(fx.feishu.patches_of(&seg).pop().unwrap().contains("Cached words."));
    assert!(!file.exists(), "the topic's cache is gone with it");
}

// MARK: - Send failures

const REJECTED: &str = "Feishu API error (http=400, code=230011): The message has been recalled.";
const RATE_LIMITED: &str = "Feishu API error (http=429, code=99991400): request trigger frequency limit";

fn expire_backoff(fx: &Fx) {
    fx.svc.sync.update_pane(BLOCK, |p| {
        if let Some(f) = p.send_failure.as_mut() {
            f.retry_at = Some(Utc::now() - chrono::Duration::seconds(1));
        }
    });
}

#[tokio::test]
async fn a_failing_patch_waits_for_its_backoff_and_a_recalled_card_is_given_up() {
    let fx = fixture();
    let b = bound(&fx).await;
    let card = b.streaming_message_id.clone();
    fx.feishu.fail_patches(&card, None, REJECTED);
    fx.bridge.set_phase(BLOCK, Phase::Working, 1);
    set_record(&fx, BLOCK, &["Claude Code ready", "> build", "", "⏺ Bash(swift build)"]);
    fx.svc.sync_tick().await;
    assert_eq!(fx.feishu.attempts(&card), 1);
    for step in 0..3 {
        set_record(&fx, BLOCK, &["Claude Code ready", "> build", "", "⏺ Bash(swift build)", &format!("  step {step}")]);
        fx.svc.sync_tick().await;
    }
    assert_eq!(fx.feishu.attempts(&card), 1, "a failed patch waits for its backoff");

    for _ in 0..2 {
        expire_backoff(&fx);
        fx.svc.sync_tick().await;
    }
    assert_eq!(fx.feishu.attempts(&card), 3);
    let buffer_cards = fx.svc.sync.pane(BLOCK).buffer.unwrap().segment_card_ids;
    assert!(buffer_cards.is_empty(), "the card is given up after three rejections");

    fx.svc.sync_tick().await;
    let replies = fx.feishu.replies();
    assert_eq!(replies.len(), 1, "the turn continues on a new card");
    assert!(replies[0].2.to_string().contains("swift build"));
    assert_eq!(binding(&fx).unwrap().streaming_message_id, replies[0].1);
}

#[tokio::test]
async fn a_rate_limited_patch_waits_longer_each_time_and_keeps_its_card() {
    let fx = fixture();
    let card = bound(&fx).await.streaming_message_id;
    fx.feishu.fail_patches(&card, Some(4), RATE_LIMITED);
    fx.bridge.set_phase(BLOCK, Phase::Working, 1);
    let mut delays = Vec::new();
    for attempt in 0..4 {
        set_record(&fx, BLOCK, &["Claude Code ready", "> q", "", &format!("⏺ step {attempt}")]);
        let started = Utc::now();
        fx.svc.sync_tick().await;
        let failure = fx.svc.sync.pane(BLOCK).send_failure.expect("a rate limit keeps the card");
        assert_eq!(failure.rejections, 0);
        delays.push(seconds_since(failure.retry_at.unwrap(), started));
        expire_backoff(&fx);
    }
    assert!(delays[3] > delays[0] * 4.0, "{delays:?}");
    set_record(&fx, BLOCK, &["Claude Code ready", "> q", "", "⏺ done waiting"]);
    fx.svc.sync_tick().await;
    assert!(fx.feishu.patches_of(&card).last().unwrap().contains("done waiting"));
    assert!(fx.feishu.replies().is_empty(), "no new card was needed");
    assert!(fx.svc.sync.pane(BLOCK).send_failure.is_none());
}

#[test]
fn send_failures_are_sorted_by_whether_retrying_can_help() {
    assert!(!is_rejection(&anyhow!(RATE_LIMITED)));
    assert!(!is_rejection(&anyhow!("Feishu API error (http=502, code=-1): Feishu API error")));
    assert!(!is_rejection(&anyhow!("error sending request: operation timed out")));
    assert!(is_rejection(&anyhow!(REJECTED)));
    assert_eq!(send_retry_delay(1), 2.0);
    assert_eq!(send_retry_delay(2), 4.0);
    assert_eq!(send_retry_delay(3), 8.0);
    assert_eq!(send_retry_delay(30), 60.0);
}

// MARK: - Question cards

const CURSOR_QUESTION: &str = "\
╭──────────────────────────────────────────────────────────────────╮
│ 确认目标                                                          │
│                                                                  │
│ Question 1 of 2                                                  │
│ 1. 要优化哪些模块？ (multi-select)                               │
│                                                                  │
│     [ ] FugueDeck                                                │
│   › [ ] fugue-server                                             │
│     [ ] build.sh                                                 │
│     [ ] Other: (type to answer)                                  │
│                                                                  │
│ ↑/↓ option · ←/→ question · Space select · Enter next/submit · Esc to skip │
╰──────────────────────────────────────────────────────────────────╯
→ Answer questions (Enter to select/next, Esc to skip)
";

#[tokio::test]
async fn a_live_question_shows_on_the_card_and_its_buttons_answer_the_picker() {
    let fx = fixture();
    bound(&fx).await;
    fx.bridge.edit(BLOCK, |b| b.agent = Some("cursor".into()));
    fx.bridge.set_viewport(BLOCK, CURSOR_QUESTION);
    fx.bridge.set_screen(BLOCK, &lines(&["Claude Code ready", "> deploy it", "", "⏺ Where to?"]));
    fx.svc.sync_tick().await;
    let b = binding(&fx).unwrap();
    assert_eq!(b.activity_state, TopicActivityState::Blocked);
    let sent: String = fx.feishu.sent().iter().map(|s| format!("{s:?}")).collect();
    assert!(sent.contains("cursor_question_pick"), "{sent}");
    assert!(sent.contains("build.sh"));

    let action = crate::inbound::FeishuInboundCardAction {
        event_id: "evt_q".into(),
        operator_open_id: OWNER.into(),
        open_message_id: b.streaming_message_id.clone(),
        value: json!({ "op": "cursor_question_pick", "option_index": "2", "block_id": BLOCK }),
        value_map: [("op".to_string(), "cursor_question_pick".to_string()), ("option_index".into(), "2".into()), ("block_id".into(), BLOCK.into())]
            .into_iter()
            .collect(),
        ..Default::default()
    };
    let answer = fx.svc.answer_question_card(&action).await.expect("the server's question card");
    assert_eq!(answer["toast"]["type"], json!("success"), "{answer}");
    let keys: Vec<u8> = fx.bridge.writes.lock().iter().flat_map(|w| w.1.clone()).collect();
    let expected: Vec<u8> = crate::dual_track::cursor_picker_key_chunks(&[2], None, 3, true, 1, false).concat();
    assert!(!expected.is_empty());
    assert_eq!(keys, expected, "build.sh picked from the highlighted row");

    let foreign = crate::inbound::FeishuInboundCardAction {
        open_message_id: "om_someone_elses".into(),
        value: json!({ "op": "cursor_question_pick", "option_index": "0" }),
        ..Default::default()
    };
    assert!(fx.svc.answer_question_card(&foreign).await.is_none(), "another topic's card is not the server's");
}

// MARK: - The app's hand-over

#[tokio::test]
async fn the_apps_topics_are_imported_once_and_stream_from_their_last_card() {
    let fx = fixture();
    fx.bridge.add(BLOCK, Some("claude"));
    fx.bridge.set_screen(BLOCK, "history the app already sent");
    let pane = "3817AAD7-A128-471C-8BA9-D36FAF1EC2E3";
    let app_binding = json!({
        "paneID": pane, "blockID": "block:3817aad7-a128-471c-8ba9-d36faf1ec2e3", "rootMessageID": "om_app_root",
        "streamingMessageID": "om_app_card", "workspaceName": "Work", "tabTitle": "Claude", "agentName": "Claude Code",
        "displayPath": "~/repo", "activityState": "idle", "lastSignature": "", "lastUpdatedAt": 786_000_000.0,
        "historicalCardIDs": ["om_app_root", "om_app_card"], "chatType": "p2p"
    });
    let params = json!({
        "defaults": {
            "feishuBridgeTopicBindings": [pane, app_binding],
            "feishuBridgeExitedRootMessageIDs": ["om_old_root"]
        },
        "pane_blocks": { pane: BLOCK }
    });
    let outcome = fx.svc.import_app_topics(&params).unwrap();
    assert_eq!(outcome["imported"], json!(true), "{outcome}");
    assert_eq!(outcome["topics"], json!(1));
    let b = binding(&fx).expect("imported under the server's block");
    assert_eq!(b.root_message_id, "om_app_root");
    assert_eq!(b.pane_id.as_deref(), Some(pane));
    assert!(fx.svc.topics.read().is_exited_root_message_id("om_old_root"));
    assert_eq!(fx.svc.import_app_topics(&params).unwrap()["imported"], json!(false), "only once");

    // The imported topic streams on into the app's last card, with no new root.
    fx.svc.sync_tick().await;
    assert!(fx.feishu.posts().is_empty());
    assert!(fx.feishu.replies().is_empty());
    assert!(!fx.feishu.patches_of("om_app_card").is_empty(), "the app's last card is the active one");
    fx.bridge.set_phase(BLOCK, Phase::Working, 1);
    set_record(&fx, BLOCK, &["history the app already sent", "> next", "", "⏺ New output after the hand-over."]);
    fx.svc.sync_tick().await;
    let streamed: String = fx.feishu.sent().iter().map(|s| format!("{s:?}")).collect();
    assert!(streamed.contains("New output after the hand-over."), "{streamed}");
    assert!(fx.feishu.posts().is_empty());
}

// MARK: - Pure helpers

#[test]
fn an_echoed_prompt_alone_is_not_output() {
    let d = |l: &[&str]| l.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    assert!(is_echoed_prompt_only(&d(&["> fix the bug"]), Some("fix the bug")));
    assert!(is_echoed_prompt_only(&d(&["│ > fix the bug │", ""]), Some("fix the bug")));
    assert!(!is_echoed_prompt_only(&d(&["> fix the bug", "⏺ Working on it"]), Some("fix the bug")));
    assert!(!is_echoed_prompt_only(&d(&["> fix the bug"]), None));
}

#[test]
fn the_shells_echo_of_the_launch_command_is_dropped() {
    let d = |l: &[&str]| l.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    assert_eq!(strip_leading_shell_launch_echo(&d(&["$ claude --model opus", "", "Claude ready"]), Some("claude --model opus")), d(&["Claude ready"]));
    assert_eq!(strip_leading_shell_launch_echo(&d(&["Claude ready"]), Some("claude")), d(&["Claude ready"]));
}

#[test]
fn code_fences_are_balanced_before_a_cut() {
    let d = |l: &[&str]| l.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    let text = d(&["```rust", "fn a() {}", "```", "after"]);
    assert!(has_balanced_code_fences(&text, 3));
    assert!(!has_balanced_code_fences(&text, 2));
}

#[test]
fn a_live_prompt_already_at_the_end_of_the_reply_is_not_repeated() {
    let d = |l: &[&str]| l.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    let track_a = d(&["> q", "", "  Pick one:", "  1. Yes", "  2. No"]);
    assert_eq!(append_live_interactive_prompt_lines(&d(&["1. Yes", "2. No"]), &track_a), track_a);
    let appended = append_live_interactive_prompt_lines(&d(&["Do you want to proceed?", "❯ 1. Yes"]), &d(&["> q", "", "  Running."]));
    assert_eq!(appended.last().map(String::as_str), Some("❯ 1. Yes"));
}

/// A turn's last card keeps "Sent to" and its context line, on one line, once the next turn
/// starts. It used to lose the context then (the usage read by that time is the next turn's),
/// so older cards showed only "Sent to" and the running one only its context.
async fn first_turn_card_after_the_next_turn_starts(next_turn_from_feishu: bool) -> String {
    use crate::bridge::card_footer::UsageSnapshot;
    let usage = |used: i64| UsageSnapshot {
        model: Some("claude-opus-5-5".into()),
        context_used_tokens: Some(used),
        context_window_tokens: Some(1_000_000),
        turn_duration_seconds: Some(12.0),
        ..Default::default()
    };
    let reading = |lines: &[&str], used: i64| TrackAReading {
        lines: lines.iter().map(|l| l.to_string()).collect(),
        session_key: Some("claude:abc".into()),
        usage: Some(usage(used)),
        ..Default::default()
    };
    let fx = fixture();
    bound(&fx).await;
    deliver_prompt(&fx, "first task").await;
    let first_card = binding(&fx).unwrap().streaming_message_id;
    let first = ["> first task", "", "  First reply."];
    fx.track_a.0.lock().insert(BLOCK.into(), reading(&first, 120_000));
    fx.bridge.set_phase(BLOCK, Phase::Working, 1);
    fx.svc.sync_tick().await;
    fx.bridge.set_phase(BLOCK, Phase::Done, 1);
    fx.svc.sync_tick().await;
    let finished = fx.feishu.patches_of(&first_card).last().cloned().expect("the first turn's card was patched");
    assert!(finished.contains("ctx 12% (120k/1.0M)"), "{finished}");

    if next_turn_from_feishu {
        deliver_prompt(&fx, "second task").await;
    }
    let both = ["> first task", "", "  First reply.", "", "> second task", "", "  Second reply."];
    fx.track_a.0.lock().insert(BLOCK.into(), reading(&both, 300_000));
    fx.bridge.set_phase(BLOCK, Phase::Working, 2);
    fx.svc.sync_tick().await;
    fx.feishu.patches_of(&first_card).last().cloned().expect("the first turn's card was patched")
}

fn sent_to_and_context_on_one_line(card: &str) -> bool {
    // One markdown line: the mention, then the first turn's context (not the second's).
    card.split("\\n").chain(card.split('"')).any(|piece| {
        piece.contains(&format!("<at id={OWNER}></at> · ")) && piece.contains("ctx 12% (120k/1.0M)")
    })
}

#[tokio::test]
async fn a_turns_last_card_keeps_sent_to_and_its_context_when_the_next_turn_is_typed() {
    let sealed = first_turn_card_after_the_next_turn_starts(false).await;
    assert!(sealed.contains("First reply."), "{sealed}");
    assert!(sent_to_and_context_on_one_line(&sealed), "{sealed}");
    assert!(!sealed.contains("ctx 30%"), "the next turn's usage stays off it: {sealed}");
}

#[tokio::test]
async fn a_turns_last_card_keeps_sent_to_and_its_context_when_a_prompt_comes_from_feishu() {
    let sealed = first_turn_card_after_the_next_turn_starts(true).await;
    assert!(sealed.contains("First reply."), "{sealed}");
    assert!(sent_to_and_context_on_one_line(&sealed), "{sealed}");
}

// MARK: - Topic routes

#[test]
fn a_revived_topic_of_a_routed_tab_resumes_only_into_the_routes_group() {
    // testRevivedBindingResumesOnlyIntoTheRoutedGroup
    let now = Utc::now();
    let mut revived = TopicBinding::new(BLOCK, "om_dm_root", now);
    revived.chat_id = Some(OWNER.into());
    revived.chat_type = Some("p2p".into());
    assert!(!point_revived_binding(&mut revived.clone(), None, Some("oc_team")), "its only topic is in direct messages");
    assert!(point_revived_binding(&mut revived.clone(), None, None), "unrouted, it resumes there");

    revived.record_root_thread("om_team_root", Some("oc_team"), Some("group"), SessionLayout::Topic);
    revived.record_root_thread("om_flat_root", Some("oc_flat"), Some("group"), SessionLayout::Flat);
    let mut routed = revived.clone();
    assert!(point_revived_binding(&mut routed, None, Some("oc_team")));
    assert_eq!(routed.root_message_id, "om_team_root");
    assert_eq!((routed.chat_id.as_deref(), routed.chat_type.as_deref()), (Some("oc_team"), Some("group")));

    // A flat root in the route's group is not a topic there; a flat group binding still wins.
    assert!(!point_revived_binding(&mut revived.clone(), None, Some("oc_flat")));
    let mut flat = revived.clone();
    assert!(point_revived_binding(&mut flat, Some("oc_flat"), Some("oc_team")));
    assert_eq!(flat.root_message_id, "om_flat_root");
}

// MARK: - The agent's status line in the footer

#[tokio::test]
async fn the_footer_takes_the_context_from_the_agents_status_line_report() {
    use crate::bridge::card_footer::UsageSnapshot;
    let fx = fixture();
    let block = "block:6F1E7B0A-2C3D-4E5F-8A9B-0C1D2E3F4A5B";
    let dir = fx.dir.join("statusline");
    let pane_dir = dir.join("6f1e7b0a-2c3d-4e5f-8a9b-0c1d2e3f4a5b");
    std::fs::create_dir_all(&pane_dir).unwrap();
    let now = Utc::now();
    let report = json!({
        "agent": "claude", "contextPercent": 41.6, "contextWindowTokens": 1_000_000, "model": "claude-opus-4-8[1m]",
        "sessionID": "s-1", "timestampMs": now.timestamp_millis() - 2_000
    });
    std::fs::write(pane_dir.join("latest.json"), report.to_string()).unwrap();

    let ctx = BlockContext { block: snapshot(block, Some("claude")), session_label: "Work".into(), window_label: String::new() };
    let ps = PaneState {
        latest_usage: Some(UsageSnapshot {
            model: Some("claude-opus-4-8".into()),
            context_used_tokens: Some(150_000),
            context_window_tokens: Some(200_000),
            ..Default::default()
        }),
        ..Default::default()
    };
    let cfg = fx.svc.get_config();
    let settings = BridgeSettings::from_config(&cfg);
    let footer = |binding: &TopicBinding, ctx: &BlockContext| fx.svc.card_footer(ctx, binding, &ps, &cfg, &settings, true, false, None, now).unwrap();
    let mut binding = fx.svc.new_topic_binding(NewTopic { block_id: block.into(), root_message_id: "om_root".into(), ..Default::default() });
    binding.agent_session_key = Some("claude:s-1".into());

    // No directory named: the record alone, with the window it lets one guess.
    assert_eq!(footer(&binding, &ctx), "claude-opus-4-8 · ctx 75% (150k/200k)");
    // The report's percentage and window; the record's model.
    fx.svc.set_statusline_dir(Some(dir.clone()));
    assert_eq!(footer(&binding, &ctx), "claude-opus-4-8 · ctx 42% (150k/1.0M)");
    // Another session's report, or another agent's terminal: left out.
    binding.agent_session_key = Some("claude:s-2".into());
    assert_eq!(footer(&binding, &ctx), "claude-opus-4-8 · ctx 75% (150k/200k)");
    binding.agent_session_key = Some("claude:s-1".into());
    let codex = BlockContext { block: snapshot(block, Some("codex")), session_label: "Work".into(), window_label: String::new() };
    assert_eq!(footer(&binding, &codex), "claude-opus-4-8 · ctx 75% (150k/200k)");

    // The terminal's topic ended: its report goes with it.
    fx.svc.clear_statusline_report(block, true);
    assert!(!pane_dir.exists());
    assert_eq!(footer(&binding, &ctx), "claude-opus-4-8 · ctx 75% (150k/200k)");
}

#[tokio::test]
async fn resumed_session_in_flat_group_keeps_group_binding_and_revives_in_group() {
    let fx = fixture();
    let mut cfg = fx.svc.get_config();
    cfg.bridge = Some(json!({ "group_session_layout": "flat", "auto_bind_agent_panes": true }));
    fx.svc.replace_config_quietly(cfg);

    let bound_at = Utc::now() - chrono::Duration::hours(2);
    {
        let mut topics = fx.svc.topics.write();
        topics.set_group_binding("oc_flat_resume", "Flat Team", "block:old-agent", bound_at);
        topics.update_group_binding("oc_flat_resume", |g| {
            g.observed_session_name = Some("Old Session".into());
            g.expected_chat_name = Some("Flat Team".into());
            g.auto_rename_stopped = Some(true);
        });
        let mut archived = fx.svc.new_topic_binding(NewTopic {
            block_id: "block:old-agent".into(),
            root_message_id: "om_flat_root".into(),
            chat_id: "oc_flat_resume".into(),
            chat_type: Some("group".into()),
            ..Default::default()
        });
        archived.record_root_thread("om_flat_root", Some("oc_flat_resume"), Some("group"), SessionLayout::Flat);
        archived.agent_session_key = Some("claude:s-flat".into());
        topics.archive_binding_for_resume(&archived, SessionKeySources::default(), true, bound_at);
    }

    // After restart, a new block appears and the reconcile tick runs before the agent finishes starting.
    fx.bridge.remove(BLOCK);
    fx.bridge.add("block:new-agent", Some("claude"));
    fx.track_a.0.lock().insert(
        "block:new-agent".into(),
        TrackAReading { lines: vec!["> hi".into(), "".into(), "  still here".into()], session_key: Some("claude:s-flat".into()), ..Default::default() },
    );
    fx.svc.reconcile_group_bindings().await;
    fx.svc.sync_tick().await;

    let group = fx.svc.topics.read().group_binding_for_chat("oc_flat_resume").cloned().expect("group binding kept");
    assert_eq!(group.block_id, "block:new-agent");
    assert_eq!(group.bound_at, bound_at);
    assert_eq!(group.observed_session_name.as_deref(), Some("Old Session"));
    assert_eq!(group.expected_chat_name.as_deref(), Some("Flat Team"));
    assert_eq!(group.auto_rename_stopped, Some(true));
    let revived = fx.svc.topics.read().binding("block:new-agent").cloned().expect("flat topic revived");
    assert_eq!(revived.root_message_id, "om_flat_root");
    assert_eq!(revived.chat_id.as_deref(), Some("oc_flat_resume"));
    assert!(
        !fx.feishu.posts().iter().any(|(_, _, c)| c.to_string().contains("Terminal Tab Closed")),
        "no unbind notice: {:?}",
        fx.feishu.posts()
    );
}

#[tokio::test]
async fn restored_agent_with_and_without_session_key_keeps_flat_group_and_revives_topic() {
    let fx = fixture();
    let mut cfg = fx.svc.get_config();
    cfg.bridge = Some(json!({ "group_session_layout": "flat", "auto_bind_agent_panes": true }));
    fx.svc.replace_config_quietly(cfg);

    let bound_at = Utc::now() - chrono::Duration::hours(3);
    {
        let mut topics = fx.svc.topics.write();
        // 1. Tab with a resumable session key (Claude).
        topics.set_group_binding("oc_with_key", "With Key", "block:old-keyed", bound_at);
        let mut keyed = fx.svc.new_topic_binding(NewTopic {
            block_id: "block:old-keyed".into(),
            root_message_id: "om_keyed_root".into(),
            chat_id: "oc_with_key".into(),
            chat_type: Some("group".into()),
            ..Default::default()
        });
        keyed.record_root_thread("om_keyed_root", Some("oc_with_key"), Some("group"), SessionLayout::Flat);
        keyed.agent_session_key = Some("claude:s-keyed".into());
        topics.archive_binding_for_resume(&keyed, SessionKeySources::default(), true, bound_at);

        // 2. Tab whose agent has no probeable session key (e.g. legacy Antigravity record without key).
        topics.set_group_binding("oc_no_key", "No Key", "block:old-nokey", bound_at);
        let mut nokey = fx.svc.new_topic_binding(NewTopic {
            block_id: "block:old-nokey".into(),
            root_message_id: "om_nokey_root".into(),
            chat_id: "oc_no_key".into(),
            chat_type: Some("group".into()),
            ..Default::default()
        });
        nokey.record_root_thread("om_nokey_root", Some("oc_no_key"), Some("group"), SessionLayout::Flat);
        nokey.agent_session_key = None;
        topics.archive_binding_for_resume(&nokey, SessionKeySources::default(), true, bound_at);
    }

    fx.bridge.remove(BLOCK);
    // Restore keyed tab first, run reconcile tick, then restore keyless tab.
    fx.bridge.add("block:new-keyed", Some("claude"));
    fx.svc.note_restored_block("block:new-keyed", Some("block:old-keyed"));
    fx.track_a.0.lock().insert(
        "block:new-keyed".into(),
        TrackAReading { lines: vec!["> hi".into()], session_key: Some("claude:s-keyed".into()), ..Default::default() },
    );
    fx.svc.reconcile_group_bindings().await;

    fx.bridge.add("block:new-nokey", Some("agy"));
    fx.svc.note_restored_block("block:new-nokey", Some("block:old-nokey"));
    fx.svc.reconcile_group_bindings().await;
    fx.svc.sync_tick().await;

    assert_eq!(fx.svc.topics.read().group_binding_for_chat("oc_with_key").map(|g| g.block_id.as_str()), Some("block:new-keyed"));
    assert_eq!(fx.svc.topics.read().group_binding_for_chat("oc_no_key").map(|g| g.block_id.as_str()), Some("block:new-nokey"));

    let revived_keyed = fx.svc.topics.read().binding("block:new-keyed").cloned().expect("keyed topic revived");
    assert_eq!(revived_keyed.root_message_id, "om_keyed_root");
    assert_eq!(revived_keyed.chat_id.as_deref(), Some("oc_with_key"));

    let revived_nokey = fx.svc.topics.read().binding("block:new-nokey").cloned().expect("keyless topic revived by restored_from_block_id");
    assert_eq!(revived_nokey.root_message_id, "om_nokey_root");
    assert_eq!(revived_nokey.chat_id.as_deref(), Some("oc_no_key"));

    assert!(
        !fx.feishu.posts().iter().any(|(_, _, c)| c.to_string().contains("Terminal Tab Closed")),
        "no unbind notice: {:?}",
        fx.feishu.posts()
    );
}

// MARK: - A flat group follows its closed tab's conversation into the tab that resumes it

const FOLLOW_GROUP: &str = "oc_follow";

fn flat_fixture(auto_bind: bool) -> Fx {
    fixture_with(json!({ "group_session_layout": "flat", "auto_bind_agent_panes": auto_bind }))
}

/// A block running Claude on conversation `key`, as its record and its own processes tell.
fn runs_conversation(fx: &Fx, block: &str, key: &str) {
    fx.bridge.add(block, Some("claude"));
    fx.track_a.0.lock().insert(
        block.into(),
        TrackAReading { lines: vec!["> hi".into(), "".into(), "  still here".into()], session_key: Some(key.into()), ..Default::default() },
    );
}

fn follow_group(fx: &Fx) -> Option<GroupBinding> {
    fx.svc.topics.read().group_binding_for_chat(FOLLOW_GROUP).cloned()
}

/// `block` runs conversation `key`, bound to the flat group with its topic streaming there, and
/// a reconcile tick has recorded the conversation on the binding.
async fn bound_tab(fx: &Fx, block: &str, key: &str) -> TopicBinding {
    runs_conversation(fx, block, key);
    fx.svc.topics.write().set_group_binding(FOLLOW_GROUP, "Team", block, Utc::now() - chrono::Duration::hours(1));
    let ctx = fx.svc.block_context(block).expect("live block");
    let topic = fx.svc.sync_block(&ctx, false, true).await.unwrap().expect("the group's topic");
    assert_eq!(topic.chat_id.as_deref(), Some(FOLLOW_GROUP));
    fx.svc.reconcile_group_bindings().await;
    assert_eq!(follow_group(fx).and_then(|g| g.agent_session_key).as_deref(), Some(key), "the conversation is recorded on the binding");
    fx.feishu.clear();
    topic
}

/// The tab closes; the next pass and reconcile tick run.
async fn close_tab(fx: &Fx, block: &str) {
    fx.bridge.remove(block);
    fx.svc.sync_tick().await;
    fx.svc.reconcile_group_bindings().await;
}

fn posted(fx: &Fx, text: &str) -> usize {
    fx.feishu.posts().iter().filter(|(to, _, card)| to == FOLLOW_GROUP && card.to_string().contains(text)).count()
}

/// The user's case: the bound tab broke and closed, and `claude --resume <id>` in a new tab
/// continued the conversation. The group follows it there, and its topic continues in the
/// group's flat root (auto-binding on: the new tab's topic opens in `create_topic`).
#[tokio::test]
async fn a_closed_tabs_group_follows_its_conversation_into_the_tab_that_resumes_it() {
    let fx = flat_fixture(true);
    let old = bound_tab(&fx, "block:old", "claude:s1").await;
    let bound_at = follow_group(&fx).unwrap().bound_at;

    close_tab(&fx, "block:old").await;
    assert!(follow_group(&fx).is_none(), "the closed tab's group is released");
    assert_eq!(posted(&fx, "Terminal Tab Closed"), 1);
    assert_eq!(posted(&fx, "within 24 hours"), 1, "the group is told it follows a resumed session");
    fx.feishu.clear();

    runs_conversation(&fx, "block:new", "claude:s1");
    fx.svc.sync_tick().await;
    let group = follow_group(&fx).expect("the group follows the resumed conversation");
    assert_eq!(group.block_id, "block:new");
    assert_eq!(group.bound_at, bound_at, "the binding is the same, moved");
    let revived = fx.svc.topics.read().binding("block:new").cloned().expect("topic");
    assert_eq!(revived.root_message_id, old.root_message_id, "the topic continues in the group's flat root");
    assert_eq!(revived.chat_id.as_deref(), Some(FOLLOW_GROUP));
    assert_eq!(posted(&fx, "Group Follows Resumed Session"), 1);
    assert!(fx.feishu.posts().iter().all(|(to, _, _)| to == FOLLOW_GROUP), "no new topic elsewhere: {:?}", fx.feishu.posts());

    // Later passes keep it there.
    fx.svc.sync_tick().await;
    fx.svc.reconcile_group_bindings().await;
    assert_eq!(follow_group(&fx).map(|g| g.block_id).as_deref(), Some("block:new"));
}

/// Without auto-binding nothing opens the new tab's topic: reconciliation finds the resumed
/// conversation, binds the group and revives the topic in the group's flat root.
#[tokio::test]
async fn a_closed_tabs_group_follows_a_resumed_conversation_without_auto_binding() {
    let fx = flat_fixture(false);
    let old = bound_tab(&fx, "block:old", "claude:s1").await;
    close_tab(&fx, "block:old").await;
    assert!(follow_group(&fx).is_none());

    runs_conversation(&fx, "block:new", "claude:s1");
    fx.svc.sync_tick().await;
    assert!(follow_group(&fx).is_none(), "auto-binding is off");
    fx.svc.reconcile_group_bindings().await;
    assert_eq!(follow_group(&fx).map(|g| g.block_id).as_deref(), Some("block:new"));
    let revived = fx.svc.topics.read().binding("block:new").cloned().expect("topic");
    assert_eq!(revived.root_message_id, old.root_message_id);
    assert_eq!(revived.chat_id.as_deref(), Some(FOLLOW_GROUP));
}

/// While the old tab is alive its group never moves, even with the conversation resumed in
/// another tab; once the old tab closes, the group moves to that tab at once.
#[tokio::test]
async fn a_live_tab_keeps_its_group_and_hands_it_to_the_resumed_tab_when_it_closes() {
    let fx = flat_fixture(true);
    bound_tab(&fx, "block:old", "claude:s1").await;
    runs_conversation(&fx, "block:new", "claude:s1");
    for _ in 0..2 {
        fx.svc.sync_tick().await;
        fx.svc.reconcile_group_bindings().await;
    }
    assert_eq!(follow_group(&fx).map(|g| g.block_id).as_deref(), Some("block:old"), "never taken from a live tab");
    let elsewhere = fx.svc.topics.read().binding("block:new").cloned().expect("the new tab's own topic");
    assert_ne!(elsewhere.chat_id.as_deref(), Some(FOLLOW_GROUP));

    close_tab(&fx, "block:old").await;
    assert_eq!(follow_group(&fx).map(|g| g.block_id).as_deref(), Some("block:new"));
    let topic = fx.svc.topics.read().binding("block:new").cloned().unwrap();
    assert!(share::binding_streams_into(Some(&topic), FOLLOW_GROUP, SessionLayout::Flat), "its output streams into the group");
    assert_eq!(posted(&fx, "Group Follows Resumed Session"), 1);
    assert_eq!(posted(&fx, "Terminal Tab Closed"), 0);
    assert!(!fx.svc.topics.read().has_detached_group_bindings());
}

/// Two tabs resume the same conversation: exactly one gets the group, and it stays there.
#[tokio::test]
async fn of_two_tabs_resuming_the_conversation_only_one_gets_the_group() {
    let fx = flat_fixture(false);
    bound_tab(&fx, "block:old", "claude:s1").await;
    close_tab(&fx, "block:old").await;
    runs_conversation(&fx, "block:new-1", "claude:s1");
    runs_conversation(&fx, "block:new-2", "claude:s1");
    for _ in 0..3 {
        fx.svc.sync_tick().await;
        fx.svc.reconcile_group_bindings().await;
    }
    let holders: Vec<&str> =
        ["block:new-1", "block:new-2"].into_iter().filter(|b| fx.svc.topics.read().group_binding_for_block(b).is_some()).collect();
    assert_eq!(holders, vec!["block:new-1"]);
    assert_eq!(posted(&fx, "Group Follows Resumed Session"), 1);
}

/// An explicit unbind is final: before the tab closes (nothing is kept) or after (the waiting
/// group stops waiting).
#[tokio::test]
async fn an_explicitly_unbound_group_never_follows_a_resumed_conversation() {
    let fx = flat_fixture(false);
    bound_tab(&fx, "block:old", "claude:s1").await;
    let unbound = fx.svc.handle_groups_rpc("feishu.groups.unbind", &json!({ "chat_id": FOLLOW_GROUP })).await.unwrap();
    assert_eq!(unbound["removed"], json!(true));
    close_tab(&fx, "block:old").await;
    assert!(!fx.svc.topics.read().has_detached_group_bindings());
    runs_conversation(&fx, "block:new", "claude:s1");
    fx.svc.sync_tick().await;
    fx.svc.reconcile_group_bindings().await;
    assert!(follow_group(&fx).is_none());

    let fx = flat_fixture(false);
    bound_tab(&fx, "block:old", "claude:s1").await;
    close_tab(&fx, "block:old").await;
    assert!(fx.svc.topics.read().has_detached_group_bindings());
    fx.svc.handle_groups_rpc("feishu.groups.unbind", &json!({ "chat_id": FOLLOW_GROUP })).await.unwrap();
    assert!(!fx.svc.topics.read().has_detached_group_bindings());
    runs_conversation(&fx, "block:new", "claude:s1");
    fx.svc.sync_tick().await;
    fx.svc.reconcile_group_bindings().await;
    assert!(follow_group(&fx).is_none());
}

/// The group bound to another tab meanwhile stays there; and a wait longer than a day ends.
#[tokio::test]
async fn a_waiting_group_bound_elsewhere_or_waiting_over_a_day_does_not_follow() {
    let fx = flat_fixture(false);
    bound_tab(&fx, "block:old", "claude:s1").await;
    close_tab(&fx, "block:old").await;
    fx.bridge.add("block:shell", None);
    fx.svc.handle_groups_rpc("feishu.groups.bind", &json!({ "chat_id": FOLLOW_GROUP, "block_id": "block:shell" })).await.unwrap();
    runs_conversation(&fx, "block:new", "claude:s1");
    fx.svc.sync_tick().await;
    fx.svc.reconcile_group_bindings().await;
    assert_eq!(follow_group(&fx).map(|g| g.block_id).as_deref(), Some("block:shell"));
    assert!(fx.svc.topics.read().group_binding_for_block("block:new").is_none());

    let fx = flat_fixture(false);
    bound_tab(&fx, "block:old", "claude:s1").await;
    close_tab(&fx, "block:old").await;
    runs_conversation(&fx, "block:new", "claude:s1");
    fx.svc.reconcile_group_bindings_at(Utc::now() + chrono::Duration::hours(25)).await;
    assert!(follow_group(&fx).is_none());
    assert!(!fx.svc.topics.read().has_detached_group_bindings(), "the expired wait is dropped");
}

/// A fresh agent in another tab (another conversation) never takes the closed tab's group.
#[tokio::test]
async fn another_conversation_never_takes_a_closed_tabs_group() {
    let fx = flat_fixture(true);
    bound_tab(&fx, "block:old", "claude:s1").await;
    close_tab(&fx, "block:old").await;
    runs_conversation(&fx, "block:fresh", "claude:s-fresh");
    fx.svc.sync_tick().await;
    fx.svc.reconcile_group_bindings().await;
    assert!(follow_group(&fx).is_none());
    assert!(fx.svc.topics.read().has_detached_group_bindings(), "still waiting for its own conversation");
}

#[tokio::test]
async fn the_footer_deduplicates_status_line_and_extension_quota_windows() {
    use crate::bridge::card_footer::{FooterContext, FooterExtensionConfig, UsageSnapshot};
    let fx = fixture_with(json!({
        "card_footer_extension_command": "fake-quota-script",
        "card_footer_extension_refresh_seconds": 60
    }));
    let block = "block:FE89F30E-2EC6-41C0-A9C8-CE3E38AD708E";
    let dir = fx.dir.join("statusline");
    let pane_dir = dir.join("fe89f30e-2ec6-41c0-a9c8-ce3e38ad708e");
    std::fs::create_dir_all(&pane_dir).unwrap();
    let now = chrono::TimeZone::timestamp_opt(&Utc, 1_800_000_000, 0).unwrap();
    let now_ms = now.timestamp_millis();
    let report = json!({
        "agent": "claude",
        "contextPercent": 60.0,
        "contextWindowTokens": 1_000_000,
        "fiveHour": { "windowMinutes": 300, "usedPercent": 4.0, "resetsAtMs": now_ms + (3 * 3600 + 3 * 60) * 1000, "resetRelative": false },
        "sevenDay": { "windowMinutes": 10_080, "usedPercent": 21.0, "resetsAtMs": now_ms + (23 * 3600 + 3 * 60) * 1000, "resetRelative": false },
        "model": "claude-opus-5-5",
        "sessionID": "s-brain",
        "timestampMs": now_ms - 1_000
    });
    std::fs::write(pane_dir.join("latest.json"), report.to_string()).unwrap();
    fx.svc.set_statusline_dir(Some(dir));
    fx.svc.sync.footer_cache.set_clock(Arc::new(move || now));

    let ctx = BlockContext { block: snapshot(block, Some("claude")), session_label: "Work".into(), window_label: String::new() };
    let ps = PaneState {
        latest_usage: Some(UsageSnapshot {
            model: Some("claude-opus-5-5".into()),
            context_used_tokens: Some(597_000),
            context_window_tokens: Some(1_000_000),
            ..Default::default()
        }),
        ..Default::default()
    };
    let cfg = fx.svc.get_config();
    let settings = BridgeSettings::from_config(&cfg);
    let mut binding = fx.svc.new_topic_binding(NewTopic { block_id: block.into(), root_message_id: "om_root".into(), ..Default::default() });
    binding.agent_session_key = Some("claude:s-brain".into());

    // Prime the extension cache with stale (1-minute-older) 5h/7d strings and a custom segment.
    fx.svc.sync.footer_cache.set_runner(Arc::new(|_, _| {
        Box::pin(async { Some("5h 4% (3h4m)\n7d 21% (23h4m)\nhost-a\n".to_string()) })
    }));
    let ext_cfg = FooterExtensionConfig::new(&settings.card_footer_extension_command, settings.card_footer_extension_refresh_seconds as i64).unwrap();
    let footer_ctx = FooterContext {
        app_id: cfg.app_id.trim().to_string(),
        agent_name: ctx.agent_name(),
        workspace_name: ctx.session_label.clone(),
        working_directory: ctx.block.cwd.clone(),
        session_id: "s-brain".into(),
        model: "claude-opus-5-5".into(),
        context_percent: Some(60),
        elapsed_seconds: Some(87.0),
    };
    assert_eq!(
        fx.svc.sync.footer_cache.refresh_now(&ext_cfg, &footer_ctx).await,
        Some(vec!["5h 4% (3h4m)".to_string(), "7d 21% (23h4m)".to_string(), "host-a".to_string()])
    );

    // Both sources active: live statusline 5h/7d win once each, cached extension 5h/7d are dropped, custom segment stays.
    let with_both = fx.svc.card_footer(&ctx, &binding, &ps, &cfg, &settings, true, true, Some(87.0), now).unwrap();
    assert_eq!(
        with_both,
        "claude-opus-5-5 · ctx 60% (597k/1.0M) · 5h 4% (3h3m) · 7d 21% (23h3m) · ⏱ 1m 27s · host-a"
    );

    // Without a fresh statusline report, the extension's 5h/7d still appear as fallback.
    fx.svc.clear_statusline_report(block, true);
    let fallback = fx.svc.card_footer(&ctx, &binding, &ps, &cfg, &settings, true, true, Some(87.0), now).unwrap();
    assert_eq!(
        fallback,
        "claude-opus-5-5 · ctx 60% (597k/1.0M) · ⏱ 1m 27s · 5h 4% (3h4m) · 7d 21% (23h4m) · host-a"
    );

    // With neither source providing quota, no quota is emitted.
    let no_ext_settings = BridgeSettings::default();
    let no_quota = fx.svc.card_footer(&ctx, &binding, &ps, &cfg, &no_ext_settings, true, true, Some(87.0), now).unwrap();
    assert_eq!(no_quota, "claude-opus-5-5 · ctx 60% (597k/1.0M) · ⏱ 1m 27s");
}

mod ask;
mod background_work;
mod images;
mod next_card;
mod own_message;
