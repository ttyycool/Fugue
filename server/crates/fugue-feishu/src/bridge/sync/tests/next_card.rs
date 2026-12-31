//! Which card what an agent does next goes into: a finished turn's card stays as it is, a running
//! turn goes on in its own, and what comes after gets a new one, with the server restarted in
//! between or not. `every_way_a_turn_can_follow_another` goes through all of them.

use super::*;

/// The prompt and the reply of turn `n`, as the agent's record holds them.
pub(super) fn exchange(n: usize, prompt: &str, reply: &str) -> Vec<fugue_conversations::dual_track::TranscriptTurn> {
    use fugue_conversations::dual_track::TranscriptTurnKind::{Assistant, User};
    vec![turn(&format!("u-{n}"), User, prompt), turn(&format!("a-{n}"), Assistant, reply)]
}

/// The agent's record now holds `turns`, and the server says the agent is in `phase` of `turn`.
pub(super) fn agent_at(fx: &Fx, turns: &[fugue_conversations::dual_track::TranscriptTurn], phase: Phase, turn: u64) {
    fx.track_a.0.lock().insert(BLOCK.into(), record("claude:s1", turns.to_vec()));
    fx.bridge.set_phase(BLOCK, phase, turn);
}

/// A topic after two turns typed in the terminal: the second one's card, and the record.
async fn two_finished_turns(fx: &Fx) -> (String, Vec<fugue_conversations::dual_track::TranscriptTurn>) {
    bound(fx).await;
    let mut turns = exchange(1, "first question", "First answer.");
    turns.extend(exchange(2, "second question", "Second answer."));
    for n in 1..=2 {
        agent_at(fx, &turns[..2 * n - 1], Phase::Working, n as u64);
        fx.svc.sync_tick().await;
        agent_at(fx, &turns[..2 * n], Phase::Done, n as u64);
        fx.svc.sync_tick().await;
    }
    let card = binding(fx).unwrap().streaming_message_id;
    let shown = fx.feishu.patches_of(&card).pop().unwrap();
    assert!(shown.contains("Second answer.") && shown.contains(&at_owner()), "{shown}");
    assert!(shown.contains("Segment 2"), "a prompt typed in the terminal goes on counting: {shown}");
    fx.feishu.clear();
    (card, turns)
}

pub(super) fn at_owner() -> String {
    format!("<at id={OWNER}></at>")
}

/// What the only card sent as a new message shows now.
fn the_new_card(feishu: &Feishu) -> String {
    let replies = feishu.replies();
    assert_eq!(replies.len(), 1, "one new card: {:?}", feishu.sent());
    feishu.patches_of(&replies[0].1).pop().unwrap_or(replies[0].2.to_string())
}

/// User report 2026-12-23: the server restarted right after a turn ended. Its card was emptied
/// at once, and the next prompt, typed in the terminal, then went into it: the reply was gone
/// from Feishu, and nobody was alerted, because an updated card is no new message.
#[tokio::test]
async fn a_restart_leaves_a_finished_card_as_it_is_and_the_next_prompt_gets_its_own() {
    let fx = fixture();
    let (card, mut turns) = two_finished_turns(&fx).await;
    let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
    svc.sync_tick().await;
    svc.sync_tick().await;
    assert_eq!(feishu.patches_of(&card), Vec::<String>::new(), "the restart changes nothing on it");

    turns.extend(exchange(3, "third question", "Third answer."));
    agent_at(&fx, &turns[..5], Phase::Working, 3);
    svc.sync_tick().await;
    agent_at(&fx, &turns, Phase::Done, 3);
    svc.sync_tick().await;
    assert_eq!(feishu.patches_of(&card), Vec::<String>::new(), "nor does the next turn");
    let shown = the_new_card(&feishu);
    assert!(shown.contains("third question") && shown.contains("Third answer.") && shown.contains(&at_owner()), "{shown}");
    assert!(!shown.contains("Second answer."), "{shown}");
}

/// The record is found only some passes after the restart (the lookup goes through the agent's
/// processes): the finished card is not emptied meanwhile either.
#[tokio::test]
async fn a_restart_leaves_a_finished_card_as_it_is_while_the_record_is_not_found_yet() {
    let fx = fixture();
    let (card, mut turns) = two_finished_turns(&fx).await;
    fx.track_a.0.lock().clear();
    let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
    svc.sync_tick().await;
    agent_at(&fx, &turns, Phase::Done, 2);
    svc.sync_tick().await;
    assert_eq!(feishu.sent(), vec![], "nothing is new");
    turns.extend(exchange(3, "third question", "Third answer."));
    agent_at(&fx, &turns, Phase::Done, 3);
    svc.sync_tick().await;
    assert_eq!(feishu.patches_of(&card), Vec::<String>::new());
    assert!(the_new_card(&feishu).contains("Third answer."));
}

/// The turn that was running at the restart goes on in its card and its end alerts, also when
/// it ended before the server first looked again, or its record is found only later.
#[tokio::test]
async fn a_turn_running_at_a_restart_ends_in_its_own_card() {
    for case in ["still running", "ended meanwhile", "record found later"] {
        let fx = fixture();
        let (finished, mut turns) = two_finished_turns(&fx).await;
        turns.extend(exchange(3, "third question", "Half an"));
        agent_at(&fx, &turns, Phase::Working, 3);
        fx.svc.sync_tick().await;
        let card = binding(&fx).unwrap().streaming_message_id;
        assert_ne!(card, finished);

        let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
        if case == "record found later" {
            fx.track_a.0.lock().clear();
        }
        if case != "ended meanwhile" {
            svc.sync_tick().await;
        }
        turns[5].text = "Half an answer, now whole.".into();
        agent_at(&fx, &turns, Phase::Done, 3);
        svc.sync_tick().await;
        let patches = feishu.patches_of(&card);
        assert!(patches.iter().all(|p| p.contains("third question") && p.contains("Half an")), "it is never emptied, {case}: {patches:?}");
        let shown = patches.last().unwrap();
        assert!(shown.contains("Half an answer, now whole.") && shown.contains(&at_owner()), "{case}: {shown}");
        assert!(feishu.replies().is_empty() && feishu.patches_of(&finished).is_empty(), "{:?}", feishu.sent());
    }
}

