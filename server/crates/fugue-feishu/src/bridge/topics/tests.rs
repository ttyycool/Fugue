//! Ported from the app's tests of `FeishuTopicStore` (FeishuBridgeHardeningTests,
//! FeishuServerTopicRoutesTests, FeishuBridgeFlatGroupTests, FeishuBridgeTests,
//! FeishuCardFooterTests, FeishuScheduleRoutingTests: their store-level assertions), plus tests
//! of what the port adds (the file, the old server bindings, the import from the app).

use super::*;
use crate::cards::CardViewOptions;
use crate::inbound::{FeishuInboundCardAction, FeishuInboundMessage};
use chrono::{Duration as ChronoDuration, TimeZone};
use serde_json::json;
use std::cell::Cell;
use std::collections::HashSet;
use std::sync::Arc;
use std::time::Duration;

fn t(seconds: i64) -> DateTime<Utc> {
    Utc.timestamp_opt(1_800_000_000 + seconds, 0).single().unwrap()
}

fn temp_dir() -> PathBuf {
    std::env::temp_dir().join(format!("fugue-topic-store-{}", uuid::Uuid::new_v4().simple()))
}

fn binding(block: &str, root: &str, streaming: &str) -> TopicBinding {
    let mut b = TopicBinding::new(block, root, t(0));
    b.streaming_message_id = streaming.to_string();
    b.workspace_name = "ws".into();
    b.tab_title = "tab".into();
    b.agent_name = "Claude Code".into();
    b.display_path = "/tmp".into();
    b
}

/// The fixture of FeishuServerTopicRoutesTests: a topic whose roots all have a chat type.
fn routed(block: &str, root: &str, streaming: &str, history: &[&str], extra_roots: &[&str]) -> TopicBinding {
    let mut b = binding(block, root, streaming);
    b.historical_card_ids = Some(history.iter().map(|s| s.to_string()).collect());
    b.root_chat_types_by_message_id = Some(
        std::iter::once(root)
            .chain(extra_roots.iter().copied())
            .map(|id| (id.to_string(), "p2p".to_string()))
            .collect(),
    );
    b
}

fn store_with(bindings: Vec<TopicBinding>) -> TopicStore {
    let mut store = TopicStore::in_memory();
    for b in bindings {
        store.set_binding(b);
    }
    store
}

fn message(message_id: &str, root: Option<&str>, parent: Option<&str>) -> FeishuInboundMessage {
    FeishuInboundMessage {
        message_id: message_id.into(),
        root_id: root.map(str::to_string),
        parent_id: parent.map(str::to_string),
        chat_id: "oc_chat_a".into(),
        chat_type: "p2p".into(),
        ..Default::default()
    }
}

fn card_action(open_message_id: &str, block: Option<&str>) -> FeishuInboundCardAction {
    let mut action = FeishuInboundCardAction { open_message_id: open_message_id.into(), ..Default::default() };
    if let Some(block) = block {
        action.value_map.insert("block".into(), block.into());
    }
    action
}

const SHOP: &str = "block:shop";
const DESIGN: &str = "block:design";

// MARK: - FeishuServerTopicRoutesTests

#[test]
fn each_topic_routes_every_message_id_a_reply_may_point_at_to_its_own_terminal() {
    let store = store_with(vec![
        routed(SHOP, "om_shop_root", "om_shop_card", &["om_shop_old"], &[]),
        routed(DESIGN, "om_design_root", "om_design_card", &["om_design_old", "om_design_card"], &["om_design_root2"]),
    ]);
    let routes = store.topic_routes();
    let by_block: BTreeMap<String, std::collections::BTreeSet<String>> =
        routes.iter().map(|r| (r.block_id.clone(), r.message_ids.iter().cloned().collect())).collect();
    let set = |ids: &[&str]| ids.iter().map(|s| s.to_string()).collect::<std::collections::BTreeSet<_>>();
    assert_eq!(by_block[DESIGN], set(&["om_design_root", "om_design_root2", "om_design_card", "om_design_old"]));
    assert_eq!(by_block[SHOP], set(&["om_shop_root", "om_shop_card", "om_shop_old"]));
    assert_eq!(store.block_for_message_ids(&[Some("om_design_old")]).as_deref(), Some(DESIGN));
    assert_eq!(store.block_for_message_ids(&[Some("om_shop_card")]).as_deref(), Some(SHOP));
}

#[test]
fn an_id_two_topics_claim_goes_to_the_topic_it_is_the_root_of_or_to_neither() {
    // The SHOP topic once kept a card id of the 设计 topic, and both claim a stray id.
    let store = store_with(vec![
        routed(SHOP, "om_shop_root", "om_shop_card", &["om_design_root", "om_stray"], &[]),
        routed(DESIGN, "om_design_root", "om_design_card", &["om_stray"], &[]),
    ]);
    let mut owners: BTreeMap<String, String> = BTreeMap::new();
    for route in store.topic_routes() {
        for id in route.message_ids {
            owners.insert(id, route.block_id.clone());
        }
    }
    assert_eq!(owners.get("om_design_root").map(String::as_str), Some(DESIGN));
    assert_eq!(owners.get("om_stray"), None);
    assert_eq!(store.block_for_message_ids(&[Some("om_design_root")]).as_deref(), Some(DESIGN));
    assert_eq!(store.block_for_message_ids(&[Some("om_stray")]), None);
    // The first id that has an owner decides.
    assert_eq!(
        store.block_for_message_ids(&[None, Some("  "), Some("om_stray"), Some(" om_shop_root ")]).as_deref(),
        Some(SHOP)
    );
}

#[test]
fn the_routes_are_the_same_each_time() {
    let store = store_with(vec![
        routed(SHOP, "om_shop_root", "om_shop_card", &[], &[]),
        routed(DESIGN, "om_design_root", "om_design_card", &[], &[]),
    ]);
    assert_eq!(store.topic_routes(), store.topic_routes());
    assert_eq!(store.topic_routes().iter().map(|r| r.block_id.as_str()).collect::<Vec<_>>(), vec![DESIGN, SHOP]);
}

#[test]
fn a_topic_without_message_ids_gets_no_route() {
    let store = store_with(vec![binding("block:empty", "", "")]);
    assert!(store.topic_routes().is_empty());
    assert_eq!(store.block_for_message_ids(&[Some("")]), None);
}

#[test]
fn the_card_the_server_pumps_routes_to_its_topic_as_the_servers_own_lookup_did() {
    let mut own = binding("block:own", "om_own_root", "");
    own.card_message_id = Some("om_own_card".into());
    let store = store_with(vec![own]);
    assert_eq!(store.block_for_message_ids(&[Some("om_own_card")]).as_deref(), Some("block:own"));
    assert_eq!(store.find_binding_matching(&["om_own_card"]).map(|b| b.block_id.as_str()), Some("block:own"));
}

// MARK: - FeishuBridgeHardeningTests.testFeishuTopicStorePersistenceReconciliationAndProbeCache

