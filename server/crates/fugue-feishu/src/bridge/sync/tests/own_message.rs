//! A message the agent sends itself in the middle of a turn (`fugue feishu send` into its own
//! topic or flat group), and a turn that goes on after it waited for the user. Ported from the
//! app's `FeishuBridgeFinishedTurnTests` (`testProactiveSend…`,
//! `testNonAskBlockedResumeRearmsCompletionNotificationOnSameTailCard`).

use super::next_card::{agent_at, at_owner, exchange};
use super::*;
use crate::bridge::messenger::MessageTarget;
use crate::bridge::proactive::TargetResolution;

/// What is on Feishu now, oldest first: `(id, card)` of every message not recalled, as last
/// updated, roots left out.
pub(super) fn standing(feishus: &[&Feishu]) -> Vec<(String, String)> {
    let mut cards: Vec<(String, String)> = Vec::new();
    for sent in feishus.iter().flat_map(|f| f.sent()) {
        match sent {
            Sent::Reply { id, card, .. } | Sent::Post { id, card, .. } => cards.push((id, card.to_string())),
            Sent::Patch { id, card } => {
                if let Some(shown) = cards.iter_mut().find(|(i, _)| *i == id) {
                    shown.1 = card.to_string();
                }
            }
            Sent::Delete { id } => cards.retain(|(i, _)| *i != id),
            _ => {}
        }
    }
    cards
}

pub(super) fn recalled(feishus: &[&Feishu]) -> Vec<String> {
    let sent = feishus.iter().flat_map(|f| f.sent());
    sent.filter_map(|s| match s { Sent::Delete { id } => Some(id), _ => None }).collect()
}

/// The agent runs `fugue feishu send` in its terminal; the message's id.
async fn agent_sends(svc: &Arc<FeishuService>, args: Value) -> String {
    let reply = svc.handle_feishu_cli("send", &args, Some(BLOCK)).await.expect("sent");
    reply["message_id"].as_str().expect("its id").to_string()
}

/// A turn on a prompt from Feishu that has written "Looking into it." so far, and its card.
async fn working_turn(fx: &Fx) -> (String, Vec<fugue_conversations::dual_track::TranscriptTurn>) {
    deliver_prompt(fx, "write the report").await;
    let turns = exchange(1, "write the report", "Looking into it.");
    agent_at(fx, &turns, Phase::Working, 1);
    fx.svc.sync_tick().await;
    (binding(fx).unwrap().streaming_message_id, turns)
}

async fn the_turn_goes_on(fx: &Fx, svc: &FeishuService, turns: &mut [fugue_conversations::dual_track::TranscriptTurn], more: &str, phase: Phase) {
    let last = turns.last_mut().unwrap();
    last.text = format!("{}\n\n{more}", last.text);
    agent_at(fx, turns, phase, 1);
    svc.sync_tick().await;
}