/// A prompt sent from Feishu just before the restart, which the agent had not written down yet:
/// its card waits for its own turn, not for the one before it, whatever the agent does at that
/// moment and however it words the prompt.
#[tokio::test]
async fn a_prompt_sent_just_before_a_restart_keeps_its_card() {
    for (seen_first, written_as) in [(Phase::Done, "third question"), (Phase::Working, "third question"), (Phase::Working, "third question [Image #1]")] {
        let fx = fixture();
        let (_, mut turns) = two_finished_turns(&fx).await;
        deliver_prompt(&fx, "third question").await;
        let card = binding(&fx).unwrap().streaming_message_id;
        fx.bridge.set_phase(BLOCK, seen_first, 3);
        let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
        svc.sync_tick().await;
        turns.extend(exchange(3, written_as, "Third answer."));
        agent_at(&fx, &turns, Phase::Done, 3);
        svc.sync_tick().await;
        assert!(feishu.replies().is_empty(), "{:?}", feishu.sent());
        let patches = feishu.patches_of(&card);
        assert!(patches.iter().all(|p| !p.contains("Second answer.")), "{patches:?}");
        assert!(patches.last().unwrap().contains("Third answer."), "{patches:?}");
    }
}

/// The same with the answer, too, written while no server ran.
#[tokio::test]
async fn a_prompt_answered_while_no_server_ran_gets_its_answer() {
    let fx = fixture();
    let (_, mut turns) = two_finished_turns(&fx).await;
    deliver_prompt(&fx, "look at /tmp/a.png").await;
    let card = binding(&fx).unwrap().streaming_message_id;
    turns.extend(exchange(3, "look at [Image #1]", "Third answer."));
    agent_at(&fx, &turns, Phase::Done, 3);
    let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
    svc.sync_tick().await;
    let shown = feishu.patches_of(&card).pop().unwrap();
    assert!(shown.contains("Third answer.") && shown.contains(&at_owner()), "{shown}");
    assert!(feishu.replies().is_empty(), "{:?}", feishu.sent());
}

/// The restarted server first sees the agent at work on something it has not written down yet:
/// the turn that was over is not sent again.
#[tokio::test]
async fn a_restart_while_the_agent_starts_on_something_new_sends_nothing_again() {
    let fx = fixture();
    let (card, mut turns) = two_finished_turns(&fx).await;
    agent_at(&fx, &turns, Phase::Working, 3);
    let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
    svc.sync_tick().await;
    assert!(feishu.replies().is_empty() && feishu.patches_of(&card).is_empty(), "{:?}", feishu.sent());
    // What it wrote is new, down to the line: here it went on in the turn before.
    turns[3].text += "\n\nThe build is done.";
    agent_at(&fx, &turns, Phase::Working, 3);
    svc.sync_tick().await;
    let shown = the_new_card(&feishu);
    assert!(shown.contains("The build is done.") && !shown.contains("Second answer."), "{shown}");
}

/// An upgrade that writes the same record another way: what the cards show is not sent again in
/// the new wording, and what comes after it is new.
#[tokio::test]
async fn a_turn_written_another_way_since_is_not_sent_again() {
    let fx = fixture();
    let (card, mut turns) = two_finished_turns(&fx).await;
    turns[3].text = "Second answer, as the new version words it.\n\nWith one more line.".into();
    agent_at(&fx, &turns, Phase::Done, 2);
    let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
    svc.sync_tick().await;
    svc.sync_tick().await;
    assert_eq!(feishu.sent(), vec![]);
    turns.extend(exchange(3, "third question", "Third answer."));
    agent_at(&fx, &turns, Phase::Done, 3);
    svc.sync_tick().await;
    let shown = the_new_card(&feishu);
    assert!(shown.contains("Third answer.") && !shown.contains("Second answer"), "{shown}");
    assert!(feishu.patches_of(&card).is_empty());
}

/// A turn that began and ended while no server ran, its record found only after a while, when
/// nothing on the terminal changes any more.
#[tokio::test]
async fn a_record_found_late_is_read_though_nothing_else_changes() {
    let fx = fixture();
    let (card, mut turns) = two_finished_turns(&fx).await;
    turns.extend(exchange(3, "third question", "Third answer."));
    agent_at(&fx, &turns, Phase::Done, 3);
    fx.track_a.0.lock().clear();
    let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
    svc.sync_tick().await;
    svc.sync_tick().await;
    fx.track_a.0.lock().insert(BLOCK.into(), record("claude:s1", turns));
    svc.sync_tick().await;
    let shown = the_new_card(&feishu);
    assert!(shown.contains("third question") && shown.contains("Third answer.") && shown.contains(&at_owner()), "{shown}");
    assert!(feishu.patches_of(&card).is_empty());
}

/// The record of a turn that was running is never found again (the agent was cleared since):
/// its card keeps the text it has and says that the turn is over, and so does the topic's.
#[tokio::test]
async fn a_running_turn_whose_record_is_gone_still_ends() {
    for reading in [None, Some(unwritten())] {
        let fx = fixture();
        let (_, mut turns) = two_finished_turns(&fx).await;
        turns.extend(exchange(3, "third question", "Half an answer."));
        agent_at(&fx, &turns, Phase::Working, 3);
        fx.svc.sync_tick().await;
        let b = binding(&fx).unwrap();
        fx.svc.exit_cache.flush();
        fx.track_a.0.lock().clear();
        if let Some(reading) = reading.clone() {
            fx.track_a.0.lock().insert(BLOCK.into(), reading);
        }
        fx.bridge.set_phase(BLOCK, Phase::Done, 3);
        let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
        svc.sync_tick().await;
        assert_eq!(feishu.sent(), vec![], "the record may still be found");
        svc.set_sync_timing(SyncTiming { restore_grace: 0.0, ..svc.sync.timing() });
        svc.sync_tick().await;
        let shown = feishu.patches_of(&b.streaming_message_id).pop().expect("its card is brought up to date");
        assert!(shown.contains("third question") && shown.contains("Half an answer.") && shown.contains(&at_owner()), "{shown}");
        assert!(shown.contains(">Done"), "{shown}");
        assert!(feishu.patches_of(&b.root_message_id).pop().unwrap().contains(">Done"));
        assert!(feishu.replies().is_empty(), "{:?}", feishu.sent());
        let sent = feishu.sent().len();
        svc.sync_tick().await;
        svc.sync_tick().await;
        assert_eq!(feishu.sent().len(), sent, "and that is all: {:?}", feishu.sent());
    }
}

