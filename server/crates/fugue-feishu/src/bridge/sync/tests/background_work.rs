//! A turn that is over while work it started goes on (Claude Code's "1 shell still running"):
//! its status goes on saying working, and its card ends all the same, as the app's did with the
//! agent's `Stop` hook. What the agent writes when that work wakes it is another card's.

use super::next_card::{at_owner, exchange, text_of};
use super::own_message::{recalled, standing};
use super::*;
use fugue_agents::detect::ProcessFacts;
use fugue_agents::machine::{ActivityMachine, Signal};
use fugue_protocol::ProgramStatusRecord;

const BACKGROUND_TURN_ENDED: &str = include_str!("../../../../../fugue-agents/tests/fixtures/activity/claude-background-turn-ended.json");

/// What Claude Code reported when a prompt came while commands of it ran, and what each of its
/// turns began with: a prompt (`/clear` before it), or nothing but a command that was over.
const RECORDED: [(&str, &str, &[&str]); 4] = [
    ("a prompt", include_str!("../../../../../fugue-agents/tests/fixtures/activity/claude-background-interject.json"), &["start two", "say hi", "", ""]),
    (
        "a prompt that needs a tool",
        include_str!("../../../../../fugue-agents/tests/fixtures/activity/claude-background-interject-with-a-tool.json"),
        &["start two", "wait and say hi", ""],
    ),
    (
        "a prompt beside the last one, then a key",
        include_str!("../../../../../fugue-agents/tests/fixtures/activity/claude-background-interject-then-typed.json"),
        &["start two", "", "say hi", ""],
    ),
    ("/clear", include_str!("../../../../../fugue-agents/tests/fixtures/activity/claude-background-cleared.json"), &["start two", "/clear say hi", "", ""]),
];

/// Claude Code in the terminal, its status reports read by the server's own rules.
struct Claude<'a> {
    fx: &'a Fx,
    machine: ActivityMachine,
    now: i64,
    /// The reports' states and since when, kept while a state stays, as the server does.
    since: HashMap<String, (i32, i64)>,
    conversation: &'static str,
}

impl<'a> Claude<'a> {
    fn new(fx: &'a Fx) -> Self {
        let mut machine = ActivityMachine::new(0, false);
        let process = ProcessFacts { program_name: "claude".into(), title: "✳ Claude Code".into(), foreground_group: 100, ..Default::default() };
        machine.apply(Signal::Process(process), 0);
        Self { fx, machine, now: 0, since: HashMap::new(), conversation: "claude:s1" }
    }
    /// It reports `records` (as in the fixtures), and its record holds `turns`.
    fn reports(&mut self, records: &Value, turns: &[fugue_conversations::dual_track::TranscriptTurn]) {
        self.now += 1000;
        let text = |r: &Value, key: &str| r[key].as_str().unwrap_or_default().to_string();
        self.since.retain(|id, _| records.get(id).is_some());
        let records: std::collections::BTreeMap<_, _> = records.as_object().unwrap().iter().map(|(id, r)| {
            let state = match r["state"].as_str() {
                Some("idle") => 0,
                Some("working") => 1,
                Some("done") => 2,
                Some("blocked") => 3,
                other => panic!("{other:?}"),
            };
            let since = self.since.get(id).filter(|(was, _)| *was == state).map_or(self.now, |(_, since)| *since);
            self.since.insert(id.clone(), (state, since));
            let record = ProgramStatusRecord {
                id: id.clone(),
                state,
                kind: 0,
                progress: -1,
                app: text(r, "app"),
                message: text(r, "msg"),
                title: text(r, "title"),
                updated_at_ms: since,
                seen: false,
            };
            (id.clone(), record)
        }).collect();
        self.machine.apply(Signal::Records(records), self.now);
        let activity = self.machine.activity().clone();
        self.fx.track_a.0.lock().insert(BLOCK.into(), record(self.conversation, turns.to_vec()));
        self.fx.bridge.edit(BLOCK, |b| b.activity = Some(activity));
    }
    fn phase(&self) -> Phase {
        self.machine.activity().phase
    }
    /// Another client says that it sent a prompt, and the agent does not take it.
    fn a_prompt_goes_unheard(&mut self) {
        let sent = Signal::PromptSent { prompt_id: "p1".into(), client: "deck".into(), text_sha256: None };
        self.machine.apply(sent, self.now);
        self.now += fugue_agents::machine::PROMPT_HOLD_MS + 1;
        self.machine.tick(self.now);
        let activity = self.machine.activity().clone();
        self.fx.bridge.edit(BLOCK, |b| b.activity = Some(activity));
    }
    /// The user looks at the terminal: its unseen dot goes.
    fn is_seen(&mut self) {
        self.machine.apply(Signal::Seen, self.now);
        let activity = self.machine.activity().clone();
        self.fx.bridge.edit(BLOCK, |b| b.activity = Some(activity));
    }
}

/// The turn is over, and these commands it started run on: one by one with their ids, or only
/// counted.
fn left(shells: &[&str], counted_only: bool) -> Value {
    let n = shells.len();
    let mut records = json!({ "": { "state": "working", "app": "claude-code", "msg": format!("{n} shell{} still running", if n == 1 { "" } else { "s" }) } });
    for id in shells.iter().filter(|_| !counted_only) {
        records[*id] = json!({ "state": "working", "app": "claude-code", "title": "wait" });
    }
    records
}

/// The same as Claude Code reports it from the first prompt on that came while they ran.
fn done_beside(shells: &[&str]) -> Value {
    let mut records = left(shells, false);
    records[""] = json!({ "state": "done", "app": "claude-code" });
    records
}

fn over() -> Value {
    json!({ "": { "state": "done", "app": "claude-code" } })
}

fn says(message: &str) -> Value {
    json!({ "": { "state": "working", "app": "claude-code", "msg": message } })
}

/// The fixture's reports: at work, the turn over with a shell still running, all over.
fn fixture_reports() -> Vec<Value> {
    let fixture: Value = serde_json::from_str(BACKGROUND_TURN_ENDED).unwrap();
    let reports: Vec<Value> = fixture["steps"].as_array().unwrap().iter().filter_map(|s| s.get("records").cloned()).collect();
    assert_eq!(reports.len(), 3);
    reports
}