/// In a topic and in a flat group, with finished cards sent again or not, the server restarted
/// right after the message or not: what the agent wrote before its message stays above it, what
/// it writes after it goes below it, and the end of the turn alerts there.
#[tokio::test]
async fn a_message_the_agent_sends_stays_between_what_it_wrote_before_and_after() {
    for flat in [false, true] {
        for repost in [false, true] {
            for restart in [false, true] {
                let case = format!("flat={flat} repost={repost} restart={restart}");
                let layout = if flat { "flat" } else { "topic" };
                let fx = fixture_with(json!({ "repost_finished_turn_cards": repost, "group_session_layout": layout }));
                fx.svc.replace_config_quietly(FeishuConfigDto {
                    receive_id: "oc_team".into(),
                    receive_id_type: "chat_id".into(),
                    ..fx.svc.get_config()
                });
                if flat {
                    fx.svc.topics.write().set_group_binding("oc_team", "Team", BLOCK, Utc::now());
                }
                let b = bound(&fx).await;
                assert_eq!(b.layout_for_root(&b.root_message_id) == SessionLayout::Flat, flat, "{case}");
                let (before, mut turns) = working_turn(&fx).await;

                // Written right before the message, and not looked at yet.
                turns[1].text += "\n\nThe report is ready.";
                agent_at(&fx, &turns, Phase::Working, 1);
                let message = agent_sends(&fx.svc, json!({ "title": "Report", "text": "All numbers are up." })).await;

                let (svc, feishu) = if restart {
                    restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>)
                } else {
                    (Arc::clone(&fx.svc), Arc::clone(&fx.feishu))
                };
                the_turn_goes_on(&fx, &svc, &mut turns, "Pushing it.", Phase::Working).await;
                the_turn_goes_on(&fx, &svc, &mut turns, "Sent and pushed.", Phase::Done).await;
                svc.sync_tick().await;

                let feishus: &[&Feishu] = if restart { &[&fx.feishu, &feishu] } else { &[&fx.feishu] };
                let shown = standing(feishus);
                assert_eq!(shown.len(), 3, "{case}: {shown:#?}");
                assert_eq!((&shown[0].0, &shown[1].0), (&before, &message), "{case}: the card before stays above the message");
                let (above, below) = (&shown[0].1, &shown[2].1);
                assert!(above.contains("write the report") && above.contains("Looking into it.") && above.contains("The report is ready."), "{case}: {above}");
                assert!(!above.contains("Pushing it.") && !above.contains("Sent and pushed."), "{case}: {above}");
                assert!(!above.contains(">Working") && !above.contains(&at_owner()), "{case}: it is closed and alerts nobody: {above}");
                assert!(below.contains("Pushing it.") && below.contains("Sent and pushed.") && below.contains(&at_owner()), "{case}: {below}");
                assert!(!below.contains("Looking into it.") && !below.contains("The report is ready."), "{case}: only what is new: {below}");
                assert_eq!(recalled(feishus).len(), repost as usize, "{case}: only the card below is sent again");
            }
        }
    }
}

/// Several messages in one turn, with and without anything written between them.
#[tokio::test]
async fn every_message_of_a_turn_keeps_its_place() {
    let fx = fixture_with(json!({ "repost_finished_turn_cards": true }));
    bound(&fx).await;
    let (before, mut turns) = working_turn(&fx).await;
    let first = agent_sends(&fx.svc, json!({ "text": "Part one." })).await;
    let second = agent_sends(&fx.svc, json!({ "text": "Part two." })).await;
    the_turn_goes_on(&fx, &fx.svc, &mut turns, "One part is left.", Phase::Working).await;
    let between = binding(&fx).unwrap().streaming_message_id;
    let third = agent_sends(&fx.svc, json!({ "text": "Part three." })).await;
    the_turn_goes_on(&fx, &fx.svc, &mut turns, "That was all.", Phase::Done).await;
    let shown = standing(&[&fx.feishu]);
    let ids: Vec<&String> = shown.iter().map(|(id, _)| id).collect();
    assert_eq!(ids[..5], [&before, &first, &second, &between, &third], "{shown:#?}");
    assert_eq!(shown.len(), 6, "{shown:#?}");
    assert!(shown[3].1.contains("One part is left.") && !shown[3].1.contains("That was all."), "{}", shown[3].1);
    assert!(shown[5].1.contains("That was all.") && shown[5].1.contains(&at_owner()), "{}", shown[5].1);
}

/// `testProactiveSendToExternalChatDoesNotSplitBoundTopicTurnCard`, and a message to the topic's
/// own group outside the topic, or into another topic: the turn goes on in its card.
#[tokio::test]
async fn a_message_sent_elsewhere_leaves_the_card_open() {
    for args in [
        json!({ "text": "Elsewhere.", "chat_id": "oc_other" }),
        json!({ "text": "Elsewhere.", "open_id": "ou_someone" }),
        json!({ "text": "Elsewhere.", "top_level": true }),
        json!({ "text": "Elsewhere.", "reply_to": "om_another_topic" }),
        json!({ "text": "Elsewhere.", "reply_to": "om_earlier_root" }),
    ] {
        let fx = fixture_with(json!({ "repost_finished_turn_cards": true }));
        let mut b = bound(&fx).await;
        // The topic was in another group once.
        b.record_root_thread("om_earlier_root", Some("oc_other"), Some("group"), SessionLayout::Topic);
        fx.svc.topics.write().set_binding(b);
        let (card, mut turns) = working_turn(&fx).await;
        agent_sends(&fx.svc, args.clone()).await;
        assert_eq!(binding(&fx).unwrap().streaming_message_id, card, "{args}");
        the_turn_goes_on(&fx, &fx.svc, &mut turns, "Done here.", Phase::Done).await;
        assert_eq!(recalled(&[&fx.feishu]), vec![card], "{args}: sent again as usual");
        let shown = standing(&[&fx.feishu]);
        let last = &shown.last().unwrap().1;
        assert!(last.contains("Looking into it.") && last.contains("Done here.") && last.contains(&at_owner()), "{args}: {last}");
    }
}