/// Background work that finishes wakes the agent with no prompt (Claude Code's
/// `<task-notification>`), and its record goes on in the turn before. That turn was over and
/// had alerted: what comes now gets a card of its own, whose end alerts too, as in the app
/// (`testBackgroundTaskNotificationWakeupWithoutProactiveSendOpensFreshCardAndMentionsOnSecondStop`).
#[tokio::test]
async fn output_after_a_finished_turn_without_a_prompt_gets_its_own_card() {
    for restart in [false, true] {
        for repost in [false, true] {
            let fx = fixture_with(json!({ "repost_finished_turn_cards": repost }));
            bound(&fx).await;
            let mut turns = exchange(1, "build it in the background", "Started; waiting.");
            agent_at(&fx, &turns, Phase::Working, 1);
            fx.svc.sync_tick().await;
            agent_at(&fx, &turns, Phase::Done, 1);
            fx.svc.sync_tick().await;
            let card = binding(&fx).unwrap().streaming_message_id;
            fx.feishu.clear();
            let (svc, feishu) = if restart {
                let again = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
                again.0.sync_tick().await;
                again
            } else {
                (Arc::clone(&fx.svc), Arc::clone(&fx.feishu))
            };

            // It works before it has written anything, then writes, then ends.
            agent_at(&fx, &turns, Phase::Working, 2);
            svc.sync_tick().await;
            turns[1].text = "Started; waiting.\n\nThe build is done.".into();
            agent_at(&fx, &turns, Phase::Working, 2);
            svc.sync_tick().await;
            turns[1].text = "Started; waiting.\n\nThe build is done.\n\nAll tests pass.".into();
            agent_at(&fx, &turns, Phase::Done, 2);
            svc.sync_tick().await;
            svc.sync_tick().await;

            let case = format!("restart={restart} repost={repost}: {:?}", feishu.sent());
            assert!(feishu.patches_of(&card).is_empty(), "the finished card stays as it was, {case}");
            assert!(!feishu.sent().contains(&Sent::Delete { id: card.clone() }), "{case}");
            let (_, last, reply) = feishu.replies().last().cloned().expect(&case);
            assert_eq!(feishu.replies().len(), if repost { 2 } else { 1 }, "{case}");
            let shown = feishu.patches_of(&last).pop().unwrap_or(reply.to_string());
            assert!(shown.contains("The build is done.") && shown.contains("All tests pass."), "{case}");
            assert!(shown.contains(&at_owner()), "its end alerts, {case}");
            assert!(!shown.contains("Started; waiting.") && !shown.contains("build it"), "only what is new, {case}");
        }
    }
}

/// Also when what is new does not fit into the finished card any more: no part of it goes there.
#[tokio::test]
async fn output_after_a_long_finished_turn_does_not_fill_its_card_up() {
    let fx = fixture();
    let (card, mut turns) = two_finished_turns(&fx).await;
    let report = |from: usize, to: usize| {
        (from..to).map(|n| format!("Line {n} of the report, {}", "long enough to fill a card up ".repeat(3).trim_end())).collect::<Vec<_>>().join("\n\n")
    };
    turns[3].text = format!("Second answer.\n\n{}", report(0, 60));
    agent_at(&fx, &turns, Phase::Done, 2);
    fx.svc.sync_tick().await;
    fx.feishu.clear();
    turns[3].text += &format!("\n\nThe build is done.\n\n{}", report(60, 100));
    agent_at(&fx, &turns, Phase::Working, 3);
    fx.svc.sync_tick().await;
    assert!(fx.feishu.patches_of(&card).is_empty(), "{:?}", fx.feishu.sent());
    assert!(the_new_card(&fx.feishu).contains("The build is done."));
}

/// Work that shows nothing (a compaction) after a restart posts no empty card.
#[tokio::test]
async fn work_without_output_after_a_restart_posts_nothing() {
    let fx = fixture();
    let (card, turns) = two_finished_turns(&fx).await;
    let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
    svc.sync_tick().await;
    for phase in [Phase::Working, Phase::Done] {
        agent_at(&fx, &turns, phase, 3);
        svc.sync_tick().await;
    }
    assert!(feishu.replies().is_empty() && feishu.patches_of(&card).is_empty(), "{:?}", feishu.sent());
}

/// The agent, woken by background work, waits for an approval before it has written anything:
/// the finished card neither shows that nor takes what comes after it.
#[tokio::test]
async fn an_approval_before_any_output_is_asked_on_a_card_of_its_own() {
    let fx = fixture();
    let (card, mut turns) = two_finished_turns(&fx).await;
    for phase in [Phase::Working, Phase::Blocked] {
        agent_at(&fx, &turns, phase, 3);
        fx.svc.sync_tick().await;
    }
    let asked = the_new_card(&fx.feishu);
    assert!(asked.contains("Waiting for you") && asked.contains(&at_owner()), "it alerts: {asked}");
    agent_at(&fx, &turns, Phase::Working, 3);
    fx.svc.sync_tick().await;
    turns[3].text += "\n\nThe build is done.";
    agent_at(&fx, &turns, Phase::Done, 3);
    fx.svc.sync_tick().await;
    let shown = the_new_card(&fx.feishu);
    assert!(shown.contains("The build is done.") && shown.contains(">Done"), "{shown}");
    assert!(fx.feishu.patches_of(&card).is_empty(), "{:?}", fx.feishu.sent());
}

