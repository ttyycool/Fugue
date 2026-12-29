//! Ported from the app's FeishuBridgeFlatGroupTests (`testFlatGroupFollowsItsSessionName…`,
//! `testOnlyPermissionErrorsStopGroupRenaming`, `testGroupRenameRetries…`,
//! `testANameThatKeepsFailing…`, `testGroupsKeepTheirNamesUnless…`).

use std::collections::HashMap;
use std::sync::Arc;

use anyhow::{anyhow, Result};
use chrono::{DateTime, Duration as ChronoDuration, Utc};
use fugue_protocol::FeishuConfigDto;
use futures_util::future::BoxFuture;
use parking_lot::Mutex;
use serde_json::{json, Value};

use super::*;
use crate::bridge::launcher_flow_tests::{fixture, Fixture};
use crate::bridge::messenger::FeishuMessenger;
use crate::bridge::topics::TopicBinding;

const GROUP: &str = "oc_flat_group";
const BLOCK: &str = "block:w1";
const ROOT: &str = "om_flat_root";

/// Answers chat names and renames, failing renames with `rename_error` while it is set.
#[derive(Default)]
struct Chats {
    names: Mutex<HashMap<String, String>>,
    renamed: Mutex<Vec<String>>,
    rename_attempts: Mutex<usize>,
    rename_error: Mutex<Option<String>>,
    posts: Mutex<Vec<(String, Value)>>,
}

impl FeishuMessenger for Chats {
    fn post_card<'a>(&'a self, _: &'a FeishuConfigDto, receive_id: &'a str, _: &'a str, card: &'a Value)
        -> BoxFuture<'a, Result<String>> {
        self.posts.lock().push((receive_id.to_string(), card.clone()));
        Box::pin(async { Ok("om_post".to_string()) })
    }
    fn reply_card<'a>(&'a self, _: &'a FeishuConfigDto, _: &'a str, _: &'a Value, _: bool) -> BoxFuture<'a, Result<String>> {
        Box::pin(async { Ok("om_reply".to_string()) })
    }
    fn patch_card<'a>(&'a self, _: &'a FeishuConfigDto, _: &'a str, _: &'a Value) -> BoxFuture<'a, Result<()>> {
        Box::pin(async { Ok(()) })
    }
    fn reply_text<'a>(&'a self, _: &'a FeishuConfigDto, _: &'a str, _: &'a str, _: bool) -> BoxFuture<'a, Result<String>> {
        Box::pin(async { Ok("om_text".to_string()) })
    }
    fn add_reaction<'a>(&'a self, _: &'a FeishuConfigDto, _: &'a str, _: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async { Ok(()) })
    }
    fn fetch_chat_name<'a>(&'a self, _: &'a FeishuConfigDto, chat_id: &'a str) -> BoxFuture<'a, Result<String>> {
        let name = self.names.lock().get(chat_id).cloned();
        Box::pin(async move { name.ok_or_else(|| anyhow!("no such chat")) })
    }
    fn update_chat_name<'a>(&'a self, _: &'a FeishuConfigDto, chat_id: &'a str, name: &'a str) -> BoxFuture<'a, Result<()>> {
        *self.rename_attempts.lock() += 1;
        let result = match self.rename_error.lock().clone() {
            Some(err) => Err(anyhow!(err)),
            None => {
                self.renamed.lock().push(name.to_string());
                self.names.lock().insert(chat_id.to_string(), name.to_string());
                Ok(())
            }
        };
        Box::pin(async move { result })
    }
}

struct Harness {
    fx: Fixture,
    chats: Arc<Chats>,
}

/// Flat groups, with `stored_switch` as the retired setting `auto_rename_flat_groups` holds it
/// (an older client's value or an older settings file's): renaming does not read it.
fn harness(stored_switch: bool) -> Harness {
    let fx = fixture();
    let mut cfg = fx.svc.get_config();
    cfg.bridge = Some(json!({ "group_session_layout": "flat", "auto_rename_flat_groups": stored_switch }));
    fx.svc.replace_config_quietly(cfg);
    let chats = Arc::new(Chats::default());
    chats.names.lock().insert(GROUP.into(), "Team".into());
    fx.svc.set_messenger(chats.clone() as Arc<dyn FeishuMessenger>);
    let now = Utc::now();
    let mut binding = TopicBinding::new(BLOCK, ROOT, now);
    binding.agent_name = "Codex".into();
    binding.tab_title = "tmp".into();
    binding.workspace_name = "Work".into();
    binding.chat_id = Some(GROUP.into());
    binding.chat_type = Some("group".into());
    binding.record_root_thread(ROOT, Some(GROUP), Some("group"), SessionLayout::Flat);
    {
        let mut topics = fx.svc.topics.write();
        topics.set_binding(binding);
        topics.set_group_binding(GROUP, "Team", BLOCK, now);
    }
    Harness { fx, chats }
}