#[test]
fn the_store_finds_saves_reloads_archives_and_resumes_topics() {
    let dir = temp_dir();
    let block_a = "block:a";
    let mut store = TopicStore::open(&dir);
    let mut binding_a = binding(block_a, "om_root_a", "om_stream_a");
    binding_a.last_signature = "sig_a".into();
    binding_a.historical_card_ids = Some(vec!["om_hist_a".into()]);
    binding_a.chat_id = Some("oc_chat_a".into());
    binding_a.chat_type = Some("p2p".into());
    binding_a.agent_session_key = Some("claude:session-alpha".into());
    binding_a.app_block_id = Some("block:3817aad7-a128-471c-8ba9-d36faf1ec2e3".into());
    store.set_binding(binding_a.clone());
    assert_eq!(store.binding(block_a).map(|b| b.root_message_id.as_str()), Some("om_root_a"));

    // Message-id and card-action lookups match root, streaming, historical ids, and the block.
    let reply = message("om_reply_1", Some("om_hist_a"), None);
    assert_eq!(store.find_binding_for_message(&reply).map(|b| b.block_id.as_str()), Some(block_a));
    assert_eq!(
        store.find_binding_for_card_action(&card_action("om_unrelated", Some(block_a))).map(|b| b.block_id.as_str()),
        Some(block_a)
    );
    assert_eq!(
        store.find_binding_for_card_action(&card_action("om_stream_a", None)).map(|b| b.block_id.as_str()),
        Some(block_a)
    );
    // An imported topic's old cards name the app's block.
    let app_block = card_action("", Some("block:3817AAD7-A128-471C-8BA9-D36FAF1EC2E3"));
    assert_eq!(store.find_binding_for_card_action(&app_block).map(|b| b.block_id.as_str()), Some(block_a));
    assert!(store.find_binding_for_card_action(&card_action("om_unrelated", Some("block:other"))).is_none());

    // Exited roots are kept, and cleared selectively.
    store.record_exited_root_message_ids(&["om_exit_1", "om_exit_2"]);
    assert!(store.is_exited_root_message_id("om_exit_1"));
    store.clear_exited_root_message_ids(&["om_exit_1"]);
    assert!(!store.is_exited_root_message_id("om_exit_1"));
    assert!(store.is_exited_root_message_id("om_exit_2"));

    // A binding change waits for the flush, and a fresh store reads it.
    binding_a.last_signature = "sig_a_updated".into();
    store.set_binding(binding_a.clone());
    assert!(store.has_pending_save());
    assert!(store.flush());
    assert!(!store.has_pending_save());

    let mut reloaded = TopicStore::open(&dir);
    assert_eq!(reloaded.load_source(), &LoadSource::TopicsFile);
    assert_eq!(reloaded.binding(block_a).map(|b| b.last_signature.as_str()), Some("sig_a_updated"));
    assert_eq!(reloaded.exited_root_message_ids(), ["om_exit_2".to_string()]);

    // Archive, then resume by conversation key; another live block's root is never taken.
    let current = reloaded.binding(block_a).cloned().unwrap();
    reloaded.archive_binding_for_resume(
        &current,
        SessionKeySources { explicit: Some("claude:session-alpha"), ..Default::default() },
        true,
        t(10),
    );
    reloaded.remove_binding(block_a);
    let restored = ResumeTarget {
        block_id: "block:restored",
        restored_from_block_id: Some(block_a),
        restored_agent_session_key: Some("claude:session-alpha"),
    };
    let other_live = "block:other-live";
    let mut conflict = binding_a.clone();
    conflict.block_id = other_live.into();
    reloaded.set_binding(conflict);
    let blocked = reloaded.take_resumable_binding(restored, Some("claude:session-alpha"), |b| b == other_live, |_| {});
    assert!(blocked.is_none(), "never steal a topic root another live block streams");

    reloaded.remove_binding(other_live);
    let resumed = reloaded.take_resumable_binding(restored, Some("claude:session-alpha"), |_| false, |_| {});
    assert_eq!(resumed.map(|b| b.root_message_id), Some("om_root_a".to_string()));
    assert!(reloaded.archived_by_session_key().get("claude:session-alpha").is_none());
    assert!(reloaded.archived_by_block_id().get(block_a).is_none());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn exited_roots_keep_the_newest_128() {
    let mut store = TopicStore::in_memory();
    let ids: Vec<String> = (0..130).map(|i| format!("om_{i}")).collect();
    store.record_exited_root_message_ids(&ids);
    store.record_exited_root_message_ids(&["", "om_129"]);
    assert_eq!(store.exited_root_message_ids().len(), MAX_EXITED_ROOT_MESSAGE_IDS);
    assert_eq!(store.exited_root_message_ids().first().map(String::as_str), Some("om_2"));
    assert!(!store.is_exited_root_message_id("om_1"));
}

// MARK: - Archives (FeishuBridgeTests: resume and restore revive the prior topic)

#[test]
fn an_archived_topic_is_idle_with_no_turn_in_progress() {
    let mut store = TopicStore::in_memory();
    let mut b = binding("block:1", "om_root_1", "om_card");
    b.activity_state = TopicActivityState::Working;
    b.pending_turn_prompt = Some("fix it".into());
    b.previous_turn_prompt_baseline = Some("x".into());
    b.pending_turn_sent_at = Some(t(1));
    b.pending_completion_notify_open_id = Some("ou".into());
    b.pending_completion_is_local_turn = Some(true);
    b.pending_turn_started_at = Some(t(1));
    b.has_observed_turn_working_or_output = Some(true);
    b.turn_launch_command = Some("claude".into());
    b.has_observed_foreground_agent = Some(true);
    b.launched_from_shell_at = Some(t(1));
    b.notify_open_id = Some("ou_keep".into());
    store.archive_binding_for_resume(&b, SessionKeySources { runtime: Some("claude:conv-1"), ..Default::default() }, true, t(50));
    let archived = &store.archived_by_session_key()["claude:conv-1"];
    assert_eq!(archived.activity_state, TopicActivityState::Idle);
    assert_eq!(archived.agent_session_key.as_deref(), Some("claude:conv-1"));
    assert_eq!(archived.last_updated_at, t(50));
    assert!(archived.pending_turn_prompt.is_none() && archived.previous_turn_prompt_baseline.is_none());
    assert!(archived.pending_turn_sent_at.is_none() && archived.pending_turn_started_at.is_none());
    assert!(archived.pending_completion_notify_open_id.is_none() && archived.pending_completion_is_local_turn.is_none());
    assert!(archived.has_observed_turn_working_or_output.is_none() && archived.turn_launch_command.is_none());
    assert!(archived.has_observed_foreground_agent.is_none() && archived.launched_from_shell_at.is_none());
    assert_eq!(archived.notify_open_id.as_deref(), Some("ou_keep"));
    assert_eq!(store.archived_by_block_id()["block:1"], *archived);
}

#[test]
fn the_conversation_key_comes_from_the_first_source_that_has_one() {
    let mut store = TopicStore::in_memory();
    let probes = Cell::new(0);
    let probe = || {
        probes.set(probes.get() + 1);
        Some("probed:key".to_string())
    };
    let mut b = binding("block:1", "om_root_1", "");
    b.agent_session_key = Some("own:key".into());

    // An explicit key wins even over the binding's own.
    store.archive_binding_for_resume(&b, SessionKeySources { explicit: Some("explicit:key"), runtime: Some("rt:key"), probe: Some(&probe) }, true, t(1));
    assert!(store.archived_by_session_key().contains_key("explicit:key"));
    // Then the binding's, then the runtime's.
    store.archive_binding_for_resume(&b, SessionKeySources { runtime: Some("rt:key"), probe: Some(&probe), ..Default::default() }, true, t(2));
    assert!(store.archived_by_session_key().contains_key("own:key"));
    b.agent_session_key = None;
    store.archive_binding_for_resume(&b, SessionKeySources { runtime: Some("rt:key"), probe: Some(&probe), ..Default::default() }, true, t(3));
    assert!(store.archived_by_session_key().contains_key("rt:key"));
    // Then the key of what was archived for the block before; the probe comes last.
    store.archive_binding_for_resume(&b, SessionKeySources { probe: Some(&probe), ..Default::default() }, true, t(4));
    assert_eq!(store.archived_by_block_id()["block:1"].agent_session_key.as_deref(), Some("rt:key"));
    assert_eq!(probes.get(), 0, "the probe is asked only when nothing else knows the key");
    let mut fresh = TopicStore::in_memory();
    fresh.archive_binding_for_resume(&b, SessionKeySources { probe: Some(&probe), ..Default::default() }, true, t(5));
    assert_eq!(probes.get(), 1);
    assert!(fresh.archived_by_session_key().contains_key("probed:key"));
    // A topic without a root is not archived.
    let mut rootless = TopicStore::in_memory();
    rootless.archive_binding_for_resume(&binding("block:2", "", ""), SessionKeySources::default(), true, t(6));
    assert!(rootless.archived_by_block_id().is_empty());
}

#[test]
fn archives_keep_the_newest_64_of_each_kind() {
    let mut store = TopicStore::in_memory();
    for i in 0..70 {
        let b = binding(&format!("block:{i}"), &format!("om_root_{i}"), "");
        store.archive_binding_for_resume(&b, SessionKeySources { explicit: Some(&format!("agent:{i}")), ..Default::default() }, true, t(i));
    }
    assert_eq!(store.archived_by_session_key().len(), MAX_ARCHIVED_BINDINGS);
    assert_eq!(store.archived_by_block_id().len(), MAX_ARCHIVED_BINDINGS);
    assert!(!store.archived_by_session_key().contains_key("agent:5"));
    assert!(store.archived_by_session_key().contains_key("agent:6"));
    assert!(store.archived_by_block_id().contains_key("block:69"));
}

#[test]
fn shutdown_archives_every_active_topic_and_saves() {
    let dir = temp_dir();
    let mut store = TopicStore::open(&dir);
    store.archive_all_active_bindings_for_shutdown(|_| None, |_| None, t(0));
    assert!(!dir.join(TOPICS_FILE).exists(), "nothing to archive, nothing saved");

    store.set_binding(binding("block:1", "om_root_1", ""));
    store.set_binding(binding("block:2", "om_root_2", ""));
    store.archive_all_active_bindings_for_shutdown(
        |block| (block == "block:1").then(|| "claude:one".to_string()),
        |block| (block == "block:2").then(|| "codex:two".to_string()),
        t(9),
    );
    assert!(!store.has_pending_save());
    let reloaded = TopicStore::open(&dir);
    assert_eq!(reloaded.archived_by_session_key()["claude:one"].root_message_id, "om_root_1");
    assert_eq!(reloaded.archived_by_session_key()["codex:two"].root_message_id, "om_root_2");
    assert_eq!(reloaded.archived_by_block_id().len(), 2);
    assert_eq!(reloaded.bindings().len(), 2, "the active bindings stay, as in the app");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn pruning_forgets_by_block_by_conversation_and_by_root() {
    let mut store = TopicStore::in_memory();
    let a = binding("block:a", "om_root_a", "");
    let b = binding("block:b", "om_root_b", "");
    store.archive_binding_for_resume(&a, SessionKeySources { explicit: Some("k:a"), ..Default::default() }, true, t(1));
    store.archive_binding_for_resume(&b, SessionKeySources { explicit: Some("k:b"), ..Default::default() }, true, t(2));
    store.prune_archived_bindings(None, Some("block:a"), None);
    assert!(store.archived_by_block_id().get("block:a").is_none());
    assert!(store.archived_by_session_key().contains_key("k:a"));
    store.prune_archived_bindings(Some("om_root_a"), None, None);
    assert!(!store.archived_by_session_key().contains_key("k:a"));
    store.prune_archived_bindings(None, None, Some("k:b"));
    assert!(!store.archived_by_session_key().contains_key("k:b"));
    assert!(store.archived_by_block_id().contains_key("block:b"));
}

#[test]
fn a_resumed_conversation_continues_in_its_topic_from_another_block() {
    // FeishuBridgeTests.testResumedAgentAndRestoredPaneRevivePriorFeishuTopicWithoutDuplicate.
    let mut store = TopicStore::in_memory();
    let mut first = binding("block:1", "om_root_1", "om_root_1");
    first.agent_session_key = Some("claude:conv-restore-1".into());
    store.set_binding(first.clone());
    // The agent exits: the topic is archived and unbound.
    store.archive_binding_for_resume(&first, SessionKeySources::default(), true, t(1));
    store.remove_binding("block:1");
    store.record_exited_root_message_ids(&["om_root_1"]);
    assert_eq!(store.archived_by_session_key()["claude:conv-restore-1"].root_message_id, "om_root_1");

    // Resumed in another block.
    let second = ResumeTarget { block_id: "block:2", ..Default::default() };
    let revived = store.take_resumable_binding(second, Some("claude:conv-restore-1"), |_| true, |_| {}).unwrap();
    assert_eq!(revived.root_message_id, "om_root_1");
    assert_eq!(revived.block_id, "block:1", "it comes back as stored; the caller moves it");
    assert!(store.archived_by_session_key().is_empty() && store.archived_by_block_id().is_empty());

    // A genuinely new conversation finds nothing.
    assert!(store.take_resumable_binding(second, Some("claude:conv-brand-new-2"), |_| true, |_| {}).is_none());
}

#[test]
fn a_restored_block_finds_its_topic_by_its_conversation_or_the_block_it_replaces() {
    let mut store = TopicStore::in_memory();
    let mut old = binding("block:old", "om_root_1", "");
    old.agent_session_key = Some("claude:conv".into());
    store.archive_binding_for_resume(&old, SessionKeySources::default(), true, t(1));

    // The restored key is used only when the probe found nothing or the same key.
    let restored = ResumeTarget { block_id: "block:new", restored_from_block_id: None, restored_agent_session_key: Some("claude:conv") };
    assert!(store.clone_for_test().take_resumable_binding(restored, Some("claude:other"), |_| false, |_| {}).is_none());
    assert!(store.clone_for_test().take_resumable_binding(restored, None, |_| false, |_| {}).is_some());

    // The block it replaces, when the saved conversation does not contradict the probed one.
    let by_block = ResumeTarget { block_id: "block:new", restored_from_block_id: Some("block:old"), restored_agent_session_key: None };
    assert!(store.clone_for_test().take_resumable_binding(by_block, Some("claude:other"), |_| false, |_| {}).is_none());
    let mut taken = store.clone_for_test();
    assert_eq!(
        taken.take_resumable_binding(by_block, None, |_| false, |_| {}).map(|b| b.root_message_id),
        Some("om_root_1".to_string())
    );
    assert!(taken.archived_by_block_id().is_empty() && taken.archived_by_session_key().is_empty());

    // An active binding the dead block left behind is taken too.
    let mut left = TopicStore::in_memory();
    left.set_binding(binding("block:old", "om_root_9", ""));
    let found = left.take_resumable_binding(by_block, None, |_| false, |_| {});
    assert_eq!(found.map(|b| b.root_message_id), Some("om_root_9".to_string()));
    assert!(left.binding("block:old").is_none(), "the dead block's binding is unbound");
    // ...but not while that block lives.
    let mut live = TopicStore::in_memory();
    live.set_binding(binding("block:old", "om_root_9", ""));
    assert!(live.take_resumable_binding(by_block, None, |b| b == "block:old", |_| {}).is_none());
}

#[test]
fn reviving_from_an_archive_unbinds_dead_blocks_sharing_the_root() {
    // FeishuBridgeTests.testReviveClearsStaleDeadBindingsAndProtectsLiveTopicFromStaleFinalize:
    // a quit archived the topic but its active binding of the dead block stayed.
    let mut store = TopicStore::in_memory();
    let mut dead = binding("block:dead", "om_root_1", "");
    dead.agent_session_key = Some("antigravity:conv-stale-guard".into());
    store.set_binding(dead.clone());
    store.archive_binding_for_resume(&dead, SessionKeySources::default(), true, t(1));

    let mut cleared = Vec::new();
    let target = ResumeTarget {
        block_id: "block:live",
        restored_from_block_id: Some("block:dead"),
        restored_agent_session_key: Some("antigravity:conv-stale-guard"),
    };
    let revived = store
        .take_resumable_binding(target, Some("antigravity:conv-stale-guard"), |b| b == "block:live", |b| cleared.push(b.to_string()))
        .unwrap();
    assert_eq!(revived.root_message_id, "om_root_1");
    assert_eq!(cleared, vec!["block:dead".to_string()]);
    assert!(store.binding("block:dead").is_none());
}

#[test]
fn a_dead_blocks_binding_of_the_same_conversation_is_resumed_when_nothing_was_archived() {
    let mut store = TopicStore::in_memory();
    let mut stale = binding("block:dead", "om_root_5", "");
    stale.agent_session_key = Some("codex:c".into());
    store.set_binding(stale);
    let mut cleared = Vec::new();
    let target = ResumeTarget { block_id: "block:new", ..Default::default() };
    let found = store.take_resumable_binding(target, Some("codex:c"), |_| false, |b| cleared.push(b.to_string()));
    assert_eq!(found.map(|b| b.block_id), Some("block:dead".to_string()));
    assert_eq!(cleared, vec!["block:dead".to_string()]);
    assert!(store.bindings().is_empty());
}

impl TopicStore {
    fn clone_for_test(&self) -> TopicStore {
        TopicStore { path: None, state: self.state.clone(), dirty: false, load_source: LoadSource::Empty, saver: None }
    }
}

// MARK: - FeishuBridgeFlatGroupTests (store level)

#[test]
fn a_group_binding_is_saved_and_follows_a_restored_block() {
    // testMessageBeforeTheFirstTickFindsTheRestoredTab
    let dir = temp_dir();
    let mut store = TopicStore::open(&dir);
    store.set_group_binding("oc_group", "Team", "block:previous-run", t(42));
    store.update_group_binding("oc_group", |g| {
        g.observed_session_name = Some("Work · Tab".into());
        g.expected_chat_name = Some("Team".into());
        g.auto_rename_stopped = Some(true);
        g.pane_id = Some("11111111-1111-4111-8111-111111111111".into());
    });
    assert_eq!(store.migrate_group_binding("block:PREVIOUS-RUN", "block:restored").as_deref(), Some("oc_group"));
    assert_eq!(store.group_binding_for_block("block:restored").map(|g| g.chat_id.as_str()), Some("oc_group"));
    let reloaded = TopicStore::open(&dir);
    let kept = reloaded.group_binding_for_chat(" oc_group ").expect("reloaded binding");
    assert_eq!(kept.block_id, "block:restored");
    assert_eq!(kept.bound_at, t(42));
    assert_eq!(kept.observed_session_name.as_deref(), Some("Work · Tab"));
    assert_eq!(kept.expected_chat_name.as_deref(), Some("Team"));
    assert_eq!(kept.auto_rename_stopped, Some(true));
    assert_eq!(kept.pane_id.as_deref(), Some("11111111-1111-4111-8111-111111111111"));

    // A block that already has a group keeps it.
    store.set_group_binding("oc_other", "Other", "block:busy", t(0));
    assert_eq!(store.migrate_group_binding("block:restored", "block:busy"), None);
    assert_eq!(store.group_binding_for_chat("oc_group").map(|g| g.block_id.as_str()), Some("block:restored"));
    assert_eq!(store.group_binding_for_chat("oc_other").map(|g| g.block_id.as_str()), Some("block:busy"));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn binding_a_group_replaces_the_groups_block_and_the_blocks_group() {
    let mut store = TopicStore::in_memory();
    assert!(store.set_group_binding("  ", "x", "block:1", t(0)).is_empty());
    assert!(store.group_bindings().is_empty());
    store.set_group_binding(" oc_a ", "  ", "block:1", t(0));
    assert_eq!(store.group_binding_for_chat("oc_a").map(|g| g.chat_name.as_str()), Some("oc_a"), "no name: the chat id");
    store.update_group_binding("oc_a", |g| {
        g.observed_session_name = Some("tmp".into());
        g.expected_chat_name = Some("Team".into());
    });

    // Rebinding the same block keeps its bound time and renaming history, and an empty name the old name.
    store.update_group_binding("oc_a", |g| g.chat_name = "Team".into());
    let displaced = store.set_group_binding("oc_a", "", "block:1", t(100));
    assert!(displaced.is_empty());
    let same = store.group_binding_for_chat("oc_a").unwrap();
    assert_eq!((same.bound_at, same.chat_name.as_str()), (t(0), "Team"));
    assert_eq!(same.observed_session_name.as_deref(), Some("tmp"));

    // Another block: the old binding is displaced and the new one starts over.
    let displaced = store.set_group_binding("oc_a", "Team 2", "block:2", t(200));
    assert_eq!(displaced.iter().map(|g| g.block_id.as_str()).collect::<Vec<_>>(), vec!["block:1"]);
    let moved = store.group_binding_for_chat("oc_a").unwrap();
    assert_eq!((moved.bound_at, moved.observed_session_name.clone()), (t(200), None));

    // A block in another group leaves its old group.
    let displaced = store.set_group_binding("oc_b", "B", "block:2", t(300));
    assert_eq!(displaced.iter().map(|g| g.chat_id.as_str()).collect::<Vec<_>>(), vec!["oc_a"]);
    assert!(store.group_binding_for_chat("oc_a").is_none());
    assert_eq!(store.remove_group_binding(" oc_b ").map(|g| g.block_id), Some("block:2".to_string()));
    assert!(store.group_bindings().is_empty());
}

/// A closed tab's group binding, detached and waiting for conversation `claude:s1`.
fn detach_closed_tab(store: &mut TopicStore, chat: &str, block: &str, at: DateTime<Utc>) {
    store.set_group_binding(chat, "Team", block, t(10));
    store.update_group_binding(chat, |g| {
        g.observed_session_name = Some("Work · Tab".into());
        g.auto_rename_stopped = Some(true);
        g.agent_session_key = Some("claude:s1".into());
    });
    let removed = store.remove_group_binding(chat).unwrap();
    store.detach_group_binding(removed, "claude:s1", at);
}

#[test]
fn a_detached_group_binding_is_saved_and_taken_once_by_the_tab_resuming_its_conversation() {
    let dir = temp_dir();
    let mut store = TopicStore::open(&dir);
    detach_closed_tab(&mut store, "oc_group", "block:closed", t(100));
    let never_alive = |_: &str| false;

    // Kept across a restart.
    let mut store = TopicStore::open(&dir);
    let kept = store.detached_group_bindings().get("oc_group").expect("reloaded record");
    assert_eq!((kept.binding.block_id.as_str(), kept.detached_at, kept.session_key()), ("block:closed", t(100), Some("claude:s1")));

    // Another conversation, or a block that already has a group, takes nothing.
    assert_eq!(store.take_detached_group_binding("claude:other", "block:new", t(200), &never_alive), None);
    store.set_group_binding("oc_busy", "Busy", "block:busy", t(0));
    assert_eq!(store.take_detached_group_binding("claude:s1", "block:busy", t(200), &never_alive), None);
    // The old block alive: never moved.
    assert_eq!(store.take_detached_group_binding("claude:s1", "block:new", t(200), &|b| b == "block:closed"), None);

    let moved = store.take_detached_group_binding("claude:s1", "block:new", t(200), &never_alive).expect("followed");
    assert_eq!(moved.block_id, "block:new");
    assert_eq!(moved.bound_at, t(10), "the bound time is kept");
    assert_eq!(moved.observed_session_name.as_deref(), Some("Work · Tab"));
    assert_eq!(moved.auto_rename_stopped, Some(true));
    assert_eq!(moved.agent_session_key.as_deref(), Some("claude:s1"));
    assert_eq!(store.group_binding_for_block("block:new").map(|g| g.chat_id.as_str()), Some("oc_group"));
    assert!(!store.has_detached_group_bindings());
    // Taken once: a second tab resuming the conversation gets nothing.
    assert_eq!(store.take_detached_group_binding("claude:s1", "block:second", t(201), &never_alive), None);

    let reloaded = TopicStore::open(&dir);
    assert_eq!(reloaded.group_binding_for_chat("oc_group").map(|g| g.block_id.as_str()), Some("block:new"));
    assert!(reloaded.detached_group_bindings().is_empty());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_detached_group_binding_expires_after_a_day_and_is_void_once_the_group_is_bound_or_unbound() {
    let mut store = TopicStore::in_memory();
    let never_alive = |_: &str| false;
    detach_closed_tab(&mut store, "oc_group", "block:closed", t(0));
    let day = DETACHED_GROUP_BINDING_TTL_SECS;
    assert_eq!(store.take_detached_group_binding("claude:s1", "block:new", t(day), &never_alive), None, "expired");
    store.prune_detached_group_bindings(t(day - 1));
    assert!(store.has_detached_group_bindings(), "kept until it expires");
    store.prune_detached_group_bindings(t(day));
    assert!(!store.has_detached_group_bindings(), "pruned once expired");

    // Binding the group to any tab (or moving a binding to it) voids the record.
    detach_closed_tab(&mut store, "oc_group", "block:closed", t(0));
    store.set_group_binding("oc_group", "Team", "block:other", t(5));
    assert!(!store.has_detached_group_bindings());
    store.remove_group_binding("oc_group");
    assert_eq!(store.take_detached_group_binding("claude:s1", "block:new", t(10), &never_alive), None);

    // An explicit unbind clears it.
    detach_closed_tab(&mut store, "oc_group", "block:closed", t(0));
    assert!(store.clear_detached_group_binding(" oc_group ").is_some());
    assert_eq!(store.take_detached_group_binding("claude:s1", "block:new", t(10), &never_alive), None);

    // No conversation: nothing to wait for. A group bound meanwhile is never detached.
    store.detach_group_binding(GroupBinding { agent_session_key: None, ..store_group("oc_x", "block:x") }, "  ", t(0));
    assert!(!store.has_detached_group_bindings());
    store.set_group_binding("oc_bound", "B", "block:b", t(0));
    store.detach_group_binding(store_group("oc_bound", "block:gone"), "claude:s2", t(0));
    assert!(!store.has_detached_group_bindings());
}

#[test]
fn detached_group_bindings_keep_the_newest_64_and_old_files_load_without_them() {
    let mut store = TopicStore::in_memory();
    for i in 0..(MAX_DETACHED_GROUP_BINDINGS as i64 + 6) {
        store.detach_group_binding(store_group(&format!("oc_{i:03}"), &format!("block:{i}")), "claude:s1", t(i));
    }
    let kept = store.detached_group_bindings();
    assert_eq!(kept.len(), MAX_DETACHED_GROUP_BINDINGS);
    assert!(!kept.contains_key("oc_005") && kept.contains_key("oc_006"), "the oldest go first");
    // With several groups waiting for one conversation, the most recently detached moves.
    let moved = store.take_detached_group_binding("claude:s1", "block:new", t(1000), &|_| false).unwrap();
    assert_eq!(moved.chat_id, "oc_069");

    // A file from before detached records (and before `agentSessionKey`) loads as it is.
    let dir = temp_dir();
    std::fs::create_dir_all(&dir).unwrap();
    let old = json!({
        "format": "fugue-feishu-topics-v1",
        "groupBindings": { "oc_old": { "chatID": "oc_old", "chatName": "Old", "blockID": "block:old", "boundAt": "2026-12-20T08:00:00Z" } }
    });
    std::fs::write(dir.join(TOPICS_FILE), old.to_string()).unwrap();
    let mut store = TopicStore::open(&dir);
    assert_eq!(store.load_source(), &LoadSource::TopicsFile);
    assert_eq!(store.group_binding_for_chat("oc_old").and_then(|g| g.agent_session_key.clone()), None);
    assert!(!store.has_detached_group_bindings());
    // Saved without empty keys, so an older server reads the file as before.
    store.update_group_binding("oc_old", |g| g.chat_name = "Old 2".into());
    let saved: serde_json::Value = serde_json::from_slice(&std::fs::read(dir.join(TOPICS_FILE)).unwrap()).unwrap();
    assert!(saved.get("detachedGroupBindings").is_none());
    assert!(saved["groupBindings"]["oc_old"].get("agentSessionKey").is_none());
    let _ = std::fs::remove_dir_all(&dir);
}

fn store_group(chat: &str, block: &str) -> GroupBinding {
    GroupBinding {
        chat_id: chat.into(),
        chat_name: chat.into(),
        block_id: block.into(),
        bound_at: t(0),
        observed_session_name: None,
        expected_chat_name: None,
        auto_rename_stopped: None,
        pane_id: None,
        agent_session_key: Some("claude:s1".into()),
        agent_own_setup: None,
        agent_command_id: None,
    }
}

#[test]
fn a_groups_primary_bot_choice_is_kept_until_it_returns_to_the_policy() {
    // testOtherBotsMakeTheBotWaitUnlessItIsThePrimaryBot (store level)
    let dir = temp_dir();
    let mut store = TopicStore::open(&dir);
    assert_eq!(store.primary_bot_override("oc_g"), None);
    store.set_primary_bot_override(Some(true), " oc_g ");
    assert_eq!(TopicStore::open(&dir).primary_bot_override("oc_g"), Some(true));
    store.set_primary_bot_override(Some(false), "oc_g");
    assert_eq!(store.primary_bot_override("oc_g"), Some(false));
    store.set_primary_bot_override(None, "oc_g");
    assert_eq!(TopicStore::open(&dir).primary_bot_override("oc_g"), None);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn recorded_roots_keep_their_layout_and_chat() {
    // testRevivedBindingsResumeOnlyWhereTheyBelong and testBindingRepublishesAThreadedGroupTopicAsFlat
    let mut b = binding("block:x", "om_group_flat", "om_group_flat");
    b.record_root_thread("om_dm", None, Some("p2p"), SessionLayout::Topic);
    b.record_root_thread("om_group_flat", Some("oc_g"), Some("group"), SessionLayout::Flat);
    b.record_root_thread("om_other_topic", Some("oc_other"), Some("group"), SessionLayout::Topic);
    b.record_root_thread("om_untyped", Some(""), None, SessionLayout::Topic);
    b.record_root_thread("", Some("oc_x"), None, SessionLayout::Flat);
    assert_eq!(b.active_layout(), SessionLayout::Flat);
    assert_eq!(b.layout_for_root("om_dm"), SessionLayout::Topic);
    assert_eq!(b.layout_for_root("om_never_recorded"), SessionLayout::Topic);
    assert_eq!(b.chat_id_for_root("om_group_flat"), Some("oc_g"));
    assert_eq!(b.chat_id_for_root("om_dm"), None);
    assert_eq!(b.chat_type_for_root("om_untyped"), Some("p2p"));
    assert_eq!(b.chat_type_for_root("om_other_topic"), Some("group"));
    assert_eq!(b.historical_card_ids.as_ref().unwrap(), &["om_dm", "om_group_flat", "om_other_topic", "om_untyped"]);
    assert!(b.is_known_root_message_id("om_other_topic"));
    assert!(b.matches_message_id("om_untyped"));
    assert_eq!(
        b.all_root_message_ids(),
        vec!["om_group_flat", "om_dm", "om_other_topic", "om_untyped"]
    );
}

#[test]
fn the_current_roots_chat_falls_back_to_the_bindings_chat() {
    let mut b = binding("block:x", "om_root", "om_card");
    b.chat_id = Some("oc_b".into());
    b.chat_type = Some("group".into());
    assert_eq!(b.chat_id_for_root("om_root"), Some("oc_b"));
    assert_eq!(b.chat_type_for_root("om_root"), Some("group"));
    assert_eq!(b.chat_id_for_root("om_card"), None);
    b.chat_id = Some(String::new());
    assert_eq!(b.chat_id_for_root("om_root"), None, "an empty chat is none");
}

#[test]
fn message_ids_of_a_topic_are_its_roots_cards_and_earlier_cards() {
    let mut b = binding("block:x", "om_root", " om_card ");
    b.historical_card_ids = Some(vec!["om_first".into(), "om_root".into(), " ".into(), "om_old".into()]);
    assert_eq!(b.routable_message_ids(), vec!["om_root", "om_card", "om_first", "om_old"]);
    assert!(b.matches_message_id("om_old") && b.matches_message_id("om_root"));
    assert!(!b.matches_message_id("") && !b.matches_message_id("om_card"), "matching does not trim, as in the app");
    assert!(b.is_known_root_message_id("om_first"), "the first card ever kept is a root");
    assert!(!b.is_known_root_message_id("om_old"));
    assert!(!b.is_known_root_message_id(""));
}

#[test]
fn a_topic_keeps_its_newest_256_earlier_cards() {
    let mut b = binding("block:x", "om_root", "");
    for i in 0..260 {
        b.append_historical_card_id(&format!("om_{i}"));
    }
    b.append_historical_card_id("om_259");
    b.append_historical_card_id("");
    let ids = b.historical_card_ids.as_ref().unwrap();
    assert_eq!(ids.len(), 256);
    assert_eq!(ids.first().map(String::as_str), Some("om_4"));
}

#[test]
fn a_scheduled_topic_has_a_task_id_that_is_not_blank() {
    let mut b = binding("block:x", "om_root", "");
    assert!(!b.is_scheduled_task_topic());
    b.scheduled_task_id = Some("  ".into());
    assert!(!b.is_scheduled_task_topic());
    b.scheduled_task_id = Some("task-1".into());
    assert!(b.is_scheduled_task_topic());
}

#[tokio::test(start_paused = true)]
async fn block_waits_give_up_or_stop_when_cancelled_and_name_the_holder() {
    // testPaneWaitsGiveUpOrStopWhenCancelledAndNameTheHolder
    let locks = Arc::new(BlockLocks::new());
    let block = "block:p";
    locks.lock(block, "a stuck sync");
    assert!(locks.describe_holder(block).contains("a stuck sync"));

    let gave_up = locks.wait_for_idle_and_lock(block, "a message", Some(Duration::from_millis(100))).await;
    assert!(!gave_up);
    assert!(locks.describe_holder(block).contains("a stuck sync"), "the holder keeps the block");

    // The quit cancels its wait at the deadline; the wait ends without the block.
    let waiter = {
        let locks = locks.clone();
        tokio::spawn(async move { locks.wait_for_idle_and_lock(block, "quit", None).await })
    };
    tokio::time::sleep(Duration::from_millis(50)).await;
    waiter.abort();
    assert!(waiter.await.unwrap_err().is_cancelled());

    locks.unlock(block);
    assert!(!locks.is_locked(block));
    let took = locks.wait_for_idle_and_lock(block, "a message", Some(Duration::from_millis(100))).await;
    assert!(took);
    assert!(locks.describe_holder(block).contains("a message"));
    locks.unlock(block);
    assert_eq!(locks.describe_holder(block), "held, holder unknown");
}

#[tokio::test]
async fn a_waiter_takes_the_block_as_soon_as_it_is_released() {
    let locks = Arc::new(BlockLocks::new());
    locks.lock("block:p", "sync");
    let waiter = {
        let locks = locks.clone();
        tokio::spawn(async move { locks.wait_for_idle_and_lock("block:p", "inbound", Some(Duration::from_secs(30))).await })
    };
    tokio::time::sleep(Duration::from_millis(20)).await;
    let started = std::time::Instant::now();
    locks.unlock("block:p");
    assert!(waiter.await.unwrap());
    assert!(started.elapsed() < Duration::from_secs(5));
    assert!(locks.describe_holder("block:p").starts_with("held by inbound for "));
    // Other blocks are independent.
    assert!(locks.wait_for_idle_and_lock("block:q", "other", Some(Duration::ZERO)).await);
    locks.clear();
    assert!(!locks.is_locked("block:p") && !locks.is_locked("block:q"));
}

#[tokio::test(start_paused = true)]
async fn dropping_a_guard_wakes_waiters_and_only_releases_its_own_block() {
    let locks = BlockLocks::new();
    let old = locks.try_acquire("block:p", "sync").unwrap();
    locks.clear();
    let current = locks.try_acquire("block:p", "sync").unwrap();
    let other = locks.try_acquire("block:q", "sync").unwrap();
    drop(old);
    assert!(locks.try_acquire("block:p", "sync").is_none());

    let waiting = locks.acquire("block:p", "prompt", Duration::from_secs(30));
    tokio::pin!(waiting);
    assert!(futures_util::poll!(&mut waiting).is_pending());
    drop(current);
    let guard = futures_util::poll!(&mut waiting).map(Option::unwrap);
    assert!(guard.is_ready());
    assert!(locks.describe_holder("block:p").contains("prompt"));
    drop(guard);
    assert!(!locks.is_locked("block:p"));
    assert!(locks.is_locked("block:q"));
    drop(other);
}

#[test]
fn only_one_of_those_who_try_takes_a_free_block() {
    let locks = BlockLocks::new();
    for round in 0..200 {
        let block = format!("block:{round}");
        let start = std::sync::Barrier::new(4);
        let took: Vec<bool> = std::thread::scope(|threads| {
            let tries: Vec<_> = (0..4).map(|n| threads.spawn({
                let (locks, block, start) = (&locks, &block, &start);
                move || {
                    start.wait();
                    locks.try_lock(block, &format!("try {n}"))
                }
            })).collect();
            tries.into_iter().map(|t| t.join().unwrap()).collect()
        });
        assert_eq!(took.iter().filter(|took| **took).count(), 1);
        let winner = took.iter().position(|took| *took).unwrap();
        assert!(locks.describe_holder(&block).contains(&format!("try {winner}")), "the others leave it to the one that has it");
        locks.unlock(&block);
        assert!(locks.try_lock(&block, "later"));
    }
}

// MARK: - FeishuCardFooterTests and the segment signature

#[test]
fn the_segment_signature_keeps_nine_fields_and_parses_the_pending_prompt_cleanly() {
    let base = SegmentSignatureInput {
        agent_name: "Claude",
        tab_title: "Repo",
        display_path: "~/repo",
        activity_state: TopicActivityState::Idle,
        terminal_text: "Done.",
        segment_index: 1,
        is_sealed: false,
        pending_prompt: Some("fix bug"),
        mention_open_id: Some("ou_123"),
        footer: None,
        cursor_question_signature: None,
    };
    let no_footer = segment_payload_signature(&base);
    let with_footer = segment_payload_signature(&SegmentSignatureInput { footer: Some("claude-sonnet-4-6 · ctx 23% · ⏱ 4.2s"), ..base.clone() });
    assert_ne!(no_footer, with_footer);
    assert_eq!(no_footer.split('\u{1F}').count(), 9);
    assert_eq!(with_footer.split('\u{1F}').count(), 9);
    assert_eq!(no_footer, "Claude\u{1F}Repo\u{1F}~/repo\u{1F}idle\u{1F}1\u{1F}0\u{1F}fix bug\u{1F}ou_123\u{1F}Done.");

    let parsed = parse_segment_payload_signature(&with_footer).unwrap();
    assert_eq!(parsed.segment_index, 1);
    assert_eq!(parsed.pending_prompt.as_deref(), Some("fix bug"));
    assert_eq!(parsed.mention_open_id.as_deref(), Some("ou_123"));
    assert_eq!(parsed.footer.as_deref(), Some("claude-sonnet-4-6 · ctx 23% · ⏱ 4.2s"), "read back for a sealed card");
    assert_eq!(parsed.terminal_text, "Done.");
    assert_eq!(parse_segment_payload_signature(&no_footer).unwrap().footer, None);
}

#[test]
fn the_cursor_question_takes_its_own_slot_after_an_empty_footer() {
    let input = SegmentSignatureInput {
        agent_name: "A",
        terminal_text: "a\u{1F}b",
        segment_index: 3,
        is_sealed: true,
        cursor_question_signature: Some("q1"),
        ..Default::default()
    };
    let sig = segment_payload_signature(&input);
    assert_eq!(sig, "A\u{1F}\u{1F}\u{1F}idle\u{1F}3\u{1F}1\u{1F}\u{1F}\u{1E}\u{1E}cq:q1\u{1F}a\u{1F}b");
    let parsed = parse_segment_payload_signature(&sig).unwrap();
    assert_eq!((parsed.segment_index, parsed.pending_prompt, parsed.mention_open_id), (3, None, None));
    assert_eq!(parsed.footer, None, "the question's slot is no footer");
    assert_eq!(parsed.terminal_text, "a\u{1F}b", "the terminal text keeps its separators");
}

#[test]
fn older_and_unknown_signatures_parse_as_the_app_parsed_them() {
    let eight = "A\u{1F}T\u{1F}P\u{1F}done\u{1F}x\u{1F}0\u{1F}\u{1F}text";
    let parsed = parse_segment_payload_signature(eight).unwrap();
    assert_eq!((parsed.segment_index, parsed.pending_prompt, parsed.mention_open_id), (1, None, None));
    assert_eq!(parsed.terminal_text, "text");
    assert_eq!(parse_segment_payload_signature("A\u{1F}-4\u{1F}x\u{1F}y\u{1F}-4\u{1F}0\u{1F}p\u{1F}t").unwrap().segment_index, 1);
    assert!(parse_segment_payload_signature("").is_none());
    assert!(parse_segment_payload_signature(&compact_payload_hash("x")).is_none());
    assert!(parse_segment_payload_signature("a\u{1F}b").is_none());
}

#[test]
fn the_tail_state_keeps_a_hash_and_recovers_from_the_exit_cache_or_the_raw_signature() {
    let hash = compact_payload_hash("abc");
    assert_eq!(hash, "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    assert_eq!(hash.len(), 71);

    let mut b = binding("block:x", "om_root", "");
    // A raw signature from before the hashes: parsed.
    b.last_signature = "A\u{1F}T\u{1F}P\u{1F}idle\u{1F}2\u{1F}0\u{1F}go\u{1F}ou_1\u{1F}screen".into();
    let recovered = b.recover_persisted_tail(None).unwrap();
    assert_eq!((recovered.segment_index, recovered.terminal_text.as_str()), (2, "screen"));

    b.apply_tail_state("raw payload", 0, Some("go"), None);
    assert_eq!(b.last_signature, compact_payload_hash("raw payload"));
    assert_eq!(b.last_segment_index, Some(1));
    b.apply_tail_state(&hash, 4, None, Some("ou_2"));
    assert_eq!(b.last_signature, hash);
    let from_cache = b.recover_persisted_tail(Some("cached text")).unwrap();
    assert_eq!(from_cache.segment_index, 4);
    assert_eq!(from_cache.mention_open_id.as_deref(), Some("ou_2"));
    assert_eq!(from_cache.terminal_text, "cached text");
    assert_eq!(b.recover_persisted_tail(None).unwrap().terminal_text, "");

    assert!(binding("block:y", "om", "").recover_persisted_tail(None).is_none());
}

// MARK: - JSON: the app's, the server's old file, this store's file

fn app_binding_json(pane: &str, root: &str) -> Value {
    json!({
        "paneID": pane,
        "blockID": format!("block:{}", pane.to_lowercase()),
        "rootMessageID": root,
        "streamingMessageID": "om_legacy_seg",
        "workspaceName": "LegacyWS",
        "tabTitle": "Claude",
        "agentName": "Claude Code",
        "displayPath": "/tmp",
        "activityState": "idle",
        "lastSignature": "",
        "lastUpdatedAt": 0,
        "chatID": "oc_legacy_group",
        "chatType": "group"
    })
}

#[test]
fn an_app_binding_without_scheduled_fields_decodes() {
    // FeishuScheduleRoutingTests.testLegacyFeishuTopicBindingJSONDecodesWithoutScheduledFields
    let pane = "3817AAD7-A128-471C-8BA9-D36FAF1EC2E3";
    let decoded: TopicBinding = serde_json::from_value(app_binding_json(pane, "om_legacy_root")).unwrap();
    assert_eq!(decoded.pane_id.as_deref(), Some(pane));
    assert_eq!(decoded.root_message_id, "om_legacy_root");
    assert!(decoded.scheduled_task_id.is_none());
    assert!(decoded.custom_topic_title.is_none());
    assert!(!decoded.is_scheduled_task_topic());
    assert_eq!(decoded.last_updated_at, Utc.with_ymd_and_hms(2001, 1, 1, 0, 0, 0).unwrap(), "seconds since 2001");
    assert!(decoded.active, "an app topic is active");
}

#[test]
fn every_app_field_decodes_and_survives_a_save() {
    let value = json!({
        "paneID": "P", "blockID": "block:p", "rootMessageID": "om_r", "streamingMessageID": "om_s",
        "workspaceName": "w", "tabTitle": "t", "agentName": "a", "displayPath": "/d",
        "activityState": "blocked", "lastSignature": "sig", "lastUpdatedAt": 1000.5,
        "viewOptions": {"viewportExpanded": true, "viewportFullHeight": true, "viewportScrollOffset": 3, "showKeypad": true},
        "pendingTurnPrompt": "p", "previousTurnPromptBaseline": "b", "pendingTurnSentAt": 10,
        "historicalCardIDs": ["om_h"], "chatID": "oc", "chatType": "group", "turnLaunchCommand": "claude",
        "notifyOpenID": "ou_n", "pendingCompletionNotifyOpenID": "ou_p", "pendingCompletionIsLocalTurn": true,
        "pendingTurnStartedAt": 11, "hasObservedTurnWorkingOrOutput": false,
        "rootChatsByMessageID": {"om_r": "oc"}, "rootChatTypesByMessageID": {"om_r": "group"},
        "hasObservedForegroundAgent": true, "launchedFromShellAt": 12, "autoAssignedPaneLabel": "L",
        "lastSegmentIndex": 7, "lastPendingPrompt": "lp", "lastMentionOpenID": "ou_m",
        "agentSessionKey": "claude:s", "rootLayoutsByMessageID": {"om_r": "flat"},
        "scheduledTaskID": "task", "customTopicTitle": "Title"
    });
    let decoded: TopicBinding = serde_json::from_value(value).unwrap();
    assert_eq!(decoded.view_options, Some(ViewportOptions { viewport_expanded: Some(true), viewport_full_height: true, viewport_scroll_offset: 3, show_keypad: true }));
    assert_eq!(decoded.activity_state, TopicActivityState::Blocked);
    assert_eq!(decoded.last_updated_at, Utc.with_ymd_and_hms(2001, 1, 1, 0, 16, 40).unwrap() + ChronoDuration::milliseconds(500));
    assert_eq!(decoded.last_segment_index, Some(7));
    assert_eq!(decoded.active_layout(), SessionLayout::Flat);
    assert!(decoded.is_scheduled_task_topic());
    let saved = serde_json::to_value(&decoded).unwrap();
    assert_eq!(saved["lastUpdatedAt"], json!("2001-01-01T00:16:40.500Z"));
    let again: TopicBinding = serde_json::from_value(saved).unwrap();
    assert_eq!(again, decoded);
}

fn legacy_server_binding() -> LegacyServerBinding {
    LegacyServerBinding {
        binding_id: "b1".into(),
        block_id: "block:srv".into(),
        session_id: "session:1".into(),
        chat_id: "oc_c".into(),
        root_message_id: "om_root".into(),
        card_message_id: Some("om_card".into()),
        title: "Claude".into(),
        active: false,
        last_signature: "Working|1:working|3|4|true|false|".into(),
        last_activity: "Working".into(),
        last_activity_key: "1:working".into(),
        notified_activity_key: "0:done".into(),
        view_options: Some(CardViewOptions { show_thinking: true, show_tools: false }),
        scheduled_task_id: Some("task-9".into()),
    }
}

#[test]
fn the_servers_old_binding_converts_both_ways_without_loss() {
    let legacy = legacy_server_binding();
    let topic = TopicBinding::from_legacy_server_binding(legacy.clone(), t(0));
    assert_eq!(topic.to_legacy_server_binding(), legacy);
    let through_json: TopicBinding = serde_json::from_value(serde_json::to_value(&topic).unwrap()).unwrap();
    assert_eq!(through_json.to_legacy_server_binding(), legacy);
    let dto = topic.to_dto();
    assert_eq!((dto.title.as_str(), dto.card_message_id.as_deref(), dto.active), ("Claude", Some("om_card"), false));

    let sparse = LegacyServerBinding { card_message_id: None, chat_id: String::new(), view_options: None, scheduled_task_id: None, ..legacy };
    let topic = TopicBinding::from_legacy_server_binding(sparse.clone(), t(0));
    assert_eq!(topic.to_legacy_server_binding(), sparse);
    // The old file's own JSON reads (it had no `scheduled_task_id` at first).
    let raw = json!([{ "binding_id": "b", "block_id": "block:k", "session_id": "s", "chat_id": "c",
        "root_message_id": "r", "card_message_id": null, "title": "t", "active": true }]);
    let list: Vec<LegacyServerBinding> = serde_json::from_value(raw).unwrap();
    assert_eq!(list[0].last_signature, "");
}

#[test]
fn the_servers_old_bindings_file_is_read_once() {
    let dir = temp_dir();
    std::fs::create_dir_all(&dir).unwrap();
    let legacy = legacy_server_binding();
    std::fs::write(dir.join(LEGACY_BINDINGS_FILE), serde_json::to_vec(&vec![legacy.clone()]).unwrap()).unwrap();

    let store = TopicStore::open(&dir);
    assert_eq!(store.load_source(), &LoadSource::LegacyServerBindings(1));
    assert_eq!(store.binding("block:srv").map(TopicBinding::to_legacy_server_binding), Some(legacy));
    assert!(dir.join(TOPICS_FILE).exists(), "saved at once");
    assert!(dir.join(LEGACY_BINDINGS_FILE).exists(), "the old file is left in place");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(dir.join(TOPICS_FILE)).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }

    // Later changes to the old file are not read again.
    std::fs::write(dir.join(LEGACY_BINDINGS_FILE), b"[]").unwrap();
    let reopened = TopicStore::open(&dir);
    assert_eq!(reopened.load_source(), &LoadSource::TopicsFile);
    assert!(reopened.binding("block:srv").is_some());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn an_unreadable_topics_file_is_set_aside_not_overwritten() {
    let dir = temp_dir();
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join(TOPICS_FILE), b"{ not json").unwrap();
    std::fs::write(dir.join(LEGACY_BINDINGS_FILE), serde_json::to_vec(&vec![legacy_server_binding()]).unwrap()).unwrap();
    let store = TopicStore::open(&dir);
    assert_eq!(store.load_source(), &LoadSource::UnreadableSetAside);
    assert!(store.bindings().is_empty(), "the old server file is not read over a newer unreadable one");
    let aside = std::fs::read_dir(&dir)
        .unwrap()
        .filter_map(|e| e.ok())
        .any(|e| e.file_name().to_string_lossy().starts_with("feishu-topics.json.unreadable-"));
    assert!(aside);
    let _ = std::fs::remove_dir_all(&dir);
}

// MARK: - Import from the app

const PANE_A: &str = "3817AAD7-A128-471C-8BA9-D36FAF1EC2E3";
const PANE_B: &str = "18A73DD7-66C5-4FB3-8620-6715D1154955";
const PANE_GONE: &str = "F1337CCE-1AC3-481C-BBEB-29C5CC2DDE61";

fn map_pane(pane: &str) -> Option<String> {
    match pane {
        PANE_A => Some("block:srv-a".into()),
        PANE_B => Some("block:srv-b".into()),
        _ => None,
    }
}

fn app_defaults() -> AppTopicDefaults {
    let mut archived_by_key = app_binding_json(PANE_GONE, "om_archived_gone");
    archived_by_key["agentSessionKey"] = json!("claude:gone");
    AppTopicDefaults {
        // `[UUID: FeishuTopicBinding]`: alternating keys and values.
        topic_bindings: json!([
            PANE_A, app_binding_json(PANE_A, "om_root_a"),
            PANE_GONE, app_binding_json(PANE_GONE, "om_root_gone"),
            PANE_B, {"not": "a binding"}
        ]),
        archived_by_session_key: json!({ "claude:gone": archived_by_key, "claude:b": app_binding_json(PANE_B, "om_archived_b") }),
        archived_by_pane_id: json!([PANE_B, app_binding_json(PANE_B, "om_archived_b"), PANE_GONE, app_binding_json(PANE_GONE, "om_x")]),
        exited_root_message_ids: json!(["om_exit_1", "om_exit_2"]),
        group_bindings: json!({
            "oc_g": {"chatID": "oc_g", "chatName": "Team", "paneID": PANE_A, "boundAt": 100, "observedSessionName": "tmp"},
            "oc_gone": {"chatID": "oc_gone", "chatName": "Gone", "paneID": PANE_GONE, "boundAt": 100}
        }),
        group_primary_bot: json!({ "oc_g": true, "oc_h": false }),
    }
}

#[test]
fn the_apps_topics_are_imported_once_under_the_servers_blocks() {
    let dir = temp_dir();
    let mut store = TopicStore::open(&dir);
    let outcome = store.import_app_defaults(&app_defaults(), map_pane, t(0));
    assert_eq!(
        outcome,
        AppImportOutcome {
            imported: true,
            topics: 1,
            topics_dropped_unmapped: 1,
            archived_by_session_key: 2,
            archived_by_session_key_unmapped: 1,
            archived_by_block: 1,
            archived_by_block_dropped_unmapped: 1,
            group_bindings: 1,
            group_bindings_dropped_unmapped: 1,
            exited_root_message_ids: 2,
            primary_bot_overrides: 2,
            undecodable: 1,
            ..Default::default()
        }
    );
    let a = store.binding("block:srv-a").unwrap();
    assert_eq!(a.root_message_id, "om_root_a");
    assert_eq!(a.pane_id.as_deref(), Some(PANE_A));
    assert_eq!(a.app_block_id.as_deref(), Some("block:3817aad7-a128-471c-8ba9-d36faf1ec2e3"));
    assert!(!a.binding_id.is_empty());
    let gone = &store.archived_by_session_key()["claude:gone"];
    assert_eq!(gone.block_id, "", "kept for a resume by conversation");
    assert_eq!(store.archived_by_session_key()["claude:b"].block_id, "block:srv-b");
    assert_eq!(store.archived_by_block_id()["block:srv-b"].root_message_id, "om_archived_b");
    let group = store.group_binding_for_chat("oc_g").unwrap();
    assert_eq!((group.block_id.as_str(), group.observed_session_name.as_deref()), ("block:srv-a", Some("tmp")));
    assert_eq!(group.bound_at, Utc.with_ymd_and_hms(2001, 1, 1, 0, 1, 40).unwrap());
    assert_eq!(store.primary_bot_override("oc_h"), Some(false));
    assert!(store.is_exited_root_message_id("om_exit_2"));

    // A reply in the imported topic routes to the server's block; its resume still works.
    assert_eq!(store.block_for_message_ids(&[Some("om_legacy_seg")]).as_deref(), Some("block:srv-a"));
    let target = ResumeTarget { block_id: "block:new", ..Default::default() };
    assert_eq!(
        store.take_resumable_binding(target, Some("claude:gone"), |_| false, |_| {}).map(|b| b.root_message_id),
        Some("om_archived_gone".to_string())
    );

    let reopened = TopicStore::open(&dir);
    assert!(reopened.app_imported_at().is_some());
    let mut reopened = reopened;
    let again = reopened.import_app_defaults(&app_defaults(), map_pane, t(1));
    assert!(!again.imported);
    assert!(again.reason.is_some());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn the_servers_own_topics_and_groups_win_over_the_apps() {
    let mut store = TopicStore::in_memory();
    store.set_binding(binding("block:srv-a", "om_server_root", ""));
    store.set_group_binding("oc_g", "Mine", "block:srv-b", t(0));
    store.set_primary_bot_override(Some(false), "oc_g");
    let outcome = store.import_app_defaults(&app_defaults(), map_pane, t(0));
    assert_eq!((outcome.topics, outcome.topics_kept_existing), (0, 1));
    assert_eq!((outcome.group_bindings, outcome.group_bindings_kept_existing), (0, 1));
    assert_eq!(store.binding("block:srv-a").unwrap().root_message_id, "om_server_root");
    assert_eq!(store.group_binding_for_chat("oc_g").unwrap().block_id, "block:srv-b");
    assert_eq!(store.primary_bot_override("oc_g"), Some(false));
}

#[test]
fn an_app_with_nothing_or_object_keyed_values_imports_cleanly() {
    let mut store = TopicStore::in_memory();
    let outcome = store.import_app_defaults(&AppTopicDefaults::default(), map_pane, t(0));
    assert!(outcome.imported);
    assert_eq!(outcome.undecodable, 0);
    // A dictionary written with string keys reads too.
    let mut other = TopicStore::in_memory();
    let defaults = AppTopicDefaults { topic_bindings: json!({ PANE_B: app_binding_json(PANE_B, "om_b") }), ..Default::default() };
    assert_eq!(other.import_app_defaults(&defaults, map_pane, t(0)).topics, 1);
}

#[test]
fn a_disconnect_forgets_every_topic_but_not_the_import() {
    let mut store = TopicStore::in_memory();
    store.import_app_defaults(&app_defaults(), map_pane, t(0));
    store.reset_for_disconnect();
    assert!(store.bindings().is_empty() && store.group_bindings().is_empty());
    assert!(store.archived_by_session_key().is_empty() && store.archived_by_block_id().is_empty());
    assert!(store.exited_root_message_ids().is_empty());
    assert_eq!(store.primary_bot_override("oc_g"), None);
    assert!(store.app_imported_at().is_some());
}

#[test]
fn update_binding_keeps_the_block_and_marks_the_store_for_saving() {
    let dir = temp_dir();
    let mut store = TopicStore::open(&dir);
    store.set_binding(binding("block:1", "om_r", ""));
    assert!(store.flush());
    assert!(store.update_binding("block:1", |b| {
        b.block_id = "block:elsewhere".into();
        b.last_signature = "s".into();
    }));
    assert!(store.has_pending_save());
    assert_eq!(store.binding("block:1").map(|b| b.block_id.as_str()), Some("block:1"));
    assert!(!store.update_binding("block:none", |_| {}));
    assert!(store.flush());
    assert!(store.update_binding("block:1", |_| {}));
    assert!(!store.has_pending_save(), "no change, nothing to save");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_store_that_saves_in_the_background_keeps_what_a_flush_handed_over() {
    let dir = temp_dir();
    std::fs::create_dir_all(&dir).unwrap();
    let mut store = TopicStore::open(&dir);
    store.save_in_background();
    store.set_binding(binding("block_a", "om_root_a", "om_stream_a"));
    assert!(store.has_pending_save());
    assert!(store.flush(), "handed to the saving thread");
    assert!(!store.has_pending_save());
    store.wait_for_saves();
    assert_eq!(TopicStore::open(&dir).binding("block_a").map(|b| b.root_message_id.as_str()), Some("om_root_a"));

    // Changes that are saved at once go the same way, and dropping the store waits for them.
    store.record_exited_root_message_ids(&["om_exit_1"]);
    store.set_binding(binding("block_b", "om_root_b", "om_stream_b"));
    store.flush();
    drop(store);
    let reloaded = TopicStore::open(&dir);
    assert!(reloaded.is_exited_root_message_id("om_exit_1"));
    assert!(reloaded.binding("block_b").is_some());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_background_save_that_fails_stays_pending_and_the_next_flush_writes_again() {
    let dir = temp_dir();
    std::fs::create_dir_all(&dir).unwrap();
    let mut store = TopicStore::open(&dir);
    store.save_in_background();
    store.set_binding(binding("block_a", "om_root_a", "om_stream_a"));
    // The directory is gone and a plain file stands where it was: the write cannot succeed.
    std::fs::remove_dir_all(&dir).unwrap();
    std::fs::write(&dir, b"in the way").unwrap();
    assert!(store.flush());
    store.wait_for_saves();
    assert!(store.has_pending_save(), "the failed write is not forgotten");

    std::fs::remove_file(&dir).unwrap();
    assert!(store.flush());
    store.wait_for_saves();
    assert!(!store.has_pending_save());
    assert!(TopicStore::open(&dir).binding("block_a").is_some());
    let _ = std::fs::remove_dir_all(&dir);
}

// MARK: - FeishuPaneRouteTests (store level)

#[test]
fn a_route_is_saved_follows_a_restored_block_and_ends_with_it() {
    // testRoutePersistsFollowsARestoredTabAndEndsWithIt
    let dir = temp_dir();
    let mut store = TopicStore::open(&dir);
    let set = store.set_pane_route(" oc_team ", "  ", Some(" topic "), "block:previous-run", t(0), true);
    assert_eq!((set.chat_id.as_str(), set.chat_name.as_str(), set.chat_mode.as_deref()), ("oc_team", "oc_team", Some("topic")), "no name: the chat id");
    store.set_pane_route("oc_team", "Team Room", None, "block:previous-run", t(10), true);
    store.set_session_default_route("session:work", Some(("oc_team", "Team Room", Some("topic"))));

    let mut reloaded = TopicStore::open(&dir);
    let route = reloaded.pane_route("block:previous-run").cloned().expect("the route is in the file");
    assert_eq!(route, PaneRoute { chat_id: "oc_team".into(), chat_name: "Team Room".into(), chat_mode: None, block_id: "block:previous-run".into(), routed_at: t(10) });
    assert_eq!(reloaded.recent_route_date(" oc_team "), Some(t(10)));
    assert_eq!(reloaded.session_default_route("session:work").map(|r| (r.chat_id.as_str(), r.display_name())), Some(("oc_team", "Team Room")));

    reloaded.migrate_pane_route("block:previous-run", "block:restored");
    assert!(reloaded.pane_route("block:previous-run").is_none());
    let moved = reloaded.pane_route("block:restored").cloned().unwrap();
    assert_eq!((moved.block_id.as_str(), moved.chat_id.as_str(), moved.routed_at), ("block:restored", "oc_team", t(10)));
    // A block that already has a route keeps it.
    reloaded.set_pane_route("oc_other", "Other", None, "block:busy", t(20), true);
    reloaded.migrate_pane_route("block:restored", "block:busy");
    assert_eq!(reloaded.pane_route("block:busy").map(|r| r.chat_id.as_str()), Some("oc_other"));
    assert_eq!(reloaded.pane_route("block:restored").map(|r| r.chat_id.as_str()), Some("oc_team"));

    let live: HashSet<String> = ["block:busy".to_string()].into();
    let pruned = reloaded.prune_pane_routes(&live);
    assert_eq!(pruned.iter().map(|r| r.block_id.as_str()).collect::<Vec<_>>(), vec!["block:restored"]);
    assert!(reloaded.prune_pane_routes(&live).is_empty());
    assert_eq!(reloaded.remove_pane_route("block:busy").map(|r| r.chat_id), Some("oc_other".to_string()));
    assert_eq!(reloaded.remove_pane_route("block:busy"), None);
    assert!(TopicStore::open(&dir).pane_routes().is_empty(), "every change is saved at once");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_topics_file_without_routes_loads_and_one_without_routes_writes_none() {
    let dir = temp_dir();
    std::fs::create_dir_all(&dir).unwrap();
    // What a server from before routes wrote.
    std::fs::write(dir.join(TOPICS_FILE), r#"{"bindings":{},"groupBindings":{}}"#).unwrap();
    let mut store = TopicStore::open(&dir);
    assert!(store.pane_routes().is_empty() && store.session_default_routes().is_empty());
    assert_eq!(store.recent_route_date("oc_team"), None);

    store.set_group_binding("oc_group", "Team", "block:1", t(0));
    let written: Value = serde_json::from_str(&std::fs::read_to_string(dir.join(TOPICS_FILE)).unwrap()).unwrap();
    for key in ["paneRoutes", "recentRouteChats", "sessionDefaultRoutes"] {
        assert!(written.get(key).is_none(), "an empty {key} is left out, so an older server reads the file as before");
    }

    store.set_pane_route("oc_team", "Team Room", Some("topic"), "block:1", t(5), true);
    store.set_session_default_route("session:work", Some(("oc_team", "", None)));
    let written: Value = serde_json::from_str(&std::fs::read_to_string(dir.join(TOPICS_FILE)).unwrap()).unwrap();
    assert_eq!(written["paneRoutes"]["block:1"]["chatID"], json!("oc_team"));
    assert_eq!(written["paneRoutes"]["block:1"]["chatMode"], json!("topic"));
    assert_eq!(written["paneRoutes"]["block:1"]["blockID"], json!("block:1"));
    assert!(written["recentRouteChats"].get("oc_team").is_some());
    assert_eq!(written["sessionDefaultRoutes"]["session:work"], json!({ "chatID": "oc_team", "chatName": "oc_team" }));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn the_newest_fifty_recent_groups_are_kept_and_only_choices_count() {
    let mut store = TopicStore::in_memory();
    store.set_pane_route("oc_restored", "Restored", None, "block:r", t(0), false);
    assert_eq!(store.recent_route_date("oc_restored"), None, "a route handed back is not a choice");
    for n in 0..(MAX_RECENT_ROUTE_CHATS as i64 + 5) {
        store.record_recent_route_chat(&format!("oc_{n}"), t(n));
    }
    assert_eq!(store.recent_route_date("oc_4"), None, "the oldest are dropped");
    assert_eq!(store.recent_route_date("oc_5"), Some(t(5)));
    assert_eq!(store.recent_route_date("oc_54"), Some(t(54)));
    store.record_recent_route_chat("oc_54", t(1));
    assert_eq!(store.recent_route_date("oc_54"), Some(t(54)), "an older date does not replace a newer one");
    store.record_recent_route_chat("  ", t(100));
    assert_eq!(store.recent_route_date(""), None);
}

#[test]
fn a_sessions_default_group_is_set_cleared_and_dropped_with_its_session() {
    let mut store = TopicStore::in_memory();
    assert_eq!(store.set_session_default_route("session:a", Some(("  ", "x", None))), None, "no chat id clears");
    store.set_session_default_route("session:a", Some(("oc_a", "A", Some("group"))));
    store.set_session_default_route("session:b", Some(("oc_b", " ", Some(" "))));
    assert_eq!(
        store.session_default_route("session:b"),
        Some(&SessionDefaultRoute { chat_id: "oc_b".into(), chat_name: "oc_b".into(), chat_mode: None })
    );
    let live: HashSet<String> = ["session:b".to_string()].into();
    assert_eq!(store.prune_session_default_routes(&live), vec!["session:a".to_string()]);
    assert!(store.prune_session_default_routes(&live).is_empty());
    assert_eq!(store.set_session_default_route("session:b", None), None);
    assert!(store.session_default_routes().is_empty());
}

#[test]
fn a_disconnect_keeps_the_routes() {
    let mut store = TopicStore::in_memory();
    store.set_binding(binding("block:1", "om_root", "om_card"));
    store.set_pane_route("oc_team", "Team Room", None, "block:1", t(0), true);
    store.set_session_default_route("session:work", Some(("oc_team", "Team Room", None)));
    store.reset_for_disconnect();
    assert!(store.bindings().is_empty());
    assert_eq!(store.pane_route("block:1").map(|r| r.chat_id.as_str()), Some("oc_team"));
    assert_eq!(store.recent_route_date("oc_team"), Some(t(0)));
    assert!(store.session_default_route("session:work").is_some());
}