/// The same when an Ask card asks: that one alerts, and the turn's own card comes with its text.
#[tokio::test]
async fn a_question_before_any_output_leaves_the_finished_card_alone() {
    let fx = fixture();
    let (card, mut turns) = two_finished_turns(&fx).await;
    agent_at(&fx, &turns, Phase::Working, 3);
    fx.svc.sync_tick().await;
    let (ask_card, _) = ask::ask(&fx, ask::DATABASE, "toolu_1").await;
    agent_at(&fx, &turns, Phase::Blocked, 3);
    fx.svc.sync_tick().await;
    fx.svc.sync_tick().await;
    let new: Vec<String> = fx.feishu.replies().into_iter().map(|(_, id, _)| id).collect();
    assert_eq!(new, vec![ask_card.clone()], "only the Ask card");
    fx.svc.ask_hook_close(BLOCK, Some("toolu_1"), false, None);
    turns[3].text += "\n\nSQLite it is.";
    agent_at(&fx, &turns, Phase::Working, 3);
    fx.svc.sync_tick().await;
    agent_at(&fx, &turns, Phase::Done, 3);
    fx.svc.sync_tick().await;
    let (_, id, _) = fx.feishu.replies().into_iter().find(|(_, id, _)| *id != ask_card).expect("a card for the text");
    let shown = fx.feishu.patches_of(&id).pop().unwrap();
    assert!(shown.contains("SQLite it is.") && shown.contains(&at_owner()), "{shown}");
    assert!(fx.feishu.patches_of(&card).is_empty(), "{:?}", fx.feishu.sent());
}

/// Feishu refused the card of a new turn, and the server restarted before it took it: the
/// finished card is not taken for that turn's.
#[tokio::test]
async fn a_refused_card_does_not_give_up_the_finished_one() {
    let fx = fixture();
    let (card, mut turns) = two_finished_turns(&fx).await;
    let saved = binding(&fx).unwrap().shown;
    turns.extend(exchange(3, "third question", "Third answer."));
    *fx.feishu.refusing_cards.lock() = Some(RATE_LIMITED.into());
    agent_at(&fx, &turns, Phase::Working, 3);
    fx.svc.sync_tick().await;
    assert_eq!(binding(&fx).unwrap().shown, saved, "nothing new is on a card");

    let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
    agent_at(&fx, &turns, Phase::Done, 3);
    svc.sync_tick().await;
    assert!(feishu.patches_of(&card).is_empty(), "{:?}", feishu.sent());
    let shown = the_new_card(&feishu);
    assert!(shown.contains("third question") && shown.contains("Third answer.") && shown.contains(&at_owner()), "{shown}");
}

/// Of two new turns Feishu took the first one's card and refused the second's.
#[tokio::test]
async fn a_card_refused_after_another_was_sent_is_sent_after_a_restart() {
    let fx = fixture();
    let (card, mut turns) = two_finished_turns(&fx).await;
    turns.extend(exchange(3, "third question", "Third answer."));
    turns.extend(exchange(4, "fourth question", "Fourth answer."));
    let next_but_one = *fx.feishu.replies.lock() + 2;
    *fx.feishu.failing_reply.lock() = Some((next_but_one, RATE_LIMITED.into()));
    agent_at(&fx, &turns, Phase::Working, 4);
    fx.svc.sync_tick().await;
    let third = the_new_card(&fx.feishu);
    assert!(third.contains("Third answer.") && !third.contains("Fourth answer."), "{third}");
    let third = binding(&fx).unwrap().streaming_message_id;

    let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
    agent_at(&fx, &turns, Phase::Done, 4);
    svc.sync_tick().await;
    assert!(feishu.patches_of(&card).is_empty() && feishu.patches_of(&third).is_empty(), "{:?}", feishu.sent());
    let shown = the_new_card(&feishu);
    assert!(shown.contains("fourth question") && shown.contains("Fourth answer.") && !shown.contains("Third answer."), "{shown}");
}

/// The late end of a finished turn that Feishu refused is not lost with a restart, and its card
/// stays finished.
#[tokio::test]
async fn a_refused_late_end_is_sent_after_a_restart() {
    let fx = fixture();
    let (card, mut turns) = two_finished_turns(&fx).await;
    turns[3].text += "\n\nIts last line.";
    fx.feishu.fail_patches(&card, None, RATE_LIMITED);
    agent_at(&fx, &turns, Phase::Done, 2);
    fx.svc.sync_tick().await;
    let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
    svc.sync_tick().await;
    assert!(feishu.patches_of(&card).is_empty(), "{:?}", feishu.sent());
    let shown = the_new_card(&feishu);
    assert!(shown.contains("Its last line.") && !shown.contains("Second answer."), "{shown}");
}

/// A new topic whose first card Feishu refused gets it with the next pass, or from the next
/// server.
#[tokio::test]
async fn a_new_topics_refused_card_is_sent_later() {
    for restart in [false, true] {
        for earlier_turns in [0, 1] {
            let fx = fixture();
            let mut turns = if earlier_turns == 1 { exchange(1, "first question", "First answer.") } else { Vec::new() };
            turns.extend(exchange(2, "second question", "Second answer, begun."));
            fx.bridge.add(BLOCK, Some("claude"));
            *fx.feishu.refusing_cards.lock() = Some(RATE_LIMITED.into());
            agent_at(&fx, &turns, Phase::Working, 1);
            fx.svc.sync_tick().await;
            assert!(binding(&fx).is_some() && fx.feishu.replies().is_empty(), "a topic without a card");
            *fx.feishu.refusing_cards.lock() = None;
            let (svc, feishu) = if restart {
                fx.bridge.set_phase(BLOCK, Phase::Done, 1);
                restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>)
            } else {
                (Arc::clone(&fx.svc), Arc::clone(&fx.feishu))
            };
            svc.sync_tick().await;
            let shown = the_new_card(&feishu);
            assert!(shown.contains("second question") && shown.contains("Second answer, begun."), "restart={restart}: {shown}");
            assert!(!shown.contains("First answer."), "{shown}");
        }
    }
}

/// Work that began and ended between two looks of the server gets its card too.
#[tokio::test]
async fn a_short_turn_without_a_prompt_gets_its_own_card_too() {
    let fx = fixture();
    let (card, mut turns) = two_finished_turns(&fx).await;
    turns[3].text = "Second answer.\n\nThe build is done.".into();
    agent_at(&fx, &turns, Phase::Done, 3);
    fx.svc.sync_tick().await;
    assert!(fx.feishu.patches_of(&card).is_empty(), "{:?}", fx.feishu.sent());
    let shown = the_new_card(&fx.feishu);
    assert!(shown.contains("The build is done.") && shown.contains(&at_owner()) && !shown.contains("Second answer."), "{shown}");
}

