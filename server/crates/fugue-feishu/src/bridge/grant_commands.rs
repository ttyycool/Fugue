//! `/grant`, `/ungrant` (`/revoke`) and `/grants` (`/grant list`): the decision part of the app's
//! `handleCollaboratorCommand` (`Sources/Fugue/FeishuBridgeSlashHandlers.swift`), as a pure
//! function. The caller checks that the sender is the owner (the app only routes owner messages
//! here), applies the returned changes to the grant store and posts the reply as a launcher
//! status card (`crate::card20::build_launcher_status_card_object`), into the session's topic when
//! there is one, else into the message's chat (or to the sender).
//!
//! The commands:
//! - `/grants`: lists the grants in force.
//! - `/grant @someone… [ou_…] [all|*|全群|所有人] [global|全局|chat|group|本群|topic|thread|本话题] [N|N次] [30m|1h|2d…]`:
//!   grants the mentioned people (or everyone, `*`) L1 access: in the session's topic by default
//!   when the message is in one, else the group, else everywhere. The owner is never granted.
//! - `/ungrant @someone… | ou_… | all`: removes their grants (a session grant only for this
//!   session); `all` alone removes every grant of this session, or of this group, or all.

use super::auth::{effective_owner_open_id, non_bot_mentions, resolved_mention_open_id, BotIdentity, FeishuAuthSettings, TopicBindingView};
use super::grants::{expired_grant_ids, FeishuCollaboratorGrant, FeishuCollaboratorScope, GrantChanges, NewGrant};
use super::slash::{parse_duration_seconds, parse_message_quota};
use crate::card20::escape_markdown_inline;
use crate::inbound::FeishuInboundMessage;
use chrono::{DateTime, Utc};
use fugue_conversations::i18n::l;
use fugue_conversations::lf;

/// What a collaborator command reads.
pub struct GrantCommandInput<'a> {
    /// The command, trimmed (`/grant 2 1h`, with the mentions' placeholders already removed).
    pub text: &'a str,
    /// The message that carried it (sender, chat, chat type, mentions).
    pub msg: &'a FeishuInboundMessage,
    /// The session whose topic the message is in, if any.
    pub binding: Option<&'a dyn TopicBindingView>,
    /// The grants as they are now.
    pub grants: &'a [FeishuCollaboratorGrant],
    pub settings: &'a FeishuAuthSettings,
    pub bot: &'a BotIdentity,
    pub now: DateTime<Utc>,
}

/// The status card to post in answer (`postStatusReply`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GrantStatusReply {
    pub title: String,
    pub tag_text: String,
    pub tag_color: String,
    pub body_markdown: String,
    /// Whom the card @mentions: the sender (else the owner) when the reply goes into a session's
    /// topic, nobody otherwise.
    pub mention_open_id: Option<String>,
}

/// What a collaborator command decided.
#[derive(Debug, Clone, PartialEq)]
pub struct GrantCommandOutcome {
    /// With no owner recorded yet, the sender becomes it (as the app did).
    pub set_owner_open_id: Option<String>,
    /// Grants to remove (expired and used-up ones included) and to add.
    pub changes: GrantChanges,
    pub reply: GrantStatusReply,
}

fn is_wildcard_token(token: &str) -> bool {
    matches!(token.to_lowercase().as_str(), "all" | "*" | "全群" | "所有人")
}

