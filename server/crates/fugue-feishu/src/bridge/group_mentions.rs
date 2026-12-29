//! Group messages that do not @mention the bot: a port of `FeishuGroupMentionRules` and
//! `FeishuGroupBotRoster` (`Sources/Fugue/FeishuBridgeGroupMentions.swift`).
//!
//! Members may talk to a bound session without an @mention (`groupMentionFree`), unless the
//! group has other bots: then the bot waits for its @mention, unless it is the group's primary
//! bot (`/primary`). A message naming another bot is that bot's.
//! The roster caches which other bots a group has; the lookup (Feishu's chat members API) and
//! the clock are injected.

use super::auth::{eq_ignoring_case, BotIdentity};
use super::grants::seconds_between;
use crate::inbound::{FeishuInboundMessage, FeishuMessageMention};
use chrono::{DateTime, Utc};
use futures_util::future::{BoxFuture, FutureExt, Shared};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

/// A bot in a group chat (`FeishuChatBot`).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct FeishuChatBot {
    /// The open id this app sees for the bot, which is what its @mentions carry.
    #[serde(rename = "openID")]
    pub open_id: String,
    pub name: String,
}

impl FeishuChatBot {
    pub fn new(open_id: impl Into<String>, name: impl Into<String>) -> Self {
        Self { open_id: open_id.into(), name: name.into() }
    }
}

/// What the bot does in a group that has other bots and has not chosen with `/primary`: it waits
/// for its @mention. This was the setting `multi_bot_policy` ("When a group has other bots"),
/// whose default `requireMention` is now the rule; a stored or sent `actAsPrimary` is not read.
pub const ACTS_AS_PRIMARY_WITHOUT_A_GROUP_CHOICE: bool = false;

/// `FeishuGroupMentionRules.matches`: the mention names this bot, by open id or by name.
pub fn mention_matches_bot(mention: &FeishuMessageMention, bot: &FeishuChatBot) -> bool {
    if !bot.open_id.is_empty() && mention.open_id == bot.open_id {
        return true;
    }
    !bot.name.is_empty() && eq_ignoring_case(&mention.name, &bot.name)
}

/// `FeishuGroupMentionRules.takesUnmentionedMessage`: whether a group message that does not
/// @mention this bot is still for it. `other_bots` is `None` when Feishu could not list them
/// (counted as none); `primary_override` is the group's `/primary` choice, if any.
pub fn takes_unmentioned_message(
    mention_free: bool,
    mentions: &[FeishuMessageMention],
    other_bots: Option<&[FeishuChatBot]>,
    primary_override: Option<bool>,
) -> bool {
    if !mention_free {
        return false;
    }
    let others = other_bots.unwrap_or(&[]);
    // A message that names another bot (and not this one) is for that bot.
    if mentions.iter().any(|m| others.iter().any(|bot| mention_matches_bot(m, bot))) {
        return false;
    }
    if others.is_empty() {
        return true;
    }
    primary_override.unwrap_or(ACTS_AS_PRIMARY_WITHOUT_A_GROUP_CHOICE)
}

/// Lists a group's bots (`listChatBots`); `None` when Feishu cannot say.
pub type ChatBotFetcher = Arc<dyn Fn(String) -> BoxFuture<'static, Option<Vec<FeishuChatBot>>> + Send + Sync>;
/// This bot's identity as it is now.
pub type BotIdentityProvider = Arc<dyn Fn() -> BotIdentity + Send + Sync>;
/// The time (`Date()`), injectable for tests.
pub type Clock = Arc<dyn Fn() -> DateTime<Utc> + Send + Sync>;

type Lookup = Shared<BoxFuture<'static, Option<Vec<FeishuChatBot>>>>;

#[derive(Debug, Clone)]
struct Entry {
    other_bots: Option<Vec<FeishuChatBot>>,
    fetched_at: DateTime<Utc>,
    /// True when the lookup ran while this bot's own identity was unknown, so the entry expires
    /// sooner (`RETRY_FAILED_AFTER`) and is replaced once the bot identity becomes available.
    provisional: bool,
}

#[derive(Default)]
struct RosterState {
    entries: HashMap<String, Entry>,
    lookups: HashMap<String, Lookup>,
    /// Bumped by `reset` so a lookup started before it cannot store its answer afterwards.
    generation: u64,
}

/// Which other bots each group has (`FeishuGroupBotRoster`), cached so mention-free messages can
/// step aside for them. Concurrent callers for one group share one lookup.
pub struct FeishuGroupBotRoster {
    state: Arc<Mutex<RosterState>>,
    fetcher: ChatBotFetcher,
    bot: BotIdentityProvider,
    clock: Clock,
}