/// The end of a finished turn that reaches the record late is that turn's: it goes into its card.
#[tokio::test]
async fn the_late_end_of_a_finished_turn_still_goes_into_its_card() {
    let fx = fixture();
    let (card, mut turns) = two_finished_turns(&fx).await;
    turns[3].text = "Second answer.\n\nIts last line.".into();
    agent_at(&fx, &turns, Phase::Done, 2);
    fx.svc.sync_tick().await;
    assert!(fx.feishu.replies().is_empty(), "{:?}", fx.feishu.sent());
    let shown = fx.feishu.patches_of(&card).pop().unwrap();
    assert!(shown.contains("Second answer.") && shown.contains("Its last line."), "{shown}");
}

// MARK: - Every combination

/// How the last turn stood when the server stopped (or, without a restart, when the next began).
#[derive(Debug, Clone, Copy, PartialEq)]
enum Before {
    /// It ended, and its card says so.
    Finished,
    /// The agent was working on it.
    Running,
    /// A prompt had just been sent from Feishu: its card waits, and the record has nothing of it.
    Prompted,
    /// The same, and the agent had written the prompt down, but nothing in answer yet.
    PromptWritten,
    /// The same with a prompt typed in the terminal.
    Typed,
    /// It has begun, on a prompt typed in the terminal, and Feishu refused its card.
    CardRefused,
    /// The same, and Feishu refused even the last touch of the card before.
    AllRefused,
    /// The agent went on by itself, and Feishu refused the card for that.
    WokenCardRefused,
    /// A prompt was sent from Feishu, and Feishu refused the card that waits for the answer.
    PromptCardRefused,
    /// Its card is there, and Feishu refused the latest update.
    UpdateRefused,
    /// The agent was working on it and had just sent a message of its own into the topic.
    SentItself,
}

impl Before {
    fn refused(self) -> bool {
        matches!(self, Self::CardRefused | Self::AllRefused | Self::WokenCardRefused | Self::PromptCardRefused | Self::UpdateRefused)
    }
    const ALL: [Self; 11] = [
        Self::Finished,
        Self::Running,
        Self::Prompted,
        Self::PromptWritten,
        Self::Typed,
        Self::CardRefused,
        Self::AllRefused,
        Self::WokenCardRefused,
        Self::PromptCardRefused,
        Self::UpdateRefused,
        Self::SentItself,
    ];
}

/// What starts the next turn.
#[derive(Debug, Clone, Copy, PartialEq)]
enum Next {
    /// Nothing: the last one only ends.
    Nothing,
    FromFeishu,
    InTheTerminal,
    /// The agent goes on by itself (background work reported): no prompt.
    Woken,
    /// The same, and it waits for an approval before it has written anything.
    WokenAndBlocked,
}

/// When the restarted server finds the agent's record.
#[derive(Debug, Clone, Copy, PartialEq)]
enum Found {
    AtOnce,
    /// After a few looks, with nothing else changing on the terminal.
    Later,
    /// Only once the server has stopped waiting for it.
    TooLate,
}

/// A restart.
#[derive(Debug, Clone, Copy, PartialEq)]
struct Restart {
    found: Found,
    /// What the server first sees the agent do.
    phase: Phase,
    /// The last turn ended while no server ran.
    ended: bool,
    /// How much of the next turn was written while no server ran.
    next: Meanwhile,
}

#[derive(Debug, Clone, Copy, PartialEq)]
enum Meanwhile {
    Nothing,
    /// Its prompt and first words.
    Begun,
    All,
}

/// What stays the same through one run of all combinations.
#[derive(Debug, Clone, Copy)]
struct Setup {
    /// Finished cards go out again as new messages.
    repost: bool,
    /// The end of a turn mentions the owner.
    mentions: bool,
    /// The topic was saved by a version that kept no `ShownRecord`.
    saved_before: bool,
    /// Every turn leaves a shell running, so the terminal never stops working.
    shell_left: bool,
}

/// `agent_at`, but a turn that is over leaves a shell running (`Setup::shell_left`): the status
/// says working, and goes on counting the same `turn`.
fn agent_left_a_shell(fx: &Fx, turns: &[fugue_conversations::dual_track::TranscriptTurn], phase: Phase, own_turn: u64) {
    use fugue_protocol::{Background, BgPhase, WorkingDetail, WorkingSub};
    let over = matches!(phase, Phase::Done | Phase::Idle);
    agent_at(fx, turns, if over { Phase::Working } else { phase }, 1);
    let message = if over { "1 shell still running" } else { "Thinking" };
    fx.bridge.edit(BLOCK, |b| {
        let activity = b.activity.as_mut().unwrap();
        activity.own_turn = own_turn;
        activity.working = Some(WorkingDetail {
            sub: if over { WorkingSub::BackgroundOnly } else { WorkingSub::Turn },
            retry: None,
            message: message.into(),
        });
        activity.background =
            over.then(|| Background { phase: BgPhase::TurnEnded, own_turn_over: true, agents: 0, shells: 1, other: 0, tasks: Vec::new() });
    });
}

/// What the topic shows in the end, card by card.
struct Shown {
    cards: Vec<(String, String)>,
}

impl Shown {
    fn read(feishus: &[&Feishu]) -> Self {
        let mut cards: Vec<(String, String)> = Vec::new();
        for sent in feishus.iter().flat_map(|f| f.sent()) {
            match sent {
                Sent::Reply { id, card, .. } => cards.push((id, card.to_string())),
                // The topic's first card was sent before the tests' record begins (`bound`).
                Sent::Patch { id, card } if id.starts_with("om_seg_") => match cards.iter_mut().find(|(i, _)| *i == id) {
                    Some(shown) => shown.1 = card.to_string(),
                    None => cards.push((id, card.to_string())),
                },
                Sent::Delete { id } => cards.retain(|(i, _)| *i != id),
                _ => {}
            }
        }
        Self { cards }
    }
    /// The one card that shows `text`.
    fn with(&self, text: &str) -> Result<&(String, String), String> {
        let found: Vec<_> = self.cards.iter().filter(|(_, c)| c.contains(text)).collect();
        match found.as_slice() {
            [one] => Ok(one),
            many => Err(format!("{text:?} is on {} cards", many.len())),
        }
    }
}