/// `handleCollaboratorCommand` without its side effects. `None` for empty text.
pub fn handle_collaborator_command(input: &GrantCommandInput<'_>) -> Option<GrantCommandOutcome> {
    let GrantCommandInput { text, msg, binding, grants, settings, bot, now } = *input;

    // Expired and used-up grants go first.
    let mut changes = GrantChanges { removed_ids: expired_grant_ids(grants, now), added: Vec::new() };
    let current: Vec<&FeishuCollaboratorGrant> = grants.iter().filter(|g| !g.is_expired(now)).collect();

    let mut settings = settings.clone();
    let mut set_owner_open_id = None;
    if settings.trimmed_owner_open_id().is_empty() && !msg.sender_open_id.is_empty() {
        settings.owner_open_id = msg.sender_open_id.clone();
        set_owner_open_id = Some(msg.sender_open_id.clone());
    }

    let mut parts = text.split_whitespace();
    let head = parts.next()?.to_lowercase();
    let args: Vec<&str> = parts.collect();

    let in_topic = binding.is_some_and(|b| !b.root_message_id().is_empty());
    let reply = |title: String, tag_text: String, tag_color: &str, body_markdown: String| GrantStatusReply {
        title,
        tag_text,
        tag_color: tag_color.to_string(),
        body_markdown,
        mention_open_id: if in_topic {
            resolved_mention_open_id(Some(&msg.sender_open_id), true, &settings, bot.open_id.as_deref())
        } else {
            None
        },
    };

    if head == "/grants" || (head == "/grant" && args.first().map(|a| a.to_lowercase()).as_deref() == Some("list")) {
        let body = if current.is_empty() {
            format!(
                "<font color='grey'>{}</font>",
                l("No active collaborator grants. Reply `/grant @colleague [count] [duration]` inside a thread to grant L1 conversation access.")
            )
        } else {
            current.iter().map(|g| g.list_line(now)).collect::<Vec<_>>().join("\n")
        };
        let outcome_reply = reply(l("Collaborator Grants"), current.len().to_string(), "blue", body);
        return Some(GrantCommandOutcome { set_owner_open_id, changes, reply: outcome_reply });
    }

    let target_mentions = non_bot_mentions(msg, bot);
    let explicit_open_ids: Vec<&str> =
        args.iter().copied().filter(|a| a.starts_with("ou_") && a.chars().count() > 4).collect();
    let is_wildcard = args.iter().any(|a| is_wildcard_token(a));

    if head == "/ungrant" || head == "/revoke" {
        let target_ids: Vec<&str> = target_mentions
            .iter()
            .map(|m| m.open_id.as_str())
            .chain(explicit_open_ids.iter().copied())
            .collect();
        let of_this_session = |g: &FeishuCollaboratorGrant, b: &dyn TopicBindingView| {
            g.block_id.as_deref() == Some(b.block_id()) || g.root_message_id.as_deref() == Some(b.root_message_id())
        };
        let removed: Vec<&FeishuCollaboratorGrant> = current
            .iter()
            .copied()
            .filter(|g| {
                if is_wildcard && target_ids.is_empty() {
                    if let Some(b) = binding {
                        return of_this_session(g, b);
                    }
                    if !msg.chat_id.is_empty() && msg.chat_type != "p2p" {
                        return g.chat_id == msg.chat_id;
                    }
                    return true;
                }
                if !target_ids.contains(&g.grantee_open_id.as_str()) {
                    return false;
                }
                match binding {
                    Some(b) if g.scope == FeishuCollaboratorScope::Topic => of_this_session(g, b),
                    _ => true,
                }
            })
            .collect();
        changes.removed_ids.extend(removed.iter().map(|g| g.id.clone()));
        let outcome_reply = reply(
            l("Collaborator Access Revoked"),
            l("Revoked"),
            "neutral",
            lf!("Revoked %d collaborator grant(s).", removed.len()),
        );
        return Some(GrantCommandOutcome { set_owner_open_id, changes, reply: outcome_reply });
    }

    // `/grant …`
    let mut targets: Vec<(String, String)> =
        target_mentions.iter().map(|m| (m.open_id.clone(), m.name.clone())).collect();
    for oid in &explicit_open_ids {
        if !targets.iter().any(|(id, _)| id == oid) {
            targets.push((oid.to_string(), oid.to_string()));
        }
    }
    if is_wildcard && targets.is_empty() {
        targets = vec![("*".to_string(), l("All group members"))];
    }
    if targets.is_empty() {
        let outcome_reply = reply(
            l("Grant Collaborator Access"),
            l("Usage"),
            "blue",
            l("Usage: `/grant @colleague [count] [duration]` (e.g. `/grant @Alice 5 1h`, or `/grant all` in a thread). Revoke anytime with `/ungrant @colleague` or `/ungrant all`."),
        );
        return Some(GrantCommandOutcome { set_owner_open_id, changes, reply: outcome_reply });
    }

    let mut scope = if binding.is_some() {
        FeishuCollaboratorScope::Topic
    } else if !msg.chat_id.is_empty() && msg.chat_type != "p2p" {
        FeishuCollaboratorScope::Chat
    } else {
        FeishuCollaboratorScope::Global
    };
    let mut quota: Option<i64> = None;
    let mut duration_seconds: Option<f64> = None;
    for token in &args {
        let lower = token.to_lowercase();
        if is_wildcard_token(token) || token.starts_with("ou_") {
            continue;
        }
        match lower.as_str() {
            "global" | "全局" => {
                scope = FeishuCollaboratorScope::Global;
                continue;
            }
            "chat" | "group" | "本群" => {
                scope = FeishuCollaboratorScope::Chat;
                continue;
            }
            "topic" | "thread" | "本话题" => {
                if binding.is_some() {
                    scope = FeishuCollaboratorScope::Topic;
                }
                continue;
            }
            _ => {}
        }
        if duration_seconds.is_none() {
            if let Some(seconds) = parse_duration_seconds(token) {
                duration_seconds = Some(seconds);
                continue;
            }
        }
        if quota.is_none() {
            if let Some(q) = parse_message_quota(token) {
                quota = Some(q);
                continue;
            }
        }
    }

    let effective_chat_id = if !msg.chat_id.is_empty() {
        msg.chat_id.clone()
    } else {
        binding.map(|b| b.chat_id().to_string()).unwrap_or_default()
    };
    let expires_at = duration_seconds.map(|s| now + chrono::Duration::milliseconds((s * 1000.0).round() as i64));
    let owner_open_id = effective_owner_open_id(&settings);
    let is_topic = scope == FeishuCollaboratorScope::Topic;
    let target_chat = if scope == FeishuCollaboratorScope::Global { String::new() } else { effective_chat_id };
    let target_block = if is_topic { binding.map(|b| b.block_id().to_string()) } else { None };

    for (open_id, name) in targets.iter().filter(|(id, _)| *id != owner_open_id) {
        // The grant this one replaces: same person, scope, chat and session.
        for existing in &current {
            if existing.grantee_open_id == *open_id
                && existing.scope == scope
                && existing.chat_id == target_chat
                && existing.block_id == target_block
                && !changes.removed_ids.contains(&existing.id)
            {
                changes.removed_ids.push(existing.id.clone());
            }
        }
        let mut grant = NewGrant::new(open_id.clone(), name.clone(), scope).chat(target_chat.clone()).created(now);
        if is_topic {
            if let Some(b) = binding {
                grant = grant.root_message(b.root_message_id()).block(b.block_id());
            }
        }
        grant.remaining_messages = quota;
        grant.expires_at = expires_at;
        let grant = grant.build();
        changes.added.retain(|g| g.id != grant.id);
        changes.added.push(grant);
    }

    let target_summary = targets
        .iter()
        .map(|(id, name)| if name.is_empty() { id.as_str() } else { name.as_str() })
        .collect::<Vec<_>>()
        .join(", ");
    let quota_desc = match quota {
        Some(q) => lf!("%d message(s)", q),
        None => l("Unlimited messages"),
    };
    let duration_desc = match duration_seconds {
        Some(s) => lf!("%d min", ((s / 60.0).round() as i64).max(1)),
        None => l("Until revoked"),
    };
    let confirm_markdown = [
        format!("✅ **{}**", escape_markdown_inline(&target_summary)),
        format!(
            "<font color='grey'>{}: {} · {}: {} · {}: {}",
            l("Scope"),
            scope.description(),
            l("Quota"),
            quota_desc,
            l("Duration"),
            duration_desc
        ),
        format!(
            "{}</font>",
            l("Allowed: reply in bound thread & view read-only web terminal. Blocked: new sessions, agent relay, shell write.")
        ),
    ]
    .join("\n");
    let outcome_reply = reply(l("Granted Collaborator (L1)"), "L1".to_string(), "green", confirm_markdown);
    Some(GrantCommandOutcome { set_owner_open_id, changes, reply: outcome_reply })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::auth::{matching_collaborator_grant, TopicBindingRef};
    use crate::bridge::grants::FeishuGrantStore;
    use crate::inbound::FeishuMessageMention;
    use chrono::TimeZone;

    const OWNER: &str = "ou_owner_locked";
    const GROUP: &str = "oc_group_perm";

    fn now() -> DateTime<Utc> {
        Utc.timestamp_opt(1_800_000_000, 0).unwrap()
    }

    fn settings() -> FeishuAuthSettings {
        FeishuAuthSettings {
            owner_open_id: OWNER.into(),
            target_id: GROUP.into(),
            allow_inbound_control: true,
            ..Default::default()
        }
    }

    fn bot() -> BotIdentity {
        BotIdentity::new(Some("ou_fugue_bot"), Some("Fugue"))
    }

    fn binding() -> TopicBindingRef {
        TopicBindingRef {
            block_id: "block:pane-1".into(),
            chat_id: GROUP.into(),
            root_message_id: "om_root".into(),
            other_message_ids: vec!["om_stream".into()],
        }
    }

    fn mention(open_id: &str, name: &str) -> FeishuMessageMention {
        FeishuMessageMention { key: "@_user_1".into(), open_id: open_id.into(), name: name.into() }
    }

    fn message(text: &str, mentions: Vec<FeishuMessageMention>, in_topic: bool) -> FeishuInboundMessage {
        FeishuInboundMessage {
            event_id: "evt".into(),
            message_id: "om_cmd".into(),
            root_id: in_topic.then(|| "om_root".to_string()),
            parent_id: in_topic.then(|| "om_root".to_string()),
            chat_id: GROUP.into(),
            chat_type: "group".into(),
            sender_open_id: OWNER.into(),
            sender_type: "user".into(),
            message_type: "text".into(),
            text: text.into(),
            mentions: mentions.iter().map(|m| m.open_id.clone()).filter(|id| !id.is_empty()).collect(),
            mention_details: mentions,
            ..Default::default()
        }
    }

    fn run(
        store: &mut FeishuGrantStore,
        msg: &FeishuInboundMessage,
        binding: Option<&dyn TopicBindingView>,
        settings: &FeishuAuthSettings,
        at: DateTime<Utc>,
    ) -> GrantCommandOutcome {
        let grants = store.grants().to_vec();
        let outcome = handle_collaborator_command(&GrantCommandInput {
            text: msg.text.trim(),
            msg,
            binding,
            grants: &grants,
            settings,
            bot: &bot(),
            now: at,
        })
        .expect("a command");
        store.apply(&outcome.changes);
        outcome
    }

    // FeishuBridgeSyncTests.testThreeTierPermissionModelGrantQuotaExpiryAndRevoke (grant decisions)
    #[test]
    fn grant_with_quota_and_duration_then_quota_runs_out_then_grant_and_ungrant_by_open_id() {
        let mut store = FeishuGrantStore::in_memory();
        let b = binding();
        let settings = settings();

        // `/grant @Alice 2 1h` in the session's topic.
        let grant_msg = message("/grant 2 1h", vec![mention("ou_alice", "Alice")], true);
        let outcome = run(&mut store, &grant_msg, Some(&b), &settings, now());
        assert_eq!(outcome.set_owner_open_id, None);
        assert_eq!(store.grants().len(), 1);
        let alice = &store.grants()[0];
        assert_eq!(alice.grantee_open_id, "ou_alice");
        assert_eq!(alice.grantee_name, "Alice");
        assert_eq!(alice.remaining_messages, Some(2));
        assert_eq!(alice.scope, FeishuCollaboratorScope::Topic);
        assert_eq!(alice.chat_id, GROUP);
        assert_eq!(alice.block_id.as_deref(), Some("block:pane-1"));
        assert_eq!(alice.root_message_id.as_deref(), Some("om_root"));
        assert_eq!(alice.expires_at, Some(now() + chrono::Duration::hours(1)));
        assert_eq!(alice.id, "topic:block:pane-1:ou_alice");
        assert_eq!(outcome.reply.title, l("Granted Collaborator (L1)"));
        assert_eq!(outcome.reply.tag_text, "L1");
        assert_eq!(outcome.reply.tag_color, "green");
        assert_eq!(outcome.reply.mention_open_id.as_deref(), Some(OWNER), "a reply in a topic mentions the sender");
        assert_eq!(
            outcome.reply.body_markdown,
            format!(
                "✅ **Alice**\n<font color='grey'>{}: {} · {}: {} · {}: {}\n{}</font>",
                l("Scope"),
                l("This thread"),
                l("Quota"),
                lf!("%d message(s)", 2),
                l("Duration"),
                lf!("%d min", 60),
                l("Allowed: reply in bound thread & view read-only web terminal. Blocked: new sessions, agent relay, shell write.")
            )
        );

        // Alice's two prompts use up the quota; the third finds no grant.
        for left in [1, 0] {
            let found = matching_collaborator_grant(store.grants(), "ou_alice", Some(GROUP), Some(&b), now()).unwrap().id.clone();
            assert_eq!(store.consume_quota(&found), Some(left));
        }
        assert!(store.grants().is_empty(), "an exhausted grant is pruned");
        assert!(matching_collaborator_grant(store.grants(), "ou_alice", Some(GROUP), Some(&b), now()).is_none());

        // `/grant ou_bob_collab`, then `/ungrant ou_bob_collab`.
        run(&mut store, &message("/grant ou_bob_collab", vec![], true), Some(&b), &settings, now());
        assert_eq!(store.grants().len(), 1);
        assert_eq!(store.grants()[0].grantee_name, "ou_bob_collab");
        assert_eq!(store.grants()[0].remaining_messages, None);
        let revoked = run(&mut store, &message("/ungrant ou_bob_collab", vec![], true), Some(&b), &settings, now());
        assert!(store.grants().is_empty(), "/ungrant revokes at once");
        assert_eq!(revoked.reply.title, l("Collaborator Access Revoked"));
        assert_eq!(revoked.reply.tag_text, l("Revoked"));
        assert_eq!(revoked.reply.tag_color, "neutral");
        assert_eq!(revoked.reply.body_markdown, lf!("Revoked %d collaborator grant(s).", 1));
    }

    #[test]
    fn granting_again_replaces_the_grant_and_never_grants_the_owner() {
        let mut store = FeishuGrantStore::in_memory();
        let b = binding();
        let settings = settings();
        run(&mut store, &message("/grant 5", vec![mention("ou_alice", "Alice")], true), Some(&b), &settings, now());
        run(&mut store, &message("/grant 30m", vec![mention("ou_alice", "Alice")], true), Some(&b), &settings, now());
        assert_eq!(store.grants().len(), 1);
        assert_eq!(store.grants()[0].remaining_messages, None);
        assert_eq!(store.grants()[0].expires_at, Some(now() + chrono::Duration::minutes(30)));

        let owner_too = run(
            &mut store,
            &message("/grant", vec![mention(OWNER, "Me"), mention("ou_bob", "Bob")], true),
            Some(&b),
            &settings,
            now(),
        );
        let grantees: Vec<_> = store.grants().iter().map(|g| g.grantee_open_id.as_str()).collect();
        assert_eq!(grantees, ["ou_alice", "ou_bob"], "the owner is skipped");
        assert!(owner_too.reply.body_markdown.starts_with("✅ **Me, Bob**"), "but still named in the summary");
    }

    #[test]
    fn scope_words_wildcards_and_the_default_scope() {
        let b = binding();
        let settings = settings();

        // Outside a topic, in a group: the group by default.
        let mut store = FeishuGrantStore::in_memory();
        let outcome = run(&mut store, &message("/grant all 10次 2h", vec![], false), None, &settings, now());
        let g = &store.grants()[0];
        assert_eq!((g.grantee_open_id.as_str(), g.scope, g.chat_id.as_str()), ("*", FeishuCollaboratorScope::Chat, GROUP));
        assert_eq!(g.grantee_name, l("All group members"));
        assert_eq!(g.remaining_messages, Some(10));
        assert_eq!(g.root_message_id, None);
        assert_eq!(g.block_id, None);
        assert_eq!(outcome.reply.mention_open_id, None, "no topic, no mention");

        // `global` drops the chat; `topic` outside a topic is ignored.
        let mut store = FeishuGrantStore::in_memory();
        run(&mut store, &message("/grant topic global", vec![mention("ou_a", "A")], false), None, &settings, now());
        assert_eq!(store.grants()[0].scope, FeishuCollaboratorScope::Global);
        assert_eq!(store.grants()[0].chat_id, "");
        assert_eq!(store.grants()[0].id, "global:all:ou_a");
        let mut store = FeishuGrantStore::in_memory();
        run(&mut store, &message("/grant topic", vec![mention("ou_a", "A")], false), None, &settings, now());
        assert_eq!(store.grants()[0].scope, FeishuCollaboratorScope::Chat);

        // In a topic, `本群` widens to the group.
        let mut store = FeishuGrantStore::in_memory();
        run(&mut store, &message("/grant 本群", vec![mention("ou_a", "A")], true), Some(&b), &settings, now());
        assert_eq!(store.grants()[0].scope, FeishuCollaboratorScope::Chat);
        assert_eq!(store.grants()[0].block_id, None);

        // A direct message: everywhere.
        let mut store = FeishuGrantStore::in_memory();
        let mut dm = message("/grant ou_carol", vec![], false);
        dm.chat_type = "p2p".into();
        dm.chat_id = "oc_p2p".into();
        run(&mut store, &dm, None, &settings, now());
        assert_eq!(store.grants()[0].scope, FeishuCollaboratorScope::Global);
    }

    #[test]
    fn grant_without_anyone_shows_usage_and_the_bot_is_not_a_target() {
        let mut store = FeishuGrantStore::in_memory();
        let outcome = run(
            &mut store,
            &message("/grant 5", vec![mention("ou_fugue_bot", "Fugue")], true),
            Some(&binding()),
            &settings(),
            now(),
        );
        assert!(store.grants().is_empty());
        assert_eq!(outcome.reply.title, l("Grant Collaborator Access"));
        assert_eq!(outcome.reply.tag_text, l("Usage"));
        assert_eq!(outcome.reply.tag_color, "blue");
        assert!(outcome.changes.is_empty());
        // `ou_` alone is not an open id.
        let outcome = run(&mut store, &message("/grant ou_", vec![], false), None, &settings(), now());
        assert_eq!(outcome.reply.tag_text, l("Usage"));
    }

    #[test]
    fn ungrant_all_removes_the_sessions_or_the_groups_or_every_grant() {
        let b = binding();
        let settings = settings();
        let seed = || {
            let mut store = FeishuGrantStore::in_memory();
            store.replace_all(vec![
                NewGrant::new("ou_a", "", FeishuCollaboratorScope::Topic).chat(GROUP).root_message("om_root").block("block:pane-1").build(),
                NewGrant::new("ou_b", "", FeishuCollaboratorScope::Topic).chat(GROUP).root_message("om_other").block("block:pane-2").build(),
                NewGrant::new("ou_c", "", FeishuCollaboratorScope::Chat).chat(GROUP).build(),
                NewGrant::new("ou_d", "", FeishuCollaboratorScope::Chat).chat("oc_elsewhere").build(),
                NewGrant::new("ou_a", "", FeishuCollaboratorScope::Global).build(),
            ]);
            store
        };
        let left = |store: &FeishuGrantStore| store.grants().iter().map(|g| g.id.clone()).collect::<Vec<_>>();

        let mut store = seed();
        let outcome = run(&mut store, &message("/ungrant all", vec![], true), Some(&b), &settings, now());
        assert_eq!(outcome.reply.body_markdown, lf!("Revoked %d collaborator grant(s).", 1));
        assert!(!left(&store).contains(&"topic:block:pane-1:ou_a".to_string()));
        assert_eq!(store.grants().len(), 4);

        let mut store = seed();
        run(&mut store, &message("/revoke *", vec![], false), None, &settings, now());
        assert_eq!(left(&store), ["chat:oc_elsewhere:ou_d", "global:all:ou_a"], "the group's grants go");

        let mut store = seed();
        let mut dm = message("/ungrant 全群", vec![], false);
        dm.chat_type = "p2p".into();
        run(&mut store, &dm, None, &settings, now());
        assert!(store.grants().is_empty(), "from a direct message, every grant goes");

        // Naming someone in a topic removes their grant for this session and their wider ones.
        let mut store = seed();
        run(&mut store, &message("/ungrant", vec![mention("ou_a", "A")], true), Some(&b), &settings, now());
        assert_eq!(left(&store), ["topic:block:pane-2:ou_b", "chat:oc_group_perm:ou_c", "chat:oc_elsewhere:ou_d"]);
        let mut store = seed();
        run(&mut store, &message("/ungrant ou_b", vec![], true), Some(&b), &settings, now());
        assert_eq!(store.grants().len(), 5, "ou_b's grant is another session's");
    }

    #[test]
    fn grants_lists_the_grants_in_force_and_prunes_the_rest() {
        let mut store = FeishuGrantStore::in_memory();
        store.replace_all(vec![
            NewGrant::new("ou_a", "Alice", FeishuCollaboratorScope::Topic).block("block:pane-1").remaining(2).build(),
            NewGrant::new("ou_x", "Expired", FeishuCollaboratorScope::Global).expires(now()).build(),
        ]);
        let outcome = run(&mut store, &message("/grant list", vec![], true), Some(&binding()), &settings(), now());
        assert_eq!(outcome.changes.removed_ids, ["global:all:ou_x"]);
        assert_eq!(store.grants().len(), 1);
        assert_eq!(outcome.reply.title, l("Collaborator Grants"));
        assert_eq!(outcome.reply.tag_text, "1");
        assert_eq!(outcome.reply.tag_color, "blue");
        assert_eq!(outcome.reply.body_markdown, store.grants()[0].list_line(now()));

        let empty = run(&mut FeishuGrantStore::in_memory(), &message("/grants", vec![], false), None, &settings(), now());
        assert_eq!(empty.reply.tag_text, "0");
        assert!(empty.reply.body_markdown.starts_with("<font color='grey'>"));
    }

    #[test]
    fn with_no_owner_recorded_the_sender_becomes_it() {
        let mut store = FeishuGrantStore::in_memory();
        let unowned = FeishuAuthSettings { target_id: GROUP.into(), ..Default::default() };
        let outcome = run(&mut store, &message("/grant", vec![mention(OWNER, "Me")], true), Some(&binding()), &unowned, now());
        assert_eq!(outcome.set_owner_open_id.as_deref(), Some(OWNER));
        assert!(store.grants().is_empty(), "the new owner is not granted");
        assert_eq!(handle_collaborator_command(&GrantCommandInput {
            text: "  ",
            msg: &message("", vec![], false),
            binding: None,
            grants: &[],
            settings: &settings(),
            bot: &bot(),
            now: now(),
        }), None);
    }
}