/// `testProactiveSendFollowedByImmediateStopWithoutOutputDoesNotPostEmptyPlaceholderCard`: the
/// message was the last thing the turn said, and no empty card follows it. What the agent writes
/// after all still gets a card.
#[tokio::test]
async fn a_turn_that_ends_with_its_message_posts_nothing_more() {
    for restart in [false, true] {
        let fx = fixture_with(json!({ "repost_finished_turn_cards": true }));
        bound(&fx).await;
        let (before, mut turns) = working_turn(&fx).await;
        let message = agent_sends(&fx.svc, json!({ "text": "All done." })).await;
        let (svc, feishu) = if restart {
            restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>)
        } else {
            (Arc::clone(&fx.svc), Arc::clone(&fx.feishu))
        };
        for phase in [Phase::Working, Phase::Done, Phase::Done] {
            agent_at(&fx, &turns, phase, 1);
            svc.sync_tick().await;
        }
        let feishus: &[&Feishu] = if restart { &[&fx.feishu, &feishu] } else { &[&fx.feishu] };
        let ids: Vec<String> = standing(feishus).into_iter().map(|(id, _)| id).collect();
        assert_eq!(ids, vec![before, message], "restart={restart}");
        let b = svc.topics.read().binding(BLOCK).cloned().unwrap();
        assert_eq!((b.pending_completion_notify_open_id, b.activity_state), (None, TopicActivityState::Done), "restart={restart}");

        the_turn_goes_on(&fx, &svc, &mut turns, "One more thing.", Phase::Done).await;
        let shown = standing(feishus);
        assert_eq!(shown.len(), 3, "restart={restart}: {shown:#?}");
        assert!(shown[2].1.contains("One more thing.") && !shown[2].1.contains("Looking into it."), "{}", shown[2].1);
    }
}

/// `testBackgroundTaskNotificationWakeupWithProactiveSend…`: the turn before was over, background
/// work woke the agent, and it sends its report before or after the server looked again. The
/// finished card stays as it is, and what the agent wrote before the report is not lost.
#[tokio::test]
async fn a_message_after_a_finished_turn_leaves_its_card_alone() {
    for looked in [false, true] {
        for wrote in [false, true] {
            let case = format!("looked={looked} wrote={wrote}");
            let fx = fixture_with(json!({ "repost_finished_turn_cards": true }));
            bound(&fx).await;
            let (_, mut turns) = working_turn(&fx).await;
            the_turn_goes_on(&fx, &fx.svc, &mut turns, "Waiting for the audit.", Phase::Done).await;
            let finished = binding(&fx).unwrap().streaming_message_id;
            fx.feishu.clear();

            if wrote {
                turns[1].text += "\n\nThe audit is through.";
            }
            agent_at(&fx, &turns, Phase::Working, 2);
            if looked {
                fx.svc.sync_tick().await;
            }
            let report = agent_sends(&fx.svc, json!({ "text": "The report." })).await;
            turns[1].text += "\n\nSent the report.";
            for phase in [Phase::Working, Phase::Done] {
                agent_at(&fx, &turns, phase, 2);
                fx.svc.sync_tick().await;
            }
            assert!(fx.feishu.patches_of(&finished).is_empty() && !recalled(&[&fx.feishu]).contains(&finished), "{case}: {:?}", fx.feishu.sent());
            let shown = standing(&[&fx.feishu]);
            assert_eq!(shown.len(), 2 + wrote as usize, "{case}: {shown:#?}");
            if wrote {
                assert!(shown[0].1.contains("The audit is through.") && !shown[0].1.contains(&at_owner()), "{case}: {}", shown[0].1);
            }
            assert_eq!(shown[wrote as usize].0, report, "{case}");
            let last = &shown.last().unwrap().1;
            assert!(last.contains("Sent the report.") && last.contains(&at_owner()), "{case}: {last}");
            assert!(!last.contains("Waiting for the audit.") && !last.contains("The audit is through."), "{case}: {last}");
        }
    }
}