impl FeishuGroupBotRoster {
    /// How long a group's bot list is trusted before it is fetched again (seconds).
    pub const FRESH_FOR: f64 = 300.0;
    /// How soon a failed lookup is retried (seconds).
    pub const RETRY_FAILED_AFTER: f64 = 60.0;
    /// Card updates wait on lookups, so a slow one counts as failed.
    pub const LOOKUP_TIMEOUT: Duration = Duration::from_secs(3);

    pub fn new(fetcher: ChatBotFetcher, bot: BotIdentityProvider, clock: Clock) -> Self {
        Self { state: Arc::new(Mutex::new(RosterState::default())), fetcher, bot, clock }
    }

    /// The group's bots other than this one; `None` when Feishu cannot say (or the lookup took
    /// longer than `LOOKUP_TIMEOUT`). Needs a Tokio runtime with time enabled.
    pub async fn other_bots(&self, chat_id: &str) -> Option<Vec<FeishuChatBot>> {
        let chat = chat_id.trim().to_string();
        if chat.is_empty() {
            return None;
        }
        let lookup = {
            let mut state = self.state.lock();
            if let Some(entry) = state.entries.get(&chat) {
                let lifetime = if entry.other_bots.is_none() || entry.provisional {
                    Self::RETRY_FAILED_AFTER
                } else {
                    Self::FRESH_FOR
                };
                if seconds_between(entry.fetched_at, (self.clock)()) < lifetime {
                    return entry.other_bots.clone();
                }
            }
            // Everyone waiting on the same lookup gets the same answer, already without this bot.
            if let Some(lookup) = state.lookups.get(&chat) {
                lookup.clone()
            } else {
                let lookup = self.start_lookup(chat.clone(), state.generation);
                state.lookups.insert(chat, lookup.clone());
                lookup
            }
        };
        lookup.await
    }

    fn start_lookup(&self, chat: String, started_in: u64) -> Lookup {
        let state = Arc::clone(&self.state);
        let fetcher = Arc::clone(&self.fetcher);
        let bot = Arc::clone(&self.bot);
        let clock = Arc::clone(&self.clock);
        async move {
            let bots = tokio::time::timeout(Self::LOOKUP_TIMEOUT, fetcher(chat.clone())).await.unwrap_or(None);
            let identity = bot();
            let identity_known = identity.open_id.as_deref().is_some_and(|s| !s.trim().is_empty())
                || identity.display_name.as_deref().is_some_and(|s| !s.trim().is_empty());
            let others: Option<Vec<FeishuChatBot>> = bots.map(|bots| {
                if !identity_known && bots.len() <= 1 {
                    // The bot is necessarily in any chat it received an event from or bound to,
                    // so at most one bot in the chat means no *other* bot is present.
                    Vec::new()
                } else {
                    bots.into_iter().filter(|b| !is_this_bot(b, &identity)).collect()
                }
            });
            let mut guard = state.lock();
            if guard.generation == started_in {
                guard.entries.insert(
                    chat.clone(),
                    Entry { other_bots: others.clone(), fetched_at: clock(), provisional: !identity_known },
                );
                guard.lookups.remove(&chat);
            }
            others
        }
        .boxed()
        .shared()
    }

    /// The group's other bots if a lookup answered recently (`Some(None)`: it failed), without
    /// waiting; `None` when nothing fresh is known (cards drawn without awaiting use this).
    pub fn cached_other_bots(&self, chat_id: &str) -> Option<Option<Vec<FeishuChatBot>>> {
        let state = self.state.lock();
        let entry = state.entries.get(chat_id.trim())?;
        let lifetime = if entry.other_bots.is_none() || entry.provisional {
            Self::RETRY_FAILED_AFTER
        } else {
            Self::FRESH_FOR
        };
        (seconds_between(entry.fetched_at, (self.clock)()) < lifetime).then(|| entry.other_bots.clone())
    }

    /// Forgets every group (bot switch, disconnect); lookups still running store nothing.
    pub fn reset(&self) {
        let mut state = self.state.lock();
        state.generation += 1;
        state.entries.clear();
        state.lookups.clear();
    }

    /// `mentionsOnlyOtherBots`: the message @mentions one of the group's other bots and not this one.
    pub async fn mentions_only_other_bots(&self, msg: &FeishuInboundMessage, mentions_this_bot: bool) -> bool {
        if mentions_this_bot || msg.mention_details.is_empty() {
            return false;
        }
        let Some(others) = self.other_bots(&msg.chat_id).await else { return false };
        if others.is_empty() {
            return false;
        }
        msg.mention_details.iter().any(|m| others.iter().any(|bot| mention_matches_bot(m, bot)))
    }
}