impl Harness {
    /// One auto-rename pass, as the sync loop runs it, waiting for the renames it starts.
    async fn pass(&self, now: DateTime<Utc>) {
        for (group, name) in self.fx.svc.groups_to_rename(now) {
            self.fx.svc.follow_session_name(&name, &group, now).await;
            self.fx.svc.group_renames.inner.lock().in_flight.remove(&group.chat_id);
        }
    }

    /// The session gets a new name (`fugue session rename`, or the agent naming it).
    fn rename_session(&self, name: &str) {
        self.fx.svc.topics.write().update_binding(BLOCK, |b| b.tab_title = name.into());
    }

    fn group(&self) -> GroupBinding {
        self.fx.svc.topics.read().group_binding_for_chat(GROUP).cloned().unwrap()
    }

    fn renamed(&self) -> Vec<String> {
        self.chats.renamed.lock().clone()
    }
}

fn secs(n: i64) -> ChronoDuration {
    ChronoDuration::seconds(n)
}

#[tokio::test]
async fn a_flat_group_follows_its_session_name_until_a_member_renames_it() {
    let h = harness(true);
    let t0 = Utc::now();
    let settled = secs(NAME_STABLE_FOR + 1);

    // The first look only remembers both names.
    h.pass(t0).await;
    let first = h.group();
    assert_eq!(first.observed_session_name.as_deref(), Some("tmp"));
    assert_eq!(first.expected_chat_name.as_deref(), Some("Team"));
    assert!(h.renamed().is_empty());

    // The agent names its session: once the name holds, the group takes it.
    h.rename_session("Fix login bug");
    h.pass(t0).await;
    assert!(h.renamed().is_empty(), "a new name must hold before the group takes it");
    h.pass(t0 + settled).await;
    assert_eq!(h.renamed(), vec!["Fix login bug"]);
    assert_eq!(h.group().chat_name, "Fix login bug");

    // A name that passes quickly never reaches the group.
    h.rename_session("Claude Code starting");
    h.pass(t0 + secs(12)).await;
    h.rename_session("Fix login and signup bugs");
    h.pass(t0 + secs(14)).await;
    // Settled, but still inside the cooldown that started with the last rename.
    h.pass(t0 + secs(14) + settled).await;
    assert_eq!(h.renamed().len(), 1);
    h.pass(t0 + settled + secs(RENAME_COOLDOWN + 1)).await;
    assert_eq!(h.renamed(), vec!["Fix login bug", "Fix login and signup bugs"]);

    // Someone renames the group in Feishu: their name stays from then on.
    h.chats.names.lock().insert(GROUP.into(), "Login war room".into());
    h.rename_session("Ship the fix");
    h.pass(t0 + secs(200)).await;
    h.pass(t0 + secs(200) + settled).await;
    h.rename_session("Ship it again");
    h.pass(t0 + secs(300)).await;
    h.pass(t0 + secs(300) + settled).await;
    assert_eq!(h.renamed().len(), 2);
    assert_eq!(h.chats.names.lock().get(GROUP).map(String::as_str), Some("Login war room"));
    assert_eq!(h.group().auto_rename_stopped, Some(true));
    assert_eq!(h.group().chat_name, "Login war room");
}

#[test]
fn only_permission_errors_stop_group_renaming() {
    assert!(is_permanent_rename_failure(&anyhow!("Feishu API error (http=400, code=99991672): scope missing")));
    assert!(is_permanent_rename_failure(&anyhow!("Feishu API error (http=400, code=232016): not owner or admin")));
    assert!(is_permanent_rename_failure(&anyhow!("Feishu API error (http=403, code=-1): Feishu API error")));
    assert!(!is_permanent_rename_failure(&anyhow!("Feishu API error (http=400, code=232099): something else")));
    assert!(!is_permanent_rename_failure(&anyhow!("Feishu API error (http=400, code=1): no permission wording alone")));
    assert!(!is_permanent_rename_failure(&anyhow!("Feishu App ID and App Secret are required")));
}