/// User report 2026-12-23: every reply of a conversation that waits on a background command went
/// into one card, and nobody was told when the turn was over. The card ends with the turn; the
/// wake-up, seen by the server at work or only when it is over again, gets a card of its own; so
/// does a prompt typed or sent meanwhile. With a restart while the shell runs, too.
#[tokio::test]
async fn a_turn_ends_though_a_shell_it_started_goes_on() {
    for next in ["woken", "woken unseen", "woken, another shell", "typed", "from Feishu"] {
        for repost in [false, true] {
            for restart in [false, true] {
                let case = format!("{next}, repost={repost} restart={restart}");
                let fx = fixture_with(json!({ "repost_finished_turn_cards": repost }));
                bound(&fx).await;
                let mut claude = Claude::new(&fx);
                let [working, shell_left, over] = <[Value; 3]>::try_from(fixture_reports()).unwrap();
                let mut turns = exchange(1, "build it in the background", "Starting it.");
                claude.reports(&working, &turns);
                fx.svc.sync_tick().await;
                let progress = binding(&fx).unwrap().streaming_message_id;

                turns[1].text = "Starting it.\n\nStarted; waiting.".into();
                claude.reports(&shell_left, &turns);
                assert_eq!(claude.phase(), Phase::Working, "the terminal goes on counting as working");
                // What a scheduled run's end is told by, too (`has_explicit_quiescent_agent_state`).
                assert_eq!(block_state(&fx.bridge.get_block(BLOCK).unwrap()), TopicActivityState::Working);
                fx.svc.sync_tick().await;
                let b = binding(&fx).unwrap();
                assert_eq!((b.activity_state, b.pending_completion_notify_open_id), (TopicActivityState::Done, None), "{case}");
                let first = b.streaming_message_id;
                assert_eq!(first != progress, repost, "{case}");
                let ended = fx.feishu.sent().into_iter().rev().find_map(|s| match s {
                    Sent::Reply { id, card, .. } | Sent::Patch { id, card } if id == first => Some(card.to_string()),
                    _ => None,
                });
                let ended = ended.unwrap();
                assert!(ended.contains("Started; waiting.") && ended.contains(&at_owner()) && ended.contains(">Done"), "{case}: {ended}");
                fx.feishu.clear();

                let (svc, feishu) = if restart {
                    restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>)
                } else {
                    (Arc::clone(&fx.svc), Arc::clone(&fx.feishu))
                };
                for _ in 0..2 {
                    claude.reports(&shell_left, &turns);
                    svc.sync_tick().await;
                }
                assert!(feishu.replies().is_empty() && feishu.patches_of(&first).is_empty(), "{case}: nothing while it waits: {:?}", feishu.sent());

                match next {
                    "typed" => turns.extend(exchange(2, "how far is it?", "The build is done.")),
                    "from Feishu" => {
                        svc.note_prompt_delivered_to_topic(BLOCK, "how far is it?", Some(OWNER)).await;
                        // Not taken by the agent yet: its card waits, and alerts nobody.
                        svc.sync_tick().await;
                        let b = svc.topics.read().binding(BLOCK).cloned().unwrap();
                        assert!(b.activity_state == TopicActivityState::Working && b.pending_completion_notify_open_id.is_some(), "{case}");
                        turns.extend(exchange(2, "how far is it?", "The build is done."));
                    }
                    _ => turns[1].text += "\n\nThe build is done.",
                }
                claude.reports(&says("Thinking"), &turns);
                if next != "woken unseen" && next != "woken, another shell" {
                    svc.sync_tick().await;
                }
                turns.last_mut().unwrap().text += "\n\nAll tests pass.";
                let last = if next == "woken, another shell" {
                    json!({ "": { "state": "working", "app": "claude-code", "msg": "1 shell still running" }, "bq2": { "state": "working", "app": "claude-code", "title": "sleep 5" } })
                } else {
                    over
                };
                for _ in 0..2 {
                    claude.reports(&last, &turns);
                    svc.sync_tick().await;
                }
                let shown = standing(&[&feishu]);
                assert_eq!(shown.len(), 1, "{case}: one new card: {shown:#?}");
                let card = &shown[0].1;
                assert!(card.contains("The build is done.") && card.contains("All tests pass.") && card.contains(&at_owner()), "{case}: {card}");
                assert!(card.contains(">Done") && !card.contains("Started; waiting."), "{case}: {card}");
                // A prompt closes the card before it once more, with the same text.
                let prompted = matches!(next, "typed" | "from Feishu");
                let touched = feishu.patches_of(&first);
                assert!(touched.iter().all(|c| prompted && c.contains("Started; waiting.") && c.contains(&at_owner())), "{case}: {touched:?}");
                assert!(!recalled(&[&feishu]).contains(&first), "{case}");
            }
        }
    }
}

/// The turn's last words reach the record after its status says it is over: they are its own.
#[tokio::test]
async fn the_late_end_of_such_a_turn_goes_into_its_card() {
    let fx = fixture();
    bound(&fx).await;
    let mut claude = Claude::new(&fx);
    let reports = fixture_reports();
    let mut turns = exchange(1, "build it in the background", "Starting it.");
    for report in &reports[..2] {
        claude.reports(report, &turns);
        fx.svc.sync_tick().await;
    }
    turns[1].text += "\n\nStarted; waiting.";
    claude.reports(&reports[1], &turns);
    fx.svc.sync_tick().await;
    let shown = binding(&fx).unwrap().streaming_message_id;
    assert!(fx.feishu.patches_of(&shown).pop().unwrap().contains("Started; waiting."));
    assert!(fx.feishu.replies().is_empty(), "{:?}", fx.feishu.sent());
}

/// Also when nothing more comes on the terminal, with a shell left running or not
/// (`testStopHookWithMidHTTPProgressLineStillSchedulesPostCompletionRecheck`).
#[tokio::test]
async fn last_words_written_late_are_shown_though_the_terminal_is_quiet() {
    for rest in [left(&["bq1"], true), done_beside(&["bq1"]), over()] {
        let fx = fixture();
        bound(&fx).await;
        let mut claude = Claude::new(&fx);
        let mut turns = exchange(1, "build it", "Starting it.");
        for report in [says("Thinking"), rest.clone()] {
            claude.reports(&report, &turns);
            fx.svc.sync_tick().await;
        }
        turns[1].text += "\n\nStarted.";
        fx.track_a.0.lock().insert(BLOCK.into(), record("claude:s1", turns));
        fx.svc.sync_tick().await;
        let card = binding(&fx).unwrap().streaming_message_id;
        assert!(fx.feishu.patches_of(&card).pop().unwrap().contains("Started."), "{rest}");
        let sent = fx.feishu.sent().len();
        fx.svc.sync_tick().await;
        assert_eq!(fx.feishu.sent().len(), sent, "{rest}: and that is all");
    }
}