/// The conversation on a card, without its header (the state) and its footer.
pub(super) fn text_of(card: &Value) -> String {
    card["body"]["elements"][1]["content"].as_str().unwrap_or_default().to_string()
}

/// What happened on the way, not only what is left: from `since` on, the finished card kept its
/// text, its @mention and its state, and every turn alerted once, and once more for each time it
/// waited for the user when finished cards go out again (an updated card alerts nobody).
fn on_the_way(feishus: &[&Feishu], since: usize, finished: (&str, &Value), (turns, waits): (usize, usize), setup: Setup) -> Result<(), String> {
    let mut mentioned: HashMap<String, bool> = HashMap::new();
    let mut alerts = 0;
    for (at, sent) in feishus.iter().flat_map(|f| f.sent()).enumerate() {
        let (id, card) = match sent {
            Sent::Reply { id, card, .. } | Sent::Patch { id, card } if id.starts_with("om_seg_") => (id, card),
            _ => continue,
        };
        let shown = card.to_string();
        let mentions = shown.contains(&at_owner());
        let first = mentions && !mentioned.insert(id.clone(), mentions).unwrap_or(false);
        if at < since {
            continue;
        }
        alerts += first as usize;
        if id == finished.0 {
            let as_it_was = text_of(&card) == text_of(finished.1) && mentions == setup.mentions;
            if !as_it_was || [">Working", ">Waiting"].iter().any(|state| shown.contains(state)) {
                return Err(format!("the finished card was changed on the way: {shown}"));
            }
        }
    }
    let expected = turns + if setup.repost { waits } else { 0 };
    if setup.mentions && alerts != expected {
        return Err(format!("{alerts} alerts for {turns} turns that waited {waits} times"));
    }
    Ok(())
}