/// A message sent once the turn is over (a hook of the user's, a script): its card is finished.
#[tokio::test]
async fn a_message_after_the_end_changes_nothing() {
    let fx = fixture_with(json!({ "repost_finished_turn_cards": true }));
    bound(&fx).await;
    let (_, mut turns) = working_turn(&fx).await;
    turns[1].text += "\n\nAll done.";
    agent_at(&fx, &turns, Phase::Done, 1);
    let message = agent_sends(&fx.svc, json!({ "text": "Turn over." })).await;
    fx.svc.sync_tick().await;
    let shown = standing(&[&fx.feishu]);
    assert_eq!(shown.len(), 2, "{shown:#?}");
    assert!(shown[0].1.contains("All done.") && shown[0].1.contains(&at_owner()), "its end alerted before the message: {}", shown[0].1);
    assert_eq!(shown[1].0, message);
}

/// The agent asks for an approval after its message: that is asked below it.
#[tokio::test]
async fn an_approval_after_the_message_is_asked_below_it() {
    let fx = fixture();
    bound(&fx).await;
    let (_, turns) = working_turn(&fx).await;
    let message = agent_sends(&fx.svc, json!({ "text": "Part one." })).await;
    agent_at(&fx, &turns, Phase::Blocked, 1);
    fx.svc.sync_tick().await;
    let shown = standing(&[&fx.feishu]);
    assert_eq!((shown.len(), &shown[1].0), (3, &message), "{shown:#?}");
    assert!(shown[2].1.contains("Waiting for you") && shown[2].1.contains(&at_owner()), "{}", shown[2].1);
}

/// Something else in the terminal sends a message while the agent waits for the user: the card
/// that asks goes on asking, and nobody is asked twice.
#[tokio::test]
async fn a_message_while_the_agent_waits_leaves_the_card_that_asks() {
    let fx = fixture();
    bound(&fx).await;
    let (card, turns) = working_turn(&fx).await;
    agent_at(&fx, &turns, Phase::Blocked, 1);
    fx.svc.sync_tick().await;
    agent_sends(&fx.svc, json!({ "text": "Backup finished." })).await;
    fx.svc.sync_tick().await;
    let shown = standing(&[&fx.feishu]);
    assert_eq!(shown.len(), 2, "{shown:#?}");
    assert!(shown[0].0 == card && shown[0].1.contains("Waiting for you"), "{}", shown[0].1);
}

/// Feishu refuses the card's latest text: it stays open, so nothing of it is lost.
#[tokio::test]
async fn a_card_that_could_not_take_its_text_is_not_closed() {
    let fx = fixture();
    bound(&fx).await;
    let (card, mut turns) = working_turn(&fx).await;
    turns[1].text += "\n\nThe report is ready.";
    agent_at(&fx, &turns, Phase::Working, 1);
    fx.feishu.fail_patches(&card, Some(1), RATE_LIMITED);
    agent_sends(&fx.svc, json!({ "text": "The report." })).await;
    expire_backoff(&fx);
    the_turn_goes_on(&fx, &fx.svc, &mut turns, "Sent.", Phase::Done).await;
    let all: String = standing(&[&fx.feishu]).into_iter().map(|(_, card)| card).collect();
    assert!(all.contains("The report is ready.") && all.contains("Sent."), "{all}");
}