/// The turn is not over: a tool whose description says "still running", a subagent it waits for.
#[tokio::test]
async fn a_turn_under_way_is_not_taken_for_over() {
    let waits = json!({
        "": { "state": "working", "app": "claude-code", "msg": "" },
        "a04b8b": { "state": "working", "app": "claude-code", "title": "Explore" }
    });
    let mut done_beside_a_subagent = done_beside(&["bq1"]);
    done_beside_a_subagent["a04b8b"] = waits["a04b8b"].clone();
    let under_way = [says("Check whether the server is still running"), says("1. Check if the shell is still running"), waits, done_beside_a_subagent];
    for report in under_way {
        let fx = fixture_with(json!({ "repost_finished_turn_cards": true }));
        bound(&fx).await;
        let mut claude = Claude::new(&fx);
        let turns = exchange(1, "restart it", "Looking.");
        for _ in 0..2 {
            claude.reports(&report, &turns);
            fx.svc.sync_tick().await;
        }
        let b = binding(&fx).unwrap();
        assert_eq!(b.activity_state, TopicActivityState::Working, "{report}");
        assert!(b.pending_completion_notify_open_id.is_some() && recalled(&[&fx.feishu]).is_empty(), "{report}");
    }
}

/// The turn ends and the next one, sent while the agent worked, begins before the server looks:
/// each has its card and its alert, with commands beside them or without.
#[tokio::test]
async fn a_turn_that_follows_at_once_ends_as_any_other() {
    for rest in [over(), left(&["bq1"], false), done_beside(&["bq1"])] {
        for repost in [false, true] {
            let case = format!("repost={repost} {rest}");
            let fx = fixture_with(json!({ "repost_finished_turn_cards": repost }));
            bound(&fx).await;
            let mut claude = Claude::new(&fx);
            let mut turns = exchange(1, "build it", "Starting it.");
            claude.reports(&says("Thinking"), &turns);
            fx.svc.sync_tick().await;
            turns[1].text += "\n\nStarted.";
            claude.reports(&rest, &turns);
            turns.extend(exchange(2, "how far is it?", "Half way."));
            for _ in 0..2 {
                claude.reports(&says("Thinking"), &turns);
                fx.svc.sync_tick().await;
            }
            let card = standing(&[&fx.feishu]).pop().unwrap().1;
            assert!(card.contains("Half way.") && card.contains(">Working") && !card.contains(&at_owner()), "{case}: {card}");
            assert_eq!(alerted(&[&fx.feishu]).len(), 1, "{case}: the first is over: {:?}", fx.feishu.sent());
            for _ in 0..2 {
                claude.reports(&rest, &turns);
                fx.svc.sync_tick().await;
            }
            let card = standing(&[&fx.feishu]).pop().unwrap().1;
            assert!(card.contains("Half way.") && card.contains(">Done") && card.contains(&at_owner()), "{case}: {card}");
            assert_eq!(alerted(&[&fx.feishu]).len(), 2, "{case}: {:?}", fx.feishu.sent());
        }
    }
}

/// A topic opened for a terminal in that state shows the turn as over, and takes no late alert.
#[tokio::test]
async fn a_topic_opened_while_only_a_shell_runs_shows_the_turn_as_over() {
    let fx = fixture();
    fx.bridge.add(BLOCK, Some("claude"));
    let mut claude = Claude::new(&fx);
    let turns = exchange(1, "build it in the background", "Started; waiting.");
    for report in &fixture_reports()[..2] {
        claude.reports(report, &turns);
    }
    for _ in 0..2 {
        fx.svc.sync_tick().await;
    }
    assert_eq!(binding(&fx).unwrap().activity_state, TopicActivityState::Done);
    let card = standing(&[&fx.feishu]).pop().unwrap().1;
    assert!(card.contains("Started; waiting.") && card.contains(">Done"), "{card}");
}

/// The cards on which the owner is mentioned: every one alerted once, when it was sent or, as
/// far as Feishu shows it, when the mention came to it.
fn alerted(feishus: &[&Feishu]) -> Vec<String> {
    let mut ids: Vec<String> = Vec::new();
    for sent in feishus.iter().flat_map(|f| f.sent()) {
        if let Sent::Reply { id, card, .. } | Sent::Patch { id, card } = sent {
            if card.to_string().contains(&at_owner()) && !ids.contains(&id) {
                ids.push(id);
            }
        }
    }
    ids
}

/// The wake-up began and ended between two looks of the server, and as many commands run on as
/// before: the same one all the time, or others of which Claude Code only gives the number.
#[tokio::test]
async fn a_wake_up_the_server_never_saw_gets_its_card_though_as_much_runs_on() {
    for counted_only in [false, true] {
        for repost in [false, true] {
            let case = format!("counted_only={counted_only} repost={repost}");
            let fx = fixture_with(json!({ "repost_finished_turn_cards": repost }));
            bound(&fx).await;
            let mut claude = Claude::new(&fx);
            let mut turns = exchange(1, "watch the build", "Watching.");
            for report in [says("Thinking"), left(&["bq1"], counted_only)] {
                claude.reports(&report, &turns);
                fx.svc.sync_tick().await;
            }
            // What the user does with the terminal is no wake-up, nor is a prompt the agent does
            // not take: the turn's last words are its own.
            claude.is_seen();
            claude.a_prompt_goes_unheard();
            turns[1].text += "\n\nI will tell you.";
            claude.reports(&left(&["bq1"], counted_only), &turns);
            fx.svc.sync_tick().await;
            let first_card = binding(&fx).unwrap().streaming_message_id;
            assert_eq!(alerted(&[&fx.feishu]).len(), 1, "{case}");
            fx.feishu.clear();

            turns[1].text += "\n\nThe build is done.";
            claude.reports(&says("Thinking"), &turns);
            claude.reports(&left(&["bq1"], counted_only), &turns);
            for _ in 0..2 {
                fx.svc.sync_tick().await;
            }
            assert!(fx.feishu.patches_of(&first_card).is_empty() && recalled(&[&fx.feishu]).is_empty(), "{case}: {:?}", fx.feishu.sent());
            let shown = standing(&[&fx.feishu]);
            assert_eq!((shown.len(), alerted(&[&fx.feishu]).len()), (1, 1), "{case}: {shown:#?}");
            assert!(shown[0].1.contains("The build is done.") && !shown[0].1.contains("I will tell you."), "{case}: {}", shown[0].1);
        }
    }
}