/// `isThisBot`: by open id when both are known, else by name.
fn is_this_bot(bot: &FeishuChatBot, identity: &BotIdentity) -> bool {
    if let Some(own) = identity.open_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        if !bot.open_id.is_empty() {
            return bot.open_id == own;
        }
    }
    match identity.display_name.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        Some(name) => eq_ignoring_case(&bot.name, name),
        None => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn fugue_bot() -> FeishuChatBot {
        FeishuChatBot::new("ou_bot_fugue", "Fugue")
    }

    fn helper_bot() -> FeishuChatBot {
        FeishuChatBot::new("ou_bot_helper", "Helper")
    }

    fn mention(key: &str, open_id: &str, name: &str) -> FeishuMessageMention {
        FeishuMessageMention { key: key.into(), open_id: open_id.into(), name: name.into() }
    }

    // FeishuBridgeFlatGroupTests.testMentionRulesStepAsideForOtherBots
    #[test]
    fn mention_rules_step_aside_for_other_bots() {
        let takes = takes_unmentioned_message;
        let helper = [helper_bot()];
        assert!(takes(true, &[], Some(&[]), None), "alone in the group");
        assert!(takes(true, &[], None, None), "a bot list Feishu won't give counts as alone");
        assert!(!takes(false, &[], Some(&[]), None));
        assert!(!takes(true, &[], Some(&helper), None), "with other bots and no /primary choice it waits for an @mention");
        assert!(takes(true, &[], Some(&helper), Some(true)), "/primary");
        assert!(!takes(true, &[], Some(&helper), Some(false)), "/primary off");
        let names_helper = [mention("@_user_2", "ou_bot_helper", "Helper")];
        assert!(!takes(true, &names_helper, Some(&helper), Some(true)), "a message for another bot stays with it");
        let helper_by_name = [mention("@_user_2", "", "helper")];
        assert!(!takes(true, &helper_by_name, Some(&helper), Some(true)));
        let person = [mention("@_user_2", "ou_alice", "Alice")];
        assert!(takes(true, &person, Some(&helper), Some(true)), "mentioning a person doesn't matter");
    }

    #[test]
    fn a_chat_bot_is_written_as_the_app_wrote_it() {
        assert_eq!(
            serde_json::to_value(fugue_bot()).unwrap(),
            serde_json::json!({"openID": "ou_bot_fugue", "name": "Fugue"})
        );
    }

    struct Harness {
        roster: FeishuGroupBotRoster,
        lookups: Arc<AtomicUsize>,
        now: Arc<Mutex<DateTime<Utc>>>,
        answer: Arc<Mutex<Option<Vec<FeishuChatBot>>>>,
    }

    fn harness(delay: Duration) -> Harness {
        let lookups = Arc::new(AtomicUsize::new(0));
        let now = Arc::new(Mutex::new(Utc.timestamp_opt(1_800_000_000, 0).unwrap()));
        let answer = Arc::new(Mutex::new(Some(vec![fugue_bot(), helper_bot()])));
        let fetcher: ChatBotFetcher = {
            let lookups = Arc::clone(&lookups);
            let answer = Arc::clone(&answer);
            Arc::new(move |_chat: String| {
                lookups.fetch_add(1, Ordering::SeqCst);
                let answer = answer.lock().clone();
                async move {
                    tokio::time::sleep(delay).await;
                    answer
                }
                .boxed()
            })
        };
        let clock: Clock = {
            let now = Arc::clone(&now);
            Arc::new(move || *now.lock())
        };
        let bot: BotIdentityProvider = Arc::new(|| BotIdentity::new(Some("ou_bot_fugue"), Some("Fugue")));
        Harness { roster: FeishuGroupBotRoster::new(fetcher, bot, clock), lookups, now, answer }
    }

    // FeishuBridgeFlatGroupTests.testOtherBotsMakeTheBotWaitUnlessItIsThePrimaryBot (roster part:
    // "The group's bot list is cached") and testConcurrentMessagesShareOneBotLookupWithoutCountingThisBot
    #[tokio::test]
    async fn the_roster_caches_lists_without_this_bot_and_shares_one_lookup() {
        let h = harness(Duration::from_millis(50));
        let (first, second) = tokio::join!(h.roster.other_bots("oc_team"), h.roster.other_bots(" oc_team "));
        assert_eq!(first, Some(vec![helper_bot()]));
        assert_eq!(second, first);
        assert_eq!(h.lookups.load(Ordering::SeqCst), 1, "concurrent messages share one lookup");
        assert_eq!(h.roster.other_bots("oc_team").await, Some(vec![helper_bot()]));
        assert_eq!(h.lookups.load(Ordering::SeqCst), 1, "the list is cached");
        assert_eq!(h.roster.other_bots("  ").await, None);

        // Fresh for five minutes.
        *h.now.lock() += chrono::Duration::seconds(299);
        h.roster.other_bots("oc_team").await;
        assert_eq!(h.lookups.load(Ordering::SeqCst), 1);
        *h.now.lock() += chrono::Duration::seconds(2);
        *h.answer.lock() = Some(vec![fugue_bot()]);
        assert_eq!(h.roster.other_bots("oc_team").await, Some(vec![]), "Feishu lists this bot too; it is the only bot");
        assert_eq!(h.lookups.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn a_failed_lookup_is_retried_after_a_minute_and_reset_forgets_groups() {
        let h = harness(Duration::from_millis(1));
        *h.answer.lock() = None;
        assert_eq!(h.roster.other_bots("oc_team").await, None);
        assert_eq!(h.roster.other_bots("oc_team").await, None);
        assert_eq!(h.lookups.load(Ordering::SeqCst), 1);
        *h.now.lock() += chrono::Duration::seconds(60);
        *h.answer.lock() = Some(vec![helper_bot()]);
        assert_eq!(h.roster.other_bots("oc_team").await, Some(vec![helper_bot()]));
        assert_eq!(h.lookups.load(Ordering::SeqCst), 2);

        h.roster.reset();
        h.roster.other_bots("oc_team").await;
        assert_eq!(h.lookups.load(Ordering::SeqCst), 3);
    }

    #[tokio::test(start_paused = true)]
    async fn a_slow_lookup_counts_as_failed() {
        let h = harness(Duration::from_secs(10));
        assert_eq!(h.roster.other_bots("oc_slow").await, None);
    }

    #[tokio::test]
    async fn a_lookup_started_before_a_reset_stores_nothing() {
        let h = harness(Duration::from_millis(30));
        let roster = &h.roster;
        let (answer, ()) = tokio::join!(roster.other_bots("oc_team"), async {
            tokio::time::sleep(Duration::from_millis(5)).await;
            roster.reset();
        });
        assert_eq!(answer, Some(vec![helper_bot()]), "the caller still gets its answer");
        roster.other_bots("oc_team").await;
        assert_eq!(h.lookups.load(Ordering::SeqCst), 2, "but it was not cached");
    }

    // FeishuBridgeFlatGroupTests.testReplyingToTheTabWhileNamingAnotherBotLeavesTheMessageToThatBot (decision part)
    #[tokio::test]
    async fn a_message_naming_only_another_bot_is_that_bots() {
        let h = harness(Duration::from_millis(1));
        let mut msg = FeishuInboundMessage { chat_id: "oc_team".into(), chat_type: "group".into(), ..Default::default() };
        assert!(!h.roster.mentions_only_other_bots(&msg, false).await, "no mentions");
        msg.mention_details = vec![mention("@_user_2", "ou_bot_helper", "Helper")];
        assert!(h.roster.mentions_only_other_bots(&msg, false).await);
        assert!(!h.roster.mentions_only_other_bots(&msg, true).await, "it mentions this bot too");
        msg.mention_details = vec![mention("@_user_2", "ou_alice", "Alice")];
        assert!(!h.roster.mentions_only_other_bots(&msg, false).await);
    }

    #[tokio::test]
    async fn unknown_bot_identity_treats_single_bot_chat_as_no_other_bots_and_keeps_multi_bot_guarded() {
        let now = Arc::new(Mutex::new(Utc.with_ymd_and_hms(2026, 12, 22, 10, 0, 0).unwrap()));
        let lookups = Arc::new(AtomicUsize::new(0));
        let answer = Arc::new(Mutex::new(Some(vec![fugue_bot()])));
        let lookups_f = Arc::clone(&lookups);
        let answer_f = Arc::clone(&answer);
        let now_c = Arc::clone(&now);
        let roster = FeishuGroupBotRoster::new(
            Arc::new(move |_| {
                lookups_f.fetch_add(1, Ordering::SeqCst);
                let out = answer_f.lock().clone();
                async move { out }.boxed()
            }),
            Arc::new(BotIdentity::default),
            Arc::new(move || *now_c.lock()),
        );

        // Single-bot chat with unknown identity: cannot contain another bot.
        assert_eq!(roster.other_bots("oc_single").await, Some(Vec::new()));
        assert_eq!(roster.cached_other_bots("oc_single"), Some(Some(Vec::new())));

        // Multi-bot chat with unknown identity: still reports other bots, and uses shorter provisional TTL.
        *answer.lock() = Some(vec![fugue_bot(), helper_bot()]);
        let others = roster.other_bots("oc_multi").await.unwrap();
        assert!(!others.is_empty(), "multi-bot chat must still guard against unmentioned messages");
        assert_eq!(lookups.load(Ordering::SeqCst), 2);
        *now.lock() += chrono::Duration::seconds(60);
        assert!(roster.cached_other_bots("oc_multi").is_none(), "provisional entry expires after 60 s");
    }
}