#[tokio::test]
async fn passing_failures_are_retried_and_a_missing_permission_stops_renaming() {
    let h = harness(true);
    let t0 = Utc::now();
    let settled = secs(NAME_STABLE_FOR + 1);
    h.pass(t0).await;

    *h.chats.rename_error.lock() = Some("Feishu API error (http=500, code=500): internal error".into());
    h.rename_session("Fix login bug");
    h.pass(t0).await;
    h.pass(t0 + settled).await;
    assert_eq!(*h.chats.rename_attempts.lock(), 1);
    assert_eq!(h.group().auto_rename_stopped, None, "a passing failure is retried");
    h.pass(t0 + settled + secs(1)).await;
    assert_eq!(*h.chats.rename_attempts.lock(), 1, "not before the retry delay");

    *h.chats.rename_error.lock() = Some("Feishu API error (http=400, code=232016): operator is not the group owner or admin".into());
    h.pass(t0 + settled + secs(RENAME_RETRY_DELAY + 1)).await;
    assert_eq!(*h.chats.rename_attempts.lock(), 2);
    assert_eq!(h.group().auto_rename_stopped, Some(true));
    let notices: Vec<_> = h
        .chats
        .posts
        .lock()
        .iter()
        .filter(|(chat, card)| chat == GROUP && card.to_string().contains("Cannot Rename This Group"))
        .cloned()
        .collect();
    assert_eq!(notices.len(), 1);

    *h.chats.rename_error.lock() = None;
    h.rename_session("Ship the fix");
    h.pass(t0 + secs(600)).await;
    h.pass(t0 + secs(600) + settled).await;
    assert!(h.renamed().is_empty());
}

#[tokio::test]
async fn a_name_that_keeps_failing_is_given_up_until_the_next_one() {
    let h = harness(true);
    let settled = secs(NAME_STABLE_FOR + 1);
    let start = Utc::now();
    h.pass(start).await;

    *h.chats.rename_error.lock() = Some("Feishu API error (http=500, code=500): internal error".into());
    h.rename_session("Fix login bug");
    h.pass(start).await;
    for attempt in 0..(MAX_RENAME_ATTEMPTS as i64 + 2) {
        h.pass(start + settled + secs((attempt + 1) * (RENAME_RETRY_DELAY + 1))).await;
    }
    assert_eq!(*h.chats.rename_attempts.lock(), MAX_RENAME_ATTEMPTS as usize);
    assert_eq!(h.group().auto_rename_stopped, None);

    *h.chats.rename_error.lock() = None;
    h.rename_session("Ship the fix");
    let later = start + secs(3_600);
    h.pass(later).await;
    h.pass(later + settled).await;
    assert_eq!(h.renamed(), vec!["Ship the fix"]);
}

#[tokio::test]
async fn a_flat_group_is_renamed_even_where_the_old_switch_was_off() {
    let h = harness(false);
    let now = Utc::now();
    h.pass(now).await;
    assert_eq!(h.group().observed_session_name.as_deref(), Some("tmp"), "the first look, as with the switch on");
    h.rename_session("Fix login bug");
    h.pass(now).await;
    h.pass(now + secs(NAME_STABLE_FOR + 1)).await;
    assert_eq!(h.renamed(), vec!["Fix login bug"]);
    assert_eq!(h.group().chat_name, "Fix login bug");
}

#[tokio::test]
async fn groups_keep_their_names_unless_groups_are_flat() {
    let h = harness(true);
    let mut cfg = h.fx.svc.get_config();
    cfg.bridge = Some(json!({ "group_session_layout": "topic", "auto_rename_flat_groups": true }));
    h.fx.svc.replace_config_quietly(cfg);
    let now = Utc::now();
    h.pass(now).await;
    h.rename_session("Fix login bug");
    h.pass(now + secs(120)).await;
    assert_eq!(h.group().observed_session_name, None);
    assert!(h.renamed().is_empty());
}

#[tokio::test]
async fn a_tab_streaming_elsewhere_does_not_rename_the_group() {
    let h = harness(true);
    // The tab now streams into a topic of another chat: its name is not the group's business.
    h.fx.svc.topics.write().update_binding(BLOCK, |b| {
        b.root_message_id = "om_other_root".into();
        b.chat_id = Some("oc_other".into());
        b.record_root_thread("om_other_root", Some("oc_other"), Some("group"), SessionLayout::Topic);
    });
    h.pass(Utc::now()).await;
    assert_eq!(h.group().observed_session_name, None);
    assert!(!h.fx.svc.group_renames.has_renames_in_flight());
}