/// The user goes on while the last turn is over, with commands running on or not: the prompt is
/// in the record, or sent from Feishu, before the agent says that it works on it. Nobody is told
/// that the new turn is over before it is, and its end is not missed.
#[tokio::test]
async fn a_prompt_the_agent_has_not_taken_yet_alerts_nobody() {
    for from_feishu in [false, true] {
        for rest in [left(&["bq1"], false), left(&["bq1"], true), done_beside(&["bq1"]), over()] {
            for repost in [false, true] {
                let case = format!("from_feishu={from_feishu} repost={repost} {rest}");
                let fx = fixture_with(json!({ "repost_finished_turn_cards": repost }));
                bound(&fx).await;
                let mut claude = Claude::new(&fx);
                let mut turns = exchange(1, "watch the build", "Watching.");
                for report in [says("Thinking"), rest.clone()] {
                    claude.reports(&report, &turns);
                    fx.svc.sync_tick().await;
                }
                fx.feishu.clear();
                if from_feishu {
                    deliver_prompt(&fx, "how far is it?").await;
                } else {
                    turns.push(exchange(2, "how far is it?", "").remove(0));
                }
                for _ in 0..3 {
                    claude.reports(&rest, &turns);
                    fx.svc.sync_tick().await;
                }
                let new = binding(&fx).unwrap().streaming_message_id;
                let waiting = standing(&[&fx.feishu]).pop().expect(&case).1;
                assert!(waiting.contains("how far is it?") && waiting.contains(">Working") && !waiting.contains(&at_owner()), "{case}: {waiting}");
                if from_feishu {
                    turns.push(exchange(2, "how far is it?", "").remove(0));
                }
                turns.push(exchange(2, "", "Half way.").remove(1));
                for report in [says("Thinking"), rest.clone(), rest.clone()] {
                    claude.reports(&report, &turns);
                    fx.svc.sync_tick().await;
                }
                let shown = standing(&[&fx.feishu]);
                assert_eq!(shown.len(), 1, "{case}: {shown:#?}");
                assert!(shown[0].1.contains("Half way.") && shown[0].1.contains(">Done") && shown[0].1.contains(&at_owner()), "{case}: {}", shown[0].1);
                assert_eq!(recalled(&[&fx.feishu]), if repost { vec![new] } else { vec![] }, "{case}: its end goes out as a new message");
            }
        }
    }
}

/// A prompt from Feishu the agent never takes: its card stops waiting, and alerts nobody.
#[tokio::test]
async fn a_prompt_the_agent_never_takes_alerts_nobody() {
    for rest in [left(&["bq1"], false), done_beside(&["bq1"]), over()] {
        let fx = fixture_with(json!({ "repost_finished_turn_cards": true }));
        fx.svc.set_sync_timing(SyncTiming { pending_turn_bridge_window: 0.15, ..fx.svc.sync.timing() });
        bound(&fx).await;
        let mut claude = Claude::new(&fx);
        let turns = exchange(1, "watch the build", "Watching.");
        for report in [says("Thinking"), rest.clone()] {
            claude.reports(&report, &turns);
            fx.svc.sync_tick().await;
        }
        fx.feishu.clear();
        deliver_prompt(&fx, "how far is it?").await;
        fx.svc.sync_tick().await;
        tokio::time::sleep(Duration::from_millis(200)).await;
        for _ in 0..2 {
            claude.reports(&rest, &turns);
            fx.svc.sync_tick().await;
        }
        let card = binding(&fx).unwrap().streaming_message_id;
        assert!(!alerted(&[&fx.feishu]).contains(&card) && recalled(&[&fx.feishu]).is_empty(), "{rest}: {:?}", fx.feishu.sent());
        assert!(!standing(&[&fx.feishu]).pop().unwrap().1.contains(">Working"), "{rest}");
        assert_eq!(binding(&fx).unwrap().pending_completion_notify_open_id, None, "{rest}");
    }
}

/// The topics before this one took their time (each update waits for Feishu), and the agent woke
/// up and began to write meanwhile. It is asked anew when its turn comes: with the state it had
/// when the round began, its new words went to the finished card.
#[tokio::test]
async fn a_topic_is_looked_at_as_it_is_when_its_turn_comes() {
    let fx = fixture_with(json!({ "repost_finished_turn_cards": true }));
    bound(&fx).await;
    let mut claude = Claude::new(&fx);
    let mut turns = exchange(1, "watch the build", "Watching.");
    for report in [says("Thinking"), left(&["bq1"], true)] {
        claude.reports(&report, &turns);
        fx.svc.sync_tick().await;
    }
    let finished = binding(&fx).unwrap().streaming_message_id;
    fx.feishu.clear();

    // Another topic, looked at first (by its id), whose card is updated.
    let other = "block:agent-0";
    fx.bridge.add(other, Some("claude"));
    fx.bridge.set_phase(other, Phase::Working, 1);
    fx.track_a.0.lock().insert(other.into(), record("claude:other", exchange(1, "elsewhere", "Begun.")));
    fx.svc.sync_tick().await;
    fx.track_a.0.lock().insert(other.into(), record("claude:other", exchange(1, "elsewhere", "Begun. More.")));
    turns[1].text += "\n\nThe build is done.";
    let mut awake = claude.machine.activity().clone();
    awake.background = None;
    awake.working.as_mut().unwrap().sub = fugue_protocol::WorkingSub::Turn;
    awake.own_turn += 1;
    let (bridge, track_a) = (Arc::clone(&fx.bridge), Arc::clone(&fx.track_a));
    *fx.feishu.on_patch.lock() = Some(Box::new(move || {
        bridge.edit(BLOCK, |b| b.activity = Some(awake.clone()));
        track_a.0.lock().insert(BLOCK.into(), record("claude:s1", turns.clone()));
    }));
    fx.bridge.edit(BLOCK, |_| {});
    fx.bridge.edit(other, |_| {});
    fx.svc.sync_tick().await;
    assert!(fx.feishu.patches_of(&finished).is_empty(), "{:?}", fx.feishu.patches_of(&finished));
    let card = binding(&fx).unwrap().streaming_message_id;
    let shown = standing(&[&fx.feishu]).into_iter().find(|(id, _)| *id == card).unwrap().1;
    assert!(card != finished && shown.contains("The build is done.") && shown.contains(">Working") && !shown.contains(&at_owner()), "{shown}");
}

// MARK: - A long conversation

/// One conversation that goes on for long, and what has come of it on Feishu so far.
struct Long<'a> {
    claude: Claude<'a>,
    svc: Arc<FeishuService>,
    feishus: Vec<Arc<Feishu>>,
    turns: Vec<fugue_conversations::dual_track::TranscriptTurn>,
    /// The commands that run on in the background.
    shells: Vec<&'static str>,
    /// A turn that ends while they do is reported as done.
    says_done: bool,
    /// Every card that is done with: a word of its round, its id and its text.
    done: Vec<(&'static str, String, String)>,
    /// How often the user was told something so far.
    alerts: usize,
    case: String,
}

