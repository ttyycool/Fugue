//! Agent questions answered from Feishu (`bridge::ask`), through the service: the hook's
//! `ask_open` posts the Ask card under the topic, a card action or a text reply types the
//! answer into the terminal, and an answer in the terminal settles the card. Ported from the
//! coordinator cases of the app's `FeishuAgentAskTests`.

use super::*;
use crate::bridge::ask::AskTiming;
use crate::inbound::{FeishuInboundCardAction, FeishuInboundEvent, FeishuInboundMessage};

/// What `fugue __internal ask-hook` sends for one single-choice question.
pub(super) const DATABASE: &str = r#"[{"id":"q0","header":"Database","prompt":"Which database?","multiSelect":false,"isTextOnly":false,"allowCustomInput":true,"options":[{"key":"SQLite","label":"SQLite (Recommended)","description":"Zero-config"},{"key":"PostgreSQL","label":"PostgreSQL"}]}]"#;
/// A multi-select question and a text question.
const FEATURES_AND_NAME: &str = r#"[{"id":"q0","prompt":"Which features?","multiSelect":true,"isTextOnly":false,"allowCustomInput":false,"options":[{"key":"Auth","label":"Auth"},{"key":"Search","label":"Search"}]},{"id":"q1","prompt":"Name the project","multiSelect":false,"isTextOnly":true,"allowCustomInput":true,"options":[]}]"#;
const NAME_ONLY: &str = r#"[{"id":"q0","prompt":"Name the project","multiSelect":false,"isTextOnly":true,"allowCustomInput":true,"options":[]}]"#;
const NO_TYPING: &str = r#"[{"id":"q0","prompt":"Proceed?","multiSelect":false,"isTextOnly":false,"allowCustomInput":false,"options":[{"key":"Yes","label":"Yes"},{"key":"No","label":"No"}]}]"#;