/// `testTargetsBoundConversationPrecision` for a flat group: named, or by a reply to one of its
/// cards, it is the same place.
#[tokio::test]
async fn in_a_flat_group_every_message_to_it_is_among_the_cards() {
    let fx = fixture_with(json!({ "group_session_layout": "flat" }));
    fx.svc.topics.write().set_group_binding("oc_team", "Team", BLOCK, Utc::now());
    let b = bound(&fx).await;
    let among = |chat: Option<&str>, reply: Option<&str>| {
        let to = fx.svc.resolve_send_target(chat, None, reply, false, Some(BLOCK)).unwrap();
        fx.svc.sends_among_cards(BLOCK, &to)
    };
    assert!(among(None, None) && among(Some("oc_team"), None) && among(Some("oc_team"), Some("om_someones")));
    assert!(!among(Some("oc_other"), None) && !among(None, Some("om_someones")));
    let card = MessageTarget::Reply { message_id: b.streaming_message_id, in_thread: false };
    assert!(fx.svc.sends_among_cards(BLOCK, &TargetResolution { target: card, resolved_chat_id: None, resolved_receive_id_type: None }));
    assert!(!fx.svc.sends_among_cards("block:none", &fx.svc.resolve_send_target(None, None, None, false, None).unwrap()));
}

/// With the bridge off a message still goes out, and no card is touched.
#[tokio::test]
async fn with_the_bridge_off_no_card_is_touched() {
    let fx = fixture();
    bound(&fx).await;
    let (_, mut turns) = working_turn(&fx).await;
    turns[1].text += "\n\nThe report is ready.";
    agent_at(&fx, &turns, Phase::Working, 1);
    fx.svc.replace_config_quietly(FeishuConfigDto { enabled: false, ..fx.svc.get_config() });
    fx.feishu.clear();
    let message = agent_sends(&fx.svc, json!({ "text": "Part one." })).await;
    assert!(matches!(fx.feishu.sent().as_slice(), [Sent::Reply { id, .. }] if *id == message), "{:?}", fx.feishu.sent());
}

/// A record that ends in lines that change with it (the agent's own summary of its work): what is
/// above the message is not sent again below it.
#[tokio::test]
async fn a_changing_last_line_of_the_record_does_not_repeat_the_turn() {
    let fx = fixture();
    bound(&fx).await;
    let (_, mut turns) = working_turn(&fx).await;
    let look = |turns: &[fugue_conversations::dual_track::TranscriptTurn], trailer: &str, phase: Phase| {
        let reading = TrackAReading { trailer: vec![String::new(), trailer.into()], ..record("claude:s1", turns.to_vec()) };
        fx.track_a.0.lock().insert(BLOCK.into(), reading);
        fx.bridge.set_phase(BLOCK, phase, 1);
    };
    look(&turns, "  1 file changed", Phase::Working);
    agent_sends(&fx.svc, json!({ "text": "Part one." })).await;
    turns[1].text += "\n\nPushed.";
    look(&turns, "  2 files changed", Phase::Done);
    fx.svc.sync_tick().await;
    let shown = standing(&[&fx.feishu]);
    let below = &shown.last().unwrap().1;
    assert!(shown.len() == 3 && below.contains("Pushed.") && !below.contains("Looking into it."), "{shown:#?}");
}

/// The messages are the topic's own, as its cards are (`appendHistoricalCardID` in the app): a
/// message that replies to one belongs to the terminal, and one the agent sends in reply to its
/// own goes among the cards. Also after a restart, and whatever the agent did when it sent them.
#[tokio::test]
async fn a_message_the_agent_sent_belongs_to_its_topic() {
    for phase in [Phase::Working, Phase::Done] {
        let fx = fixture_with(json!({ "group_session_layout": "flat" }));
        fx.svc.topics.write().set_group_binding("oc_team", "Team", BLOCK, Utc::now());
        bound(&fx).await;
        let (_, mut turns) = working_turn(&fx).await;
        agent_at(&fx, &turns, phase, 1);
        let first = agent_sends(&fx.svc, json!({ "text": "Part one." })).await;
        let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
        for topics in [&fx.svc.topics, &svc.topics] {
            assert_eq!(topics.read().find_binding_matching(&[&first]).map(|b| b.block_id.clone()).as_deref(), Some(BLOCK), "{phase:?}");
        }
        turns[1].text += "\n\nOne part is left.";
        agent_at(&fx, &turns, Phase::Working, if phase == Phase::Done { 2 } else { 1 });
        svc.sync_tick().await;
        let between = svc.topics.read().binding(BLOCK).unwrap().streaming_message_id.clone();
        agent_sends(&svc, json!({ "text": "Part two.", "reply_to": first })).await;
        assert!(feishu.patches_of(&between).pop().is_some_and(|c| c.contains("One part is left.") && !c.contains(">Working")), "{phase:?}: closed above it: {:?}", feishu.sent());
    }
}