impl Long<'_> {
    fn standing(&self) -> Vec<(String, String)> {
        let feishus: Vec<&Feishu> = self.feishus.iter().map(|f| f.as_ref()).collect();
        standing(&feishus).into_iter().filter(|(id, _)| id.starts_with("om_seg_")).collect()
    }
    fn card_with(&self, words: &str) -> (String, String) {
        let found: Vec<_> = self.standing().into_iter().filter(|(_, card)| card.contains(words)).collect();
        assert_eq!(found.len(), 1, "{}: {words:?} is on one card: {found:#?}", self.case);
        found.into_iter().next().unwrap()
    }
    /// The server looks: nobody is told too much or too little, and what is done with stays.
    async fn look(&self) {
        self.svc.sync_tick().await;
        let feishus: Vec<&Feishu> = self.feishus.iter().map(|f| f.as_ref()).collect();
        assert_eq!(alerted(&feishus).len(), self.alerts, "{}, after {:?}", self.case, self.done.last().map(|d| d.0));
        for (words, id, text) in &self.done {
            let (now, card) = self.card_with(words);
            assert_eq!((&now, &text_of(&serde_json::from_str(&card).unwrap())), (id, text), "{}: {words:?} is done with", self.case);
        }
    }
    fn rest(&self) -> Value {
        match self.shells.is_empty() {
            true => over(),
            false if self.says_done => done_beside(&self.shells),
            false => left(&self.shells, true),
        }
    }
    fn works(&mut self) {
        self.claude.reports(&says("Thinking"), &self.turns);
    }
    fn rests(&mut self) {
        let rest = self.rest();
        self.claude.reports(&rest, &self.turns);
    }
    fn asked(&mut self, prompt: &str) {
        let n = self.turns.len();
        self.turns.push(exchange(n, prompt, "").remove(0));
    }
    fn writes(&mut self, words: &str) {
        match self.turns.last_mut() {
            Some(last) if last.id.starts_with("a-") => last.text += &format!("\n\n{words}"),
            _ => self.turns.push(exchange(self.turns.len(), "", words).remove(1)),
        }
    }
    /// The round is over: its card says so, with everything on it, and tells the user.
    async fn round_over(&mut self, words: &'static str) {
        self.alerts += 1;
        self.look().await;
        let (id, card) = self.card_with(words);
        assert!(card.contains(">Done") && card.contains(&at_owner()), "{}: {card}", self.case);
        self.done.push((words, id, text_of(&serde_json::from_str(&card).unwrap())));
        self.look().await;
    }
}

/// The conversation this is all for: commands wait in the background all the time, end one after
/// another and wake the agent, seen by the server or not, and the user goes on in between, in the
/// terminal and from Feishu. Every round has its card, tells the user once when it is over (and
/// when it waits for an approval), and what is done with stays as it is. With the server
/// restarted after any of the rounds, too.
#[tokio::test]
async fn a_long_conversation_with_commands_waiting_in_the_background_all_the_time() {
    for (repost, says_done) in [(false, false), (false, true), (true, false), (true, true)] {
        for restart_after in 0..10 {
            let fx = fixture_with(json!({ "repost_finished_turn_cards": repost }));
            fx.bridge.add(BLOCK, Some("claude"));
            fx.svc.sync_tick().await;
            let mut long = Long {
                claude: Claude::new(&fx),
                svc: Arc::clone(&fx.svc),
                feishus: vec![Arc::clone(&fx.feishu)],
                turns: Vec::new(),
                shells: vec!["bq1", "bq2", "bq3"],
                says_done: false,
                done: Vec::new(),
                alerts: 0,
                case: format!("repost={repost} says_done={says_done} restart_after={restart_after}"),
            };
            for round in 1..=10 {
                match round {
                    1 => {
                        long.asked("start three builds");
                        long.works();
                        long.look().await;
                        long.writes("Three builds are running.");
                        long.rests();
                        long.round_over("Three builds are running.").await;
                    }
                    // The first ends and wakes it.
                    2 => {
                        long.shells.remove(0);
                        long.works();
                        long.look().await;
                        long.writes("Build one passed.");
                        long.works();
                        long.look().await;
                        long.rests();
                        long.round_over("Build one passed.").await;
                    }
                    // The next too, between two looks, and another is started in its place.
                    3 => {
                        long.shells = vec!["bq3", "bq4"];
                        long.writes("Build two failed, it runs again.");
                        long.works();
                        long.rests();
                        long.round_over("Build two failed, it runs again.").await;
                        long.claude.is_seen();
                        long.look().await;
                    }
                    // The user asks in the terminal, and the agent sends a message of its own.
                    4 => {
                        long.says_done = says_done;
                        long.asked("what is left?");
                        for _ in 0..2 {
                            long.rests();
                            long.look().await;
                        }
                        long.writes("Two builds are left.");
                        long.works();
                        long.look().await;
                        long.svc.handle_feishu_cli("send", &json!({ "text": "Build three, build four." }), Some(BLOCK)).await.unwrap();
                        let (id, card) = long.card_with("Two builds are left.");
                        long.done.push(("Two builds are left.", id, text_of(&serde_json::from_str(&card).unwrap())));
                        long.look().await;
                        long.writes("I sent you the list.");
                        long.rests();
                        long.round_over("I sent you the list.").await;
                    }
                    // The user asks from Feishu; it takes a while, and asks for an approval.
                    5 => {
                        long.svc.note_prompt_delivered_to_topic(BLOCK, "clean up", Some(OWNER)).await;
                        for _ in 0..2 {
                            long.rests();
                            long.look().await;
                        }
                        long.asked("clean up");
                        long.writes("Removing the old files.");
                        long.works();
                        long.look().await;
                        long.alerts += 1;
                        for _ in 0..2 {
                            let turns = long.turns.clone();
                            long.claude.reports(&json!({ "": { "state": "blocked", "app": "claude-code", "msg": "rm" } }), &turns);
                            long.look().await;
                        }
                        long.works();
                        long.look().await;
                        long.writes("All clean.");
                        long.rests();
                        // The card that asked has its mention: only a new message tells more.
                        long.alerts -= !repost as usize;
                        long.round_over("All clean.").await;
                    }
                    6 => {
                        long.shells = vec!["bq4"];
                        long.writes("Build three passed.");
                        long.works();
                        long.rests();
                        long.round_over("Build three passed.").await;
                    }
                    // Something else woke it, and the same command waits on.
                    7 => {
                        long.writes("It is five o'clock.");
                        long.works();
                        long.rests();
                        long.round_over("It is five o'clock.").await;
                    }
                    8 => {
                        long.shells.clear();
                        long.works();
                        long.look().await;
                        long.writes("All builds are done.");
                        long.rests();
                        long.round_over("All builds are done.").await;
                    }
                    // Nothing runs on any more: the same in the terminal and from Feishu.
                    9 => {
                        long.asked("write the report");
                        long.rests();
                        long.look().await;
                        long.works();
                        long.look().await;
                        long.writes("The report is written.");
                        long.rests();
                        long.round_over("The report is written.").await;
                    }
                    _ => {
                        long.svc.note_prompt_delivered_to_topic(BLOCK, "thanks", Some(OWNER)).await;
                        long.rests();
                        long.look().await;
                        long.asked("thanks");
                        long.writes("You are welcome.");
                        long.works();
                        long.look().await;
                        long.rests();
                        long.round_over("You are welcome.").await;
                    }
                }
                if round == restart_after {
                    let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
                    long.svc = svc;
                    long.feishus.push(feishu);
                    long.look().await;
                    long.look().await;
                }
            }
            // A card for each round, the one closed above the agent's message, and the message.
            assert_eq!(long.standing().len(), 12, "{}: {:#?}", long.case, long.standing());
        }
    }
}