/// One combination; what is wrong with it, if anything.
async fn follow(before: Before, restart: Option<Restart>, next: Next, setup: Setup) -> Result<(), String> {
    let fx = fixture_with(json!({ "repost_finished_turn_cards": setup.repost }));
    if !setup.mentions {
        // Nobody to mention: the topics go to a group and no owner is set.
        fx.svc.replace_config_quietly(FeishuConfigDto {
            receive_id: "oc_team".into(),
            receive_id_type: "chat_id".into(),
            owner_open_id: String::new(),
            ..fx.svc.get_config()
        });
    }
    bound(&fx).await;
    let mut turns = exchange(1, "first question", "First answer.");
    turns.extend(exchange(2, "second question", "Second answer."));
    let look = |turns: &[fugue_conversations::dual_track::TranscriptTurn], phase: Phase, n: u64| {
        if setup.shell_left {
            agent_left_a_shell(&fx, turns, phase, n);
        } else {
            agent_at(&fx, turns, phase, n);
        }
    };
    for n in 1..=2u64 {
        look(&turns[..2 * n as usize - 1], Phase::Working, n);
        fx.svc.sync_tick().await;
        look(&turns[..2 * n as usize], Phase::Done, n);
        fx.svc.sync_tick().await;
    }
    let mut n = 2;
    let finished = binding(&fx).unwrap().streaming_message_id;
    let so_far = fx.feishu.sent();
    let finished_card = so_far
        .iter()
        .rev()
        .find_map(|s| match s {
            Sent::Reply { id, card, .. } | Sent::Patch { id, card } if *id == finished => Some(card.clone()),
            _ => None,
        })
        .unwrap();
    match before {
        Before::Finished => {}
        Before::Running | Before::SentItself => {
            n = 3;
            turns.extend(exchange(3, "third question", "Third answer, begun."));
            look(&turns, Phase::Working, n);
            fx.svc.sync_tick().await;
            if before == Before::SentItself {
                fx.svc.handle_feishu_cli("send", &json!({ "text": "The agent's own message." }), Some(BLOCK)).await.unwrap();
            }
        }
        Before::Prompted => {
            n = 3;
            look(&turns, Phase::Working, n);
            deliver_prompt(&fx, "third question").await;
        }
        Before::PromptWritten | Before::Typed => {
            n = 3;
            look(&turns, Phase::Working, n);
            if before == Before::PromptWritten {
                deliver_prompt(&fx, "third question").await;
            }
            turns.push(exchange(3, "third question", "").remove(0));
            look(&turns, Phase::Working, n);
            fx.svc.sync_tick().await;
        }
        Before::CardRefused | Before::AllRefused | Before::WokenCardRefused | Before::PromptCardRefused | Before::UpdateRefused => {
            n = 3;
            if before == Before::WokenCardRefused {
                turns[3].text += "\n\nThird answer, begun.";
            } else {
                turns.extend(exchange(3, "third question", "Third answer, begun."));
            }
            if before == Before::UpdateRefused {
                look(&turns, Phase::Working, n);
                fx.svc.sync_tick().await;
                turns[5].text += "\n\nMore of it.";
                fx.feishu.fail_patches(&binding(&fx).unwrap().streaming_message_id, None, RATE_LIMITED);
            } else {
                *fx.feishu.refusing_cards.lock() = Some(RATE_LIMITED.into());
                if before == Before::AllRefused {
                    fx.feishu.fail_patches(&finished, None, RATE_LIMITED);
                }
                if before == Before::PromptCardRefused {
                    deliver_prompt(&fx, "third question").await;
                }
            }
            look(&turns, Phase::Working, n);
            fx.svc.sync_tick().await;
            // Feishu takes them again (the next server's Feishu does so anyway).
            *fx.feishu.refusing_cards.lock() = None;
            fx.feishu.failing_patches.lock().clear();
            expire_backoff(&fx);
        }
    }

    // What the last turn still has to write, and the next one.
    let end = |turns: &mut Vec<fugue_conversations::dual_track::TranscriptTurn>| match before {
        Before::Running | Before::SentItself | Before::CardRefused | Before::AllRefused | Before::PromptCardRefused | Before::UpdateRefused => {
            turns[5].text = "Third answer, begun.\n\nThird answer, whole.".into();
        }
        Before::WokenCardRefused => turns[3].text = "Second answer.\n\nThird answer, begun.\n\nThird answer, whole.".into(),
        // The agent words the prompt its own way (an attachment's path became a tag).
        Before::Prompted => turns.extend(exchange(3, if setup.saved_before { "third question" } else { "third question [Image #1]" }, "Third answer, whole.")),
        Before::PromptWritten | Before::Typed => turns.push(exchange(3, "", "Third answer, whole.").remove(1)),
        Before::Finished => {}
    };
    let write_next = |turns: &mut Vec<fugue_conversations::dual_track::TranscriptTurn>, whole: bool| {
        let answer = if whole { "Next answer, begun.\n\nNext answer." } else { "Next answer, begun." };
        match next {
            Next::Nothing => {}
            Next::FromFeishu | Next::InTheTerminal => {
                turns.retain(|t| !t.id.ends_with("-9"));
                turns.extend(exchange(9, "next question", answer));
            }
            Next::Woken | Next::WokenAndBlocked => {
                let last = turns.last_mut().unwrap();
                let so_far = last.text.split("\n\nNext answer, begun.").next().unwrap().to_string();
                last.text = format!("{so_far}\n\n{answer}");
            }
        }
    };

    let mut written = Meanwhile::Nothing;
    let (svc, feishu) = match restart {
        None => (Arc::clone(&fx.svc), Arc::clone(&fx.feishu)),
        Some(r) => {
            if r.ended {
                end(&mut turns);
            }
            written = r.next;
            if written != Meanwhile::Nothing || (before == Before::Finished && r.phase == Phase::Working) {
                // It has started on something new, written down or not.
                n += 1;
            }
            if written != Meanwhile::Nothing {
                write_next(&mut turns, written == Meanwhile::All);
            }
            look(&turns, r.phase, n);
            if r.found != Found::AtOnce {
                fx.track_a.0.lock().clear();
            }
            if setup.saved_before {
                let mut old = binding(&fx).unwrap();
                old.shown = None;
                fx.svc.topics.write().set_binding(old);
                fx.svc.exit_cache.flush();
            }
            let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
            if r.found == Found::TooLate {
                svc.set_sync_timing(SyncTiming { restore_grace: 0.0, ..svc.sync.timing() });
            }
            for _ in 0..3 {
                svc.sync_tick().await;
            }
            // The record turns up; the terminal itself does not change.
            fx.track_a.0.lock().insert(BLOCK.into(), record("claude:s1", turns.clone()));
            for _ in 0..2 {
                svc.sync_tick().await;
            }
            if !r.ended {
                end(&mut turns);
            }
            (svc, feishu)
        }
    };
    if restart.is_none() {
        end(&mut turns);
    }
    if written == Meanwhile::Nothing {
        look(&turns, Phase::Done, n);
        for _ in 0..2 {
            svc.sync_tick().await;
        }
        n += 1;
        match next {
            Next::Nothing => {}
            Next::FromFeishu => svc.note_prompt_delivered_to_topic(BLOCK, "next question", Some(OWNER)).await,
            Next::InTheTerminal | Next::Woken => {
                look(&turns, Phase::Working, n);
                svc.sync_tick().await;
            }
            Next::WokenAndBlocked => {
                for phase in [Phase::Working, Phase::Blocked, Phase::Blocked, Phase::Working] {
                    look(&turns, phase, n);
                    svc.sync_tick().await;
                }
            }
        }
    }
    if next != Next::Nothing && written != Meanwhile::All {
        for (whole, phase) in [(false, Phase::Working), (true, Phase::Working), (true, Phase::Done), (true, Phase::Done)] {
            write_next(&mut turns, whole);
            look(&turns, phase, n);
            svc.sync_tick().await;
        }
    }

    let feishus: &[&Feishu] = if restart.is_some() { &[&fx.feishu, &feishu] } else { &[&fx.feishu] };
    let shown = Shown::read(feishus);
    // Written while no server ran, right after a turn that ended then too, and with no prompt
    // between them: nothing tells the two apart, and they share its card.
    let one_with_the_last = next == Next::Woken && before != Before::Finished && written != Meanwhile::Nothing;
    let new_turns = (before != Before::Finished) as usize + (next != Next::Nothing) as usize - one_with_the_last as usize;
    let waits = restart.is_some_and(|r| r.phase == Phase::Blocked) as usize + (next == Next::WokenAndBlocked) as usize;
    on_the_way(feishus, so_far.len(), (&finished, &finished_card), (new_turns, waits), setup)?;
    if before == Before::SentItself {
        // The card before the message, the message, and what came after it, in that order.
        let at = |card: &(String, String)| shown.cards.iter().position(|c| c.0 == card.0);
        let above = shown.with("Third answer, begun.")?;
        let order = [at(above), at(shown.with("The agent's own message.")?), at(shown.with("Third answer, whole.")?)];
        if !order.is_sorted() || order[0] == order[2] || !above.1.contains("third question") || above.1.contains(&at_owner()) {
            return Err(format!("not in order around the message: {order:?}"));
        }
    }
    let alerts = |card: &(String, String)| if !setup.mentions || card.1.contains(&at_owner()) { Ok(()) } else { Err(format!("no @ on {}", card.1)) };
    for (id, card) in &shown.cards {
        if ["Waiting for agent terminal output", ">Working", ">Waiting"].iter().any(|left| card.contains(left)) {
            return Err(format!("{id} is left empty, working or waiting: {}", card.split("mm_ink").nth(1).unwrap_or(card)));
        }
    }
    // The next prompt may give a finished card its last touch (its tag), no more.
    let second = shown.with("Second answer.")?;
    if second.0 != finished || !second.1.contains("second question") || alerts(second).is_err() {
        return Err(format!("the finished card changed: {second:?}"));
    }
    let mut last_card = second;
    if before != Before::Finished {
        let third = shown.with("Third answer, whole.")?;
        let begun_there = !matches!(before, Before::Prompted | Before::PromptWritten | Before::Typed | Before::SentItself);
        if third.0 == finished || begun_there && !third.1.contains("Third answer, begun.") {
            return Err("the third turn is not whole on a card of its own".into());
        }
        if !matches!(before, Before::WokenCardRefused | Before::SentItself) && shown.with("third question")?.0 != third.0 {
            return Err("the third turn is not on a card of its own".into());
        }
        alerts(third)?;
        last_card = third;
    }
    if next != Next::Nothing {
        let card = shown.with("Next answer.")?;
        if !card.1.contains("Next answer, begun.") {
            return Err("the beginning of the next turn is missing".into());
        }
        if (card.0 == last_card.0) != one_with_the_last {
            return Err("the next turn is not on the right card".into());
        }
        if one_with_the_last {
            return Ok(());
        }
        if matches!(next, Next::FromFeishu | Next::InTheTerminal) && shown.with("next question")?.0 != card.0 {
            return Err("the next prompt is not with its answer".into());
        }
        alerts(card)?;
    }
    // The message, and the card before it.
    let more = if before == Before::SentItself { 2 } else { 0 };
    let expected = 2 + new_turns + more;
    if shown.cards.len() != expected {
        return Err(format!("{} cards instead of {expected}: {:#?}", shown.cards.len(), shown.cards));
    }
    Ok(())
}