async fn until(what: &str, mut done: impl FnMut() -> bool) {
    for _ in 0..600 {
        if done() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    panic!("timed out waiting for {what}");
}

/// Long enough for a task that was spawned by mistake to have shown itself.
async fn a_moment() {
    tokio::time::sleep(Duration::from_millis(60)).await;
}

/// The agent asks: the hook's `ask_open`, and the Ask card it leads to (its id and JSON).
pub(super) async fn ask(fx: &Fx, questions: &str, call_id: &str) -> (String, String) {
    fx.svc.set_ask_timing(AskTiming::immediate());
    assert!(fx.svc.ask_hook_open(BLOCK, "claude", Some(call_id), questions));
    until("the Ask card", || fx.svc.active_ask_card(BLOCK).is_some()).await;
    let card_id = fx.svc.active_ask_card(BLOCK).unwrap();
    let card = fx.feishu.replies().into_iter().find(|(_, id, _)| *id == card_id).expect("the card was sent into the topic").2;
    (card_id, card.to_string())
}

fn ask_id_of(card: &str) -> String {
    let start = card.find("\"ask_id\":\"").expect("the card's buttons name the ask") + "\"ask_id\":\"".len();
    card[start..start + card[start..].find('"').unwrap()].to_string()
}

fn action(card_id: &str, operator: &str, values: &[(&str, &str)], form: &[(&str, &str)]) -> FeishuInboundCardAction {
    let map = |pairs: &[(&str, &str)]| pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect::<std::collections::BTreeMap<_, _>>();
    FeishuInboundCardAction {
        event_id: format!("evt_{}", uuid::Uuid::new_v4()),
        operator_open_id: operator.into(),
        open_message_id: card_id.into(),
        value: serde_json::to_value(map(values)).unwrap(),
        value_map: map(values),
        form_value: map(form),
        ..Default::default()
    }
}

fn typed(fx: &Fx) -> Vec<u8> {
    fx.bridge.writes.lock().iter().flat_map(|w| w.1.clone()).collect()
}

fn latest_patch(fx: &Fx, card_id: &str) -> Option<String> {
    fx.feishu.patches_of(card_id).last().cloned()
}

#[tokio::test]
async fn a_question_the_agents_hook_reports_gets_an_ask_card_under_the_topic() {
    let fx = fixture();
    let b = bound(&fx).await;
    let (card_id, card) = ask(&fx, DATABASE, "toolu_1").await;

    let (root, _, _) = fx.feishu.replies().into_iter().find(|(_, id, _)| *id == card_id).unwrap();
    assert_eq!(root, b.root_message_id, "in the terminal's topic");
    assert!(card.contains("Claude Code is asking"), "{card}");
    assert!(card.contains("Waiting for Answer"));
    assert!(card.contains("Which database?"));
    assert!(card.contains("Zero-config"));
    assert!(card.contains("\"op\":\"ask_quick\""), "one button per option: {card}");
    assert!(card.contains(&format!("<at id={OWNER}></at>")), "the owner is called: {card}");
    assert!(fx.svc.has_active_ask(BLOCK));

    // Claude Code runs the hook for PreToolUse and for PermissionRequest: one card.
    assert!(fx.svc.ask_hook_open(BLOCK, "claude", Some("toolu_1"), DATABASE));
    a_moment().await;
    assert_eq!(fx.feishu.replies().iter().filter(|(_, _, c)| c.to_string().contains("is asking")).count(), 1);

    // What cannot be a question is refused, and changes nothing.
    assert!(!fx.svc.ask_hook_open(BLOCK, "", Some("toolu_2"), DATABASE));
    assert!(!fx.svc.ask_hook_open(BLOCK, "claude", Some("toolu_2"), "not json"));
    assert!(!fx.svc.ask_hook_open(BLOCK, "claude", Some("toolu_2"), "[]"));
    assert!(!fx.svc.ask_hook_open(" ", "claude", Some("toolu_2"), DATABASE));
    assert_eq!(fx.svc.active_ask_card(BLOCK), Some(card_id));
}

#[tokio::test]
async fn a_terminal_without_a_topic_or_a_bridge_that_may_not_type_gets_no_card() {
    // No topic: the question stays in the terminal.
    let fx = fixture();
    fx.bridge.add("block:shell", None);
    assert!(fx.svc.ask_hook_open("block:shell", "claude", Some("toolu_1"), DATABASE), "a well-formed request is accepted");
    a_moment().await;
    assert!(!fx.svc.has_active_ask("block:shell"));
    assert!(fx.feishu.sent().is_empty());

    // Inbound control off: Feishu could not answer, so it is not asked.
    let fx = fixture_with(json!({ "allow_inbound_control": false }));
    bound(&fx).await;
    assert!(fx.svc.ask_hook_open(BLOCK, "claude", Some("toolu_1"), DATABASE));
    a_moment().await;
    assert!(!fx.svc.has_active_ask(BLOCK));
    assert!(!fx.feishu.sent().iter().any(|s| format!("{s:?}").contains("is asking")));
}

#[tokio::test]
async fn a_button_of_the_ask_card_types_the_answer_and_the_card_says_answered() {
    let fx = fixture();
    bound(&fx).await;
    let (card_id, card) = ask(&fx, DATABASE, "toolu_1").await;
    let ask_id = ask_id_of(&card);
    fx.bridge.writes.lock().clear();

    // Someone else in the chat presses the button: the question is the owner's to answer.
    let stranger = action(&card_id, "ou_someone_else", &[("op", "ask_quick"), ("ask_id", &ask_id), ("opt_index", "1")], &[]);
    let refused = fx.svc.handle_inbound_event(FeishuInboundEvent::CardAction(stranger), json!({})).await.expect("an answer to the click");
    assert_eq!(refused["toast"]["content"], json!("Only the paired Fugue owner can control this session."));
    assert!(fx.svc.has_active_ask(BLOCK));
    assert!(typed(&fx).is_empty());

    let pick = action(&card_id, OWNER, &[("op", "ask_quick"), ("ask_id", &ask_id), ("opt_index", "1")], &[]);
    let answer = fx.svc.handle_inbound_event(FeishuInboundEvent::CardAction(pick.clone()), json!({})).await.expect("an answer to the click");
    assert_eq!(answer["toast"], json!({ "type": "success", "content": "Answer submitted." }));
    assert_eq!(answer["card"]["type"], json!("raw"));
    let resolved = answer["card"]["data"].to_string();
    assert!(resolved.contains("<text_tag color='green'>Answered</text_tag>"), "{resolved}");
    assert!(resolved.contains("PostgreSQL"), "{resolved}");
    assert!(!resolved.contains("ask_quick"), "nothing left to press");
    assert!(!fx.svc.has_active_ask(BLOCK));

    // PostgreSQL is the picker's second row: down, Enter.
    until("the keys", || typed(&fx).ends_with(b"\r")).await;
    assert_eq!(typed(&fx), b"\x1b[B\r");
    assert!(fx.bridge.writes.lock().iter().all(|(block, _)| block == BLOCK));

    // The callback's reply carried the card; the hook that follows the keys is Feishu's own answer.
    fx.svc.ask_hook_close(BLOCK, Some("toolu_1"), false, Some("PostgreSQL"));
    a_moment().await;
    assert!(fx.feishu.patches_of(&card_id).is_empty(), "the card is not turned into \"Answered in Terminal\"");

    // A second click, on a card that is over.
    let mut again = pick;
    again.event_id = "evt_again".into();
    let late = fx.svc.handle_inbound_event(FeishuInboundEvent::CardAction(again), json!({})).await.unwrap();
    assert_eq!(late["toast"], json!({ "type": "warning", "content": "This question is no longer active." }));
    assert_eq!(typed(&fx), b"\x1b[B\r", "nothing more is typed");
}

#[tokio::test]
async fn the_form_of_the_ask_card_answers_several_questions() {
    let fx = fixture();
    bound(&fx).await;
    let (card_id, card) = ask(&fx, FEATURES_AND_NAME, "toolu_1").await;
    let ask_id = ask_id_of(&card);
    assert!(card.contains("\"op\":\"ask_submit\""), "{card}");
    assert!(card.contains("opt_0_1") && card.contains("custom_1"), "{card}");
    fx.bridge.writes.lock().clear();

    // Nothing filled in: the form is refused and the question still waits.
    let empty = action(&card_id, OWNER, &[("op", "ask_submit"), ("ask_id", &ask_id)], &[]);
    let refused = fx.svc.handle_ask_card_action(&empty).unwrap();
    assert_eq!(refused["toast"], json!({ "type": "warning", "content": "Please select an option or enter an answer." }));
    assert!(fx.svc.has_active_ask(BLOCK));

    let filled = action(&card_id, OWNER, &[("op", "ask_submit"), ("ask_id", &ask_id)], &[("opt_0_1", "true"), ("custom_1", " atlas ")]);
    let answer = fx.svc.handle_ask_card_action(&filled).unwrap();
    assert_eq!(answer["toast"]["type"], json!("success"));
    let resolved = answer["card"]["data"].to_string();
    assert!(resolved.contains("Search") && resolved.contains("atlas"), "{resolved}");

    // The keys are the picker plan's (`compute_picker_actions`), in its order.
    let questions = crate::bridge::ask::protocol::parse_questions_json(FEATURES_AND_NAME);
    let submitted = crate::bridge::ask::card::parse_form_submission(&questions, &filled.form_value).unwrap();
    let mut expected: Vec<u8> = Vec::new();
    for step in crate::bridge::ask::protocol::compute_picker_actions(crate::bridge::ask::protocol::PickerKind::Claude, &questions, &submitted) {
        match step {
            crate::bridge::ask::protocol::PickerAction::Key(name) => expected.extend(match name.as_str() {
                "down" => b"\x1b[B".to_vec(),
                "space" => b" ".to_vec(),
                "enter" => b"\r".to_vec(),
                other => panic!("a key this test does not know: {other}"),
            }),
            crate::bridge::ask::protocol::PickerAction::Text { text, submit } => {
                expected.extend(text.as_bytes());
                if submit {
                    expected.push(b'\r');
                }
            }
            crate::bridge::ask::protocol::PickerAction::WaitForScreen { .. } => {}
        }
    }
    assert!(expected.windows(5).any(|w| w == b"atlas"), "the typed name is in the plan");
    until("the keys", || typed(&fx).len() >= expected.len()).await;
    assert_eq!(typed(&fx), expected);
}

#[tokio::test]
async fn an_answer_in_the_terminal_settles_the_card() {
    let fx = fixture();
    bound(&fx).await;
    fx.bridge.writes.lock().clear();

    // Answered: the hook after the tool carries what was chosen.
    let (first, _) = ask(&fx, DATABASE, "toolu_1").await;
    fx.svc.ask_hook_close(BLOCK, Some("toolu_other"), false, None);
    assert!(fx.svc.has_active_ask(BLOCK), "another call's hook is not this question's");
    fx.svc.ask_hook_close(BLOCK, Some("toolu_1"), false, Some("SQLite"));
    assert!(!fx.svc.has_active_ask(BLOCK));
    until("the card's update", || latest_patch(&fx, &first).is_some()).await;
    let settled = latest_patch(&fx, &first).unwrap();
    assert!(settled.contains("<text_tag color='blue'>Answered in Terminal</text_tag>"), "{settled}");
    assert!(settled.contains("SQLite"), "{settled}");
    assert!(!settled.contains("ask_quick"));

    // Cancelled: the tool failed.
    let (second, _) = ask(&fx, DATABASE, "toolu_2").await;
    fx.svc.ask_hook_close(BLOCK, Some("toolu_2"), true, None);
    until("the card's update", || latest_patch(&fx, &second).is_some()).await;
    assert!(latest_patch(&fx, &second).unwrap().contains("<text_tag color='neutral'>Cancelled</text_tag>"));

    // The turn ended with the question still open, or a new question came: answered in the terminal.
    let (third, _) = ask(&fx, DATABASE, "toolu_3").await;
    fx.svc.ask_turn_stopped(BLOCK);
    until("the card's update", || latest_patch(&fx, &third).is_some()).await;
    assert!(latest_patch(&fx, &third).unwrap().contains("Answered in Terminal"));
    let (fourth, _) = ask(&fx, DATABASE, "toolu_4").await;
    let (fifth, _) = ask_again(&fx, NAME_ONLY, "toolu_5", &fourth).await;
    until("the card's update", || latest_patch(&fx, &fourth).is_some()).await;
    assert!(latest_patch(&fx, &fourth).unwrap().contains("Answered in Terminal"));

    // The topic ends: the question is over with it.
    fx.svc.unbind_block(BLOCK);
    until("the card's update", || latest_patch(&fx, &fifth).is_some()).await;
    assert!(latest_patch(&fx, &fifth).unwrap().contains("Cancelled"));
    assert!(typed(&fx).is_empty(), "nothing was typed for answers the terminal gave");
}

/// A further question while `previous` still waits.
async fn ask_again(fx: &Fx, questions: &str, call_id: &str, previous: &str) -> (String, String) {
    assert!(fx.svc.ask_hook_open(BLOCK, "claude", Some(call_id), questions));
    until("the next Ask card", || fx.svc.active_ask_card(BLOCK).is_some_and(|id| id != previous)).await;
    let card_id = fx.svc.active_ask_card(BLOCK).unwrap();
    let card = fx.feishu.replies().into_iter().find(|(_, id, _)| *id == card_id).unwrap().2;
    (card_id, card.to_string())
}

#[tokio::test]
async fn the_owners_text_reply_answers_a_question_that_takes_text() {
    let fx = fixture();
    let b = bound(&fx).await;
    let (card_id, _) = ask(&fx, NAME_ONLY, "toolu_1").await;
    fx.bridge.writes.lock().clear();
    let reply = |text: &str, parent: Option<&str>| FeishuInboundMessage {
        event_id: format!("evt_{}", uuid::Uuid::new_v4()),
        message_id: format!("om_user_{}", uuid::Uuid::new_v4()),
        root_id: Some(b.root_message_id.clone()),
        parent_id: parent.map(str::to_string),
        chat_id: b.chat_id.clone().unwrap_or_default(),
        chat_type: "p2p".into(),
        sender_open_id: OWNER.into(),
        sender_type: "user".into(),
        message_type: "text".into(),
        text: text.into(),
        ..Default::default()
    };

    // A command is a command, not an answer.
    assert!(!fx.svc.try_consume_ask_text_reply(&reply("/status", None), Some(BLOCK)));
    assert!(fx.svc.has_active_ask(BLOCK));

    // A reply in the topic, through the topic's own inbound path.
    fx.svc.handle_topic_reply(reply("  atlas  ", None), BLOCK.to_string()).await;
    assert!(!fx.svc.has_active_ask(BLOCK));
    until("the keys", || typed(&fx).ends_with(b"\r")).await;
    assert_eq!(typed(&fx), b"atlas\r", "typed once, as the answer, not again as a prompt");
    until("the card's update", || latest_patch(&fx, &card_id).is_some()).await;
    let settled = latest_patch(&fx, &card_id).unwrap();
    assert!(settled.contains("<text_tag color='green'>Answered</text_tag>") && settled.contains("atlas"), "{settled}");
    assert!(binding(&fx).unwrap().pending_turn_prompt.is_none(), "the answer is not a new turn's prompt");

    // A question with fixed choices takes text only as a reply to its card.
    let (choice_card, _) = ask(&fx, NO_TYPING, "toolu_2").await;
    assert!(!fx.svc.try_consume_ask_text_reply(&reply("yes please", None), Some(BLOCK)));
    assert!(fx.svc.has_active_ask(BLOCK));
    assert!(fx.svc.try_consume_ask_text_reply(&reply("yes please", Some(&choice_card)), None));
    assert!(!fx.svc.has_active_ask(BLOCK));
}

#[tokio::test]
async fn a_waiting_question_holds_back_the_turns_completion_mention() {
    let fx = fixture();
    bound(&fx).await;
    set_record(&fx, BLOCK, &["Claude Code ready", "> earlier", "", "⏺ Earlier reply."]);
    fx.svc.sync_tick().await;
    fx.feishu.clear();
    deliver_prompt(&fx, "set up the project").await;
    let progress_card = fx.feishu.replies()[0].1.clone();
    fx.bridge.set_phase(BLOCK, Phase::Working, 2);
    set_record(&fx, BLOCK, &["Claude Code ready", "> earlier", "", "⏺ Earlier reply.", "", "> set up the project", "", "⏺ One thing first."]);
    fx.svc.sync_tick().await;
    assert!(binding(&fx).unwrap().pending_completion_notify_open_id.is_some());

    // The agent asks, and looks idle while it waits.
    let (ask_card, _) = ask(&fx, DATABASE, "toolu_1").await;
    fx.bridge.set_phase(BLOCK, Phase::Done, 2);
    fx.svc.sync_tick().await;
    assert!(binding(&fx).unwrap().pending_completion_notify_open_id.is_some(), "the turn is not over: its mention is kept");
    assert!(
        fx.feishu.patches_of(&progress_card).iter().all(|card| !card.contains("<at id=")),
        "the Ask card calls the owner, not the turn's card"
    );

    // Answered in the terminal; the turn then ends and mentions the owner.
    fx.svc.ask_hook_close(BLOCK, Some("toolu_1"), false, Some("SQLite"));
    until("the card's update", || latest_patch(&fx, &ask_card).is_some()).await;
    set_record(
        &fx,
        BLOCK,
        &["Claude Code ready", "> earlier", "", "⏺ Earlier reply.", "", "> set up the project", "", "⏺ One thing first.", "  Done with SQLite."],
    );
    fx.bridge.set_phase(BLOCK, Phase::Done, 3);
    fx.svc.sync_tick().await;
    assert!(binding(&fx).unwrap().pending_completion_notify_open_id.is_none());
    assert!(fx.feishu.sent().iter().any(|s| matches!(s, Sent::Patch { card, .. } | Sent::Reply { card, .. } if card.to_string().contains("Done with SQLite.") && card.to_string().contains(&format!("<at id={OWNER}></at>")))));
}

#[tokio::test]
async fn switching_the_bridge_off_cancels_the_waiting_questions() {
    let fx = fixture();
    bound(&fx).await;
    let (card_id, _) = ask(&fx, DATABASE, "toolu_1").await;
    fx.svc.ask_reset_all();
    assert!(!fx.svc.has_active_ask(BLOCK));
    until("the card's update", || latest_patch(&fx, &card_id).is_some()).await;
    assert!(latest_patch(&fx, &card_id).unwrap().contains("Cancelled"));
}