/// User report 2026-12-23: a prompt typed while commands ran in the background was answered, and
/// its card stayed "working" until all of them were over. From that prompt on Claude Code ends
/// its turns with "done" ("idle" after `/clear`) beside the commands, no more with "1 shell still
/// running". Its reports as they were recorded: every turn has its card, and tells the user once,
/// as it ends. With the server restarted while it waits, too.
#[tokio::test]
async fn every_recorded_turn_beside_a_command_ends_with_its_card_and_an_alert() {
    const BEGUN: [&str; 4] = ["Turn one begins.", "Turn two begins.", "Turn three begins.", "Turn four begins."];
    const OVER: [&str; 4] = ["Turn one is over.", "Turn two is over.", "Turn three is over.", "Turn four is over."];
    let works = |reports: &Value| {
        let main = &reports[""];
        main["state"] == json!("working") && !main["msg"].as_str().unwrap_or_default().ends_with("still running")
    };
    for (name, recorded, prompts) in RECORDED {
        let recorded: Value = serde_json::from_str(recorded).unwrap();
        let steps: Vec<&Value> = recorded["steps"].as_array().unwrap().iter().filter(|s| s.get("records").is_some()).collect();
        for repost in [false, true] {
            // 0: not at all.
            for restart_after in (0..=steps.len()).filter(|n| *n == 0 || !works(&steps[n - 1]["records"])) {
                let fx = fixture_with(json!({ "repost_finished_turn_cards": repost }));
                fx.bridge.add(BLOCK, Some("claude"));
                fx.svc.sync_tick().await;
                let mut long = Long {
                    claude: Claude::new(&fx),
                    svc: Arc::clone(&fx.svc),
                    feishus: vec![Arc::clone(&fx.feishu)],
                    turns: Vec::new(),
                    shells: Vec::new(),
                    says_done: false,
                    done: Vec::new(),
                    alerts: 0,
                    case: format!("{name}: repost={repost} restart_after={restart_after}"),
                };
                let mut at_work = false;
                for (at, step) in steps.iter().enumerate() {
                    let (reports, turn) = (&step["records"], long.done.len());
                    let works = works(reports);
                    if works && !at_work {
                        let prompt = prompts[turn].strip_prefix("/clear ").unwrap_or(prompts[turn]);
                        if !prompt.is_empty() {
                            long.asked(prompt);
                        }
                        long.writes(BEGUN[turn]);
                    }
                    if !works && at_work {
                        long.writes(OVER[turn]);
                    }
                    if reports[""]["state"] == json!("idle") {
                        long.claude.conversation = "claude:s2";
                        long.turns.clear();
                    }
                    if step["acknowledge"] == json!(true) {
                        long.claude.machine.apply(Signal::Acknowledge, long.claude.now);
                    }
                    long.claude.reports(reports, &long.turns);
                    if !works && at_work {
                        long.round_over(OVER[turn]).await;
                    } else {
                        long.look().await;
                    }
                    if works {
                        assert!(long.card_with(BEGUN[turn]).1.contains(">Working"), "{} at {at}", long.case);
                    }
                    at_work = works;
                    if at + 1 == restart_after {
                        let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
                        long.svc = svc;
                        long.feishus.push(feishu);
                        long.look().await;
                        long.look().await;
                    }
                }
                assert_eq!((long.done.len(), long.standing().len()), (prompts.len(), prompts.len()), "{}: {:#?}", long.case, long.standing());
            }
        }
    }
}

// MARK: - A conversation the agent opens itself

/// The log Claude Code writes for the conversation after `/clear`, record by record as it was
/// recorded (2.1.354, 2026-12-23; texts replaced): `/clear` itself, then a command from before it
/// is over and the agent answers that, with no prompt in between.
struct ClearedLog {
    path: std::path::PathBuf,
    records: usize,
}

impl ClearedLog {
    fn new(fx: &Fx) -> Self {
        let log = Self { path: fx.dir.join("cleared.jsonl"), records: 0 };
        std::fs::write(&log.path, "").unwrap();
        log
    }
    fn write(&mut self, mut record: Value) {
        use std::io::Write;
        self.records += 1;
        record["uuid"] = json!(format!("r{}", self.records));
        record["parentUuid"] = if self.records == 1 { Value::Null } else { json!(format!("r{}", self.records - 1)) };
        record["isSidechain"] = json!(false);
        record["sessionId"] = json!("s2");
        let mut file = std::fs::OpenOptions::new().append(true).open(&self.path).unwrap();
        writeln!(file, "{record}").unwrap();
    }
    fn cleared(&mut self) {
        self.write(json!({ "type": "user", "isMeta": true, "message": { "role": "user", "content": "<local-command-caveat>Caveat.</local-command-caveat>" } }));
        let command = "<command-name>/clear</command-name>\n<command-message>clear</command-message>\n<command-args></command-args>";
        self.write(json!({ "type": "user", "message": { "role": "user", "content": command } }));
        self.write(json!({ "type": "system", "subtype": "local_command", "isMeta": false, "level": "info", "content": "<local-command-stdout></local-command-stdout>" }));
    }
    fn woken(&mut self) {
        let notice = "<task-notification>\n<task-id>b1</task-id>\n<status>completed</status>\n<summary>A command is over</summary>\n</task-notification>";
        self.write(json!({ "type": "user", "origin": { "kind": "task-notification" }, "message": { "role": "user", "content": notice } }));
    }
    fn says(&mut self, kind: &str, text: &str) {
        let content = json!([{ "type": kind, kind: text }]);
        let message = json!({ "id": format!("m{}", self.records), "role": "assistant", "stop_reason": "end_turn", "content": content });
        self.write(json!({ "type": "assistant", "message": message }));
    }
    fn asked(&mut self, prompt: &str) {
        self.write(json!({ "type": "user", "origin": { "kind": "human" }, "message": { "role": "user", "content": prompt } }));
    }
    fn turns(&self) -> Vec<fugue_conversations::dual_track::TranscriptTurn> {
        fugue_conversations::dual_track::log_turns_for_test("claude", &self.path).unwrap_or_default()
    }
}