/// Every restart that can happen to a turn that stood `before`, with what comes next.
fn restarts(before: Before) -> Vec<(Restart, Next)> {
    let nexts = [Next::Nothing, Next::FromFeishu, Next::InTheTerminal, Next::Woken, Next::WokenAndBlocked];
    let mut all = Vec::new();
    for found in [Found::AtOnce, Found::Later, Found::TooLate] {
        for next in nexts {
            // The next turn comes after the restart: the last one goes on, or ended meanwhile
            // (or before), or the agent is at work on something it has not written.
            for (phase, ended) in [(Phase::Done, true), (Phase::Idle, true), (Phase::Working, false), (Phase::Blocked, false)] {
                if before != Before::Finished || phase != Phase::Blocked {
                    all.push((Restart { found, phase, ended, next: Meanwhile::Nothing }, next));
                }
            }
            // It began, or was over, while no server ran. Only a prompt from Feishu cannot.
            if matches!(next, Next::InTheTerminal | Next::Woken) {
                all.push((Restart { found, phase: Phase::Working, ended: true, next: Meanwhile::Begun }, next));
                all.push((Restart { found, phase: Phase::Done, ended: true, next: Meanwhile::All }, next));
            }
        }
    }
    all
}

async fn wrong_combinations(setup: Setup) -> Vec<String> {
    // Every step is saved to disk, so the other setups leave out what goes the same way: an
    // idle agent as one that is done, a record found soon as one found at once.
    let all = !setup.repost && setup.mentions && !setup.saved_before && !setup.shell_left;
    let left_out = |before: Before, r: Restart| {
        !all && (r.phase == Phase::Idle || r.found == Found::Later)
            // How far the cards went is not saved then: what was written meanwhile, or refused
            // by Feishu, counts as shown. Nor did such a version close a card for a message.
            || setup.saved_before && (r.next != Meanwhile::Nothing || before.refused() || before == Before::SentItself)
    };
    let without = [Next::Nothing, Next::FromFeishu, Next::InTheTerminal, Next::Woken, Next::WokenAndBlocked].map(|next| (None, next));
    let mut wrong = Vec::new();
    for before in Before::ALL {
        for (restart, next) in without.into_iter().chain(restarts(before).into_iter().map(|(r, next)| (Some(r), next))) {
            if restart.is_some_and(|r| left_out(before, r)) {
                continue;
            }
            if let Err(what) = follow(before, restart, next, setup).await {
                wrong.push(format!("{before:?}, {restart:?}, then {next:?}: {}", what.chars().take(300).collect::<String>()));
            }
        }
    }
    wrong
}

/// Every way a turn can stand when the server stops, every state the next server can find the
/// agent in, its record found at once, later or too late, and every way and moment the next
/// turn can begin: each turn ends up on one card of its own, whole, with its @mention, and a
/// finished card stays. The same without a restart.
#[tokio::test]
async fn every_way_a_turn_can_follow_another() {
    let wrong = wrong_combinations(Setup { repost: false, mentions: true, saved_before: false, shell_left: false }).await;
    assert!(wrong.is_empty(), "{} combinations are wrong:\n{}", wrong.len(), wrong.join("\n"));
}

/// The same with finished cards sent again as new messages.
#[tokio::test]
async fn every_way_a_turn_can_follow_another_with_reposts() {
    let wrong = wrong_combinations(Setup { repost: true, mentions: true, saved_before: false, shell_left: false }).await;
    assert!(wrong.is_empty(), "{} combinations are wrong:\n{}", wrong.len(), wrong.join("\n"));
}

/// The same with nobody to mention, whose finished cards carry no sign of it.
#[tokio::test]
async fn every_way_a_turn_can_follow_another_without_mentions() {
    let wrong = wrong_combinations(Setup { repost: false, mentions: false, saved_before: false, shell_left: false }).await;
    assert!(wrong.is_empty(), "{} combinations are wrong:\n{}", wrong.len(), wrong.join("\n"));
}

/// The first start after an upgrade from a version that saved no `ShownRecord`: all but what
/// was written in the seconds between the two servers, or refused by Feishu just before.
#[tokio::test]
async fn every_way_a_turn_can_follow_another_across_the_upgrade() {
    let wrong = wrong_combinations(Setup { repost: false, mentions: true, saved_before: true, shell_left: false }).await;
    assert!(wrong.is_empty(), "{} combinations are wrong:\n{}", wrong.len(), wrong.join("\n"));
}

/// The same with a shell left running after every turn: the terminal counts as working all along.
#[tokio::test]
async fn every_way_a_turn_can_follow_another_with_a_shell_left_running() {
    let wrong = wrong_combinations(Setup { repost: true, mentions: true, saved_before: false, shell_left: true }).await;
    assert!(wrong.is_empty(), "{} combinations are wrong:\n{}", wrong.len(), wrong.join("\n"));
}