// MARK: - A turn that waited for the user

fn alerts(fx: &Fx) -> usize {
    fx.feishu.replies().iter().filter(|(_, _, card)| card.to_string().contains(&at_owner())).count()
}

/// `testNonAskBlockedResumeRearmsCompletionNotificationOnSameTailCard`: with finished cards sent
/// again, the wait alerts once, and the end of the turn alerts again, also when the server
/// restarted while the agent waited or the turn ended right after the answer.
#[tokio::test]
async fn a_turn_that_waited_for_the_user_alerts_again_at_its_end() {
    for restart in [false, true] {
        for seen_working in [false, true] {
            let case = format!("restart={restart} seen_working={seen_working}");
            let fx = fixture_with(json!({ "repost_finished_turn_cards": true }));
            bound(&fx).await;
            let (_, mut turns) = working_turn(&fx).await;
            for _ in 0..3 {
                agent_at(&fx, &turns, Phase::Blocked, 1);
                fx.svc.sync_tick().await;
            }
            assert_eq!(alerts(&fx), 1, "{case}: the wait alerts once");
            let asked = binding(&fx).unwrap().streaming_message_id;
            let (svc, feishu) = if restart {
                restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>)
            } else {
                (Arc::clone(&fx.svc), Arc::clone(&fx.feishu))
            };
            if seen_working {
                agent_at(&fx, &turns, Phase::Working, 1);
                svc.sync_tick().await;
            }
            for _ in 0..2 {
                turns[1].text = "Looking into it.\n\nFixed.".into();
                agent_at(&fx, &turns, Phase::Done, 1);
                svc.sync_tick().await;
            }
            let feishus: &[&Feishu] = if restart { &[&fx.feishu, &feishu] } else { &[&fx.feishu] };
            let shown = standing(feishus);
            assert_eq!(shown.len(), 1, "{case}: {shown:#?}");
            assert!(shown[0].0 != asked && recalled(feishus).contains(&asked), "{case}: it goes out again: {shown:#?}");
            assert!(shown[0].1.contains("Fixed.") && shown[0].1.contains(&at_owner()) && shown[0].1.contains(">Done"), "{case}: {}", shown[0].1);
            assert_eq!(recalled(feishus).len(), 2, "{case}: once for the wait, once for the end");
        }
    }
}

/// An approval turned down leaves the agent idle: the user is there, and nothing ended.
#[tokio::test]
async fn an_approval_turned_down_alerts_nobody() {
    let fx = fixture_with(json!({ "repost_finished_turn_cards": true }));
    bound(&fx).await;
    let (_, turns) = working_turn(&fx).await;
    for phase in [Phase::Blocked, Phase::Idle, Phase::Idle] {
        agent_at(&fx, &turns, phase, 1);
        fx.svc.sync_tick().await;
    }
    assert_eq!(alerts(&fx), 1);
    assert_eq!(binding(&fx).unwrap().pending_completion_notify_open_id, None);
}

/// The end tells whoever the wait told: the one who asked, not the owner, though the prompt is
/// on the card.
#[tokio::test]
async fn the_end_of_a_turn_that_waited_tells_the_one_who_asked() {
    let guest = "ou_1d8a6e6df7621556ce0d21922b676701";
    let fx = fixture_with(json!({ "repost_finished_turn_cards": true }));
    bound(&fx).await;
    fx.svc.note_prompt_delivered_to_topic(BLOCK, "write the report", Some(guest)).await;
    let mut turns = exchange(1, "write the report", "Looking into it.");
    for phase in [Phase::Working, Phase::Blocked, Phase::Working] {
        agent_at(&fx, &turns, phase, 1);
        fx.svc.sync_tick().await;
    }
    the_turn_goes_on(&fx, &fx.svc, &mut turns, "Fixed.", Phase::Done).await;
    let shown = standing(&[&fx.feishu]).pop().unwrap().1;
    assert!(shown.contains("Fixed.") && shown.contains(&format!("<at id={guest}></at>")) && !shown.contains(&at_owner()), "{shown}");
    assert_eq!(binding(&fx).unwrap().notify_open_id.as_deref(), Some(guest));
}