/// Claude Code says "idle" beside the commands that go on after `/clear`.
fn idle_beside(shells: &[&str]) -> Value {
    let mut records = left(shells, false);
    records[""] = json!({ "state": "idle", "app": "claude-code" });
    records
}

/// What the topic's cards show, as a server wrote it that knew of user turns only.
fn saved_without_an_opening(fx: &Fx) {
    let mut old = binding(fx).unwrap();
    let shown = old.shown.as_mut().unwrap();
    (shown.turn_id, shown.lines, shown.hash) = (None, 0, crate::bridge::topics::compact_payload_hash(""));
    fx.svc.topics.write().set_binding(old);
}

/// Review 2026-12-23 (R1): `/clear` while a command runs in the background, and no prompt after
/// it. The command is over and wakes the agent, whose answer opens the new conversation: it has
/// its card and its alert, as has what comes after it, a second command's end or a prompt. With
/// `/clear` typed in the terminal or sent from Feishu, and the server restarted at any point where
/// the agent rests, also with the whole answer written meanwhile.
#[tokio::test]
async fn an_agent_woken_in_a_cleared_conversation_is_heard() {
    #[derive(Debug, Clone, Copy, PartialEq)]
    enum Restart {
        Never,
        BeforeItWakes,
        /// The same, and the server before it did not know that an agent may open a conversation.
        UpgradeBeforeItWakes,
        WhileItAnswers,
        AfterItsAnswer,
    }
    for repost in [false, true] {
        for from_feishu in [false, true] {
            for restart in [Restart::Never, Restart::BeforeItWakes, Restart::UpgradeBeforeItWakes, Restart::WhileItAnswers, Restart::AfterItsAnswer] {
                let fx = fixture_with(json!({ "repost_finished_turn_cards": repost }));
                fx.bridge.add(BLOCK, Some("claude"));
                fx.svc.sync_tick().await;
                let mut long = Long {
                    claude: Claude::new(&fx),
                    svc: Arc::clone(&fx.svc),
                    feishus: vec![Arc::clone(&fx.feishu)],
                    turns: Vec::new(),
                    shells: vec!["b1", "b2"],
                    says_done: false,
                    done: Vec::new(),
                    alerts: 0,
                    case: format!("repost={repost} from_feishu={from_feishu} restart={restart:?}"),
                };
                let start_again = |long: &mut Long| {
                    let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
                    long.svc = svc;
                    long.feishus.push(feishu);
                };
                long.asked("start two");
                long.works();
                long.look().await;
                long.writes("Two commands are running.");
                long.rests();
                long.round_over("Two commands are running.").await;

                if from_feishu {
                    long.svc.note_prompt_delivered_to_topic(BLOCK, "/clear", Some(OWNER)).await;
                }
                let before = long.standing().len();
                let mut log = ClearedLog::new(&fx);
                log.cleared();
                long.claude.conversation = "claude:s2";
                long.turns = log.turns();
                assert!(long.turns.is_empty(), "nobody has said anything yet: {:?}", long.turns);
                for _ in 0..2 {
                    long.claude.reports(&idle_beside(&["b1", "b2"]), &long.turns);
                    long.look().await;
                }
                assert_eq!(long.standing().len(), before, "{}: nothing new yet", long.case);
                if matches!(restart, Restart::BeforeItWakes | Restart::UpgradeBeforeItWakes) {
                    if restart == Restart::UpgradeBeforeItWakes {
                        saved_without_an_opening(&fx);
                    }
                    start_again(&mut long);
                    long.look().await;
                }

                log.woken();
                long.turns = log.turns();
                let one_left = |state: &str| {
                    let mut records = left(&["b2"], false);
                    records[""] = json!({ "state": state, "app": "claude-code" });
                    records
                };
                if restart == Restart::WhileItAnswers {
                    start_again(&mut long);
                } else {
                    long.claude.reports(&one_left("working"), &long.turns);
                    long.look().await;
                    log.says("thinking", "A command from before.");
                    long.turns = log.turns();
                    long.claude.reports(&one_left("working"), &long.turns);
                    long.look().await;
                }
                log.says("text", "The first command is over.");
                long.turns = log.turns();
                long.claude.reports(&one_left("done"), &long.turns);
                long.round_over("The first command is over.").await;
                if restart == Restart::AfterItsAnswer {
                    start_again(&mut long);
                    long.look().await;
                    long.look().await;
                }

                // The other command is over, too: still no prompt.
                log.woken();
                long.turns = log.turns();
                long.works();
                long.look().await;
                log.says("text", "So is the second.");
                long.turns = log.turns();
                long.claude.reports(&over(), &long.turns);
                long.round_over("So is the second.").await;

                log.asked("and now?");
                long.turns = log.turns();
                long.works();
                long.look().await;
                log.says("text", "Now nothing runs.");
                long.turns = log.turns();
                long.claude.reports(&over(), &long.turns);
                long.round_over("Now nothing runs.").await;
                assert_eq!(long.standing().len(), before + 3, "{}: {:#?}", long.case, long.standing());
            }
        }
    }
}

/// What was said in a conversation before its topic was made, or before the terminal went over to
/// it (`/resume`), is not sent as new, whoever began it: not at once, not after a restart or an
/// upgrade, and not after the record could not be read once. What comes next is.
#[tokio::test]
async fn what_an_agent_opened_a_conversation_with_before_is_history() {
    use fugue_conversations::dual_track::TranscriptTurnKind::{Assistant, Command};
    #[derive(Debug, Clone, Copy, PartialEq)]
    enum Then {
        Nothing,
        Restart,
        /// From a version that knew of user turns only, or saved nothing of what the cards show.
        Upgrade,
        UpgradeFromNothing,
        /// The record reads as empty once.
        Misread,
    }
    let woken = || vec![turn("a-0", Assistant, "Old: a command was over.")];
    let prompts = |n: usize| (1..=n).flat_map(|n| exchange(n, &format!("Old question {n}"), &format!("Old: answer {n}."))).collect::<Vec<_>>();
    let command = || vec![turn("c-0", Command, "/old"), turn("a-0", Assistant, "Old: what the command asked for.")];
    let histories = [("woken", woken()), ("woken, then asked", [woken(), prompts(2)].concat()), ("asked", prompts(2)), ("a command", command())];
    for (name, history) in &histories {
        for resumed in [false, true] {
            for then in [Then::Nothing, Then::Restart, Then::Upgrade, Then::UpgradeFromNothing, Then::Misread] {
                if then == Then::Upgrade && *name != "woken" {
                    continue;
                }
                let fx = fixture_with(json!({ "repost_finished_turn_cards": true }));
                fx.bridge.add(BLOCK, Some("claude"));
                let mut long = Long {
                    claude: Claude::new(&fx),
                    svc: Arc::clone(&fx.svc),
                    feishus: vec![Arc::clone(&fx.feishu)],
                    turns: Vec::new(),
                    shells: Vec::new(),
                    says_done: false,
                    done: Vec::new(),
                    alerts: 0,
                    case: format!("{name}: resumed={resumed} then={then:?}"),
                };
                if resumed {
                    long.asked("a question of today");
                    long.works();
                    long.look().await;
                    long.writes("An answer of today.");
                    long.rests();
                    long.round_over("An answer of today.").await;
                    long.claude.conversation = "claude:s9";
                }
                long.turns = history.clone();
                let idle = json!({ "": { "state": "idle", "app": "claude-code" } });
                for _ in 0..2 {
                    long.claude.reports(&idle, &long.turns);
                    long.look().await;
                }
                match then {
                    Then::Nothing => {}
                    Then::Misread => {
                        for turns in [Vec::new(), history.clone()] {
                            long.claude.reports(&idle, &turns);
                            long.look().await;
                        }
                    }
                    _ => {
                        if then == Then::Upgrade {
                            saved_without_an_opening(&fx);
                        } else if then == Then::UpgradeFromNothing {
                            let mut old = binding(&fx).unwrap();
                            old.shown = None;
                            fx.svc.topics.write().set_binding(old);
                        }
                        let (svc, feishu) = restarted(&fx, Arc::clone(&fx.track_a) as Arc<dyn TrackASource>);
                        long.svc = svc;
                        long.feishus.push(feishu);
                        for _ in 0..2 {
                            long.claude.reports(&idle, &long.turns);
                            long.look().await;
                        }
                    }
                }
                let sent = |long: &Long| long.feishus.iter().flat_map(|f| sent_cards(f)).collect::<Vec<_>>().join("\n");
                assert!(!sent(&long).contains("Old: "), "{}: {}", long.case, sent(&long));

                long.asked("a new question");
                long.works();
                long.look().await;
                long.writes("A new answer.");
                long.rests();
                long.round_over("A new answer.").await;
                assert!(!sent(&long).contains("Old: "), "{}: {}", long.case, sent(&long));
            }
        }
    }
}

/// Neither is a slash command a prompt, such as one for a skill: the answer to one that opens a
/// conversation is on its card.
#[tokio::test]
async fn a_slash_command_that_opens_a_conversation_has_its_answer_on_the_card() {
    let fx = fixture();
    fx.bridge.add(BLOCK, Some("claude"));
    let mut claude = Claude::new(&fx);
    let mut log = ClearedLog::new(&fx);
    log.cleared();
    claude.reports(&json!({ "": { "state": "idle", "app": "claude-code" } }), &log.turns());
    fx.svc.sync_tick().await;
    let command = "<command-message>summary</command-message>\n<command-name>/summary</command-name>";
    log.write(json!({ "type": "user", "message": { "role": "user", "content": command } }));
    claude.reports(&says("Thinking"), &log.turns());
    fx.svc.sync_tick().await;
    log.says("text", "Here is the summary.");
    for _ in 0..2 {
        claude.reports(&over(), &log.turns());
        fx.svc.sync_tick().await;
    }
    let answered: Vec<_> = standing(&[&fx.feishu]).into_iter().filter(|(_, card)| card.contains("Here is the summary.")).collect();
    assert_eq!((answered.len(), alerted(&[&fx.feishu]).len()), (1, 1), "{answered:#?}");
    assert!(answered[0].1.contains(">Done") && answered[0].1.contains(&at_owner()), "{answered:#?}");
}

/// Review 2026-12-23: the same in a session just started, which writes nothing before it is asked
/// something. Its log has the command, and maybe the answer, when it is first read: by the topic
/// that waited for it, or by one made while the agent answers. (Records as Claude Code 2.1.354
/// wrote them, texts replaced.)
#[tokio::test]
async fn a_slash_command_that_opens_a_new_session_has_its_answer_on_the_card() {
    for (waited, first_read_when_done) in [(true, true), (true, false), (false, false)] {
        let case = format!("the topic waited={waited}, the log is first read when all is done={first_read_when_done}");
        let fx = fixture();
        fx.bridge.add(BLOCK, Some("claude"));
        let mut claude = Claude::new(&fx);
        let mut log = ClearedLog::new(&fx);
        if waited {
            fx.track_a.0.lock().insert(BLOCK.into(), unwritten());
            fx.svc.sync_tick().await;
            assert!(binding(&fx).is_some(), "{case}");
        }
        let command = "<command-message>hi</command-message>\n<command-name>/hi</command-name>";
        log.write(json!({ "type": "user", "origin": { "kind": "human" }, "message": { "role": "user", "content": command } }));
        log.write(json!({ "type": "user", "isMeta": true, "message": { "role": "user", "content": [{ "type": "text", "text": "Say hello." }] } }));
        log.says("thinking", "A greeting.");
        if !first_read_when_done {
            claude.reports(&says("Thinking"), &log.turns());
            fx.svc.sync_tick().await;
        }
        log.says("text", "Hello to you.");
        for _ in 0..2 {
            claude.reports(&over(), &log.turns());
            fx.svc.sync_tick().await;
        }
        let answered: Vec<_> = standing(&[&fx.feishu]).into_iter().filter(|(_, card)| card.contains("Hello to you.")).collect();
        assert_eq!((answered.len(), alerted(&[&fx.feishu]).len()), (1, 1), "{case}: {:#?}", standing(&[&fx.feishu]));
        assert!(answered[0].1.contains(">Done") && answered[0].1.contains(&at_owner()), "{case}: {answered:#?}");
    }
}
