use super::*;
use serde_json::json;

/// Replays a fixture recorded through a logging proxy (`{"dir": "c2s"|"s2c", "msg": {...}}` per
/// line) and returns the tracker plus the phase after each message.
fn replay(name: &str) -> (AppServerTracker, Vec<Phase>) {
    let path = format!("{}/tests/fixtures/app_server/{name}", env!("CARGO_MANIFEST_DIR"));
    let text = std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{path}: {e}"));
    let mut tracker = AppServerTracker::new("codex");
    let mut phases = Vec::new();
    for line in text.lines().filter(|l| !l.trim().is_empty()) {
        let rec: Value = serde_json::from_str(line).unwrap();
        let dir = match rec["dir"].as_str() {
            Some("c2s") => Direction::ClientToServer,
            _ => Direction::ServerToClient,
        };
        tracker.observe(dir, &rec["msg"]);
        if phases.last() != Some(&tracker.phase()) {
            phases.push(tracker.phase());
        }
    }
    (tracker, phases)
}

#[test]
fn reported_permissions_are_scoped_to_the_active_thread() {
    let mut tracker = AppServerTracker::new("traex");
    tracker.observe(Direction::ClientToServer, &json!({"id":1,"method":"thread/start","params":{}}));
    tracker.observe(Direction::ServerToClient, &json!({"id":1,"result":{
        "thread":{"id":"main"}, "approvalPolicy":"on-request", "sandbox":"workspace-write"
    }}));
    assert_eq!(tracker.permissions().unwrap().mode(), Some(AccessMode::WorkspaceWrite));
    for id in ["subagent", "main"] {
        tracker.observe(Direction::ServerToClient, &notif("thread/settings/updated", json!({
            "threadId":id, "threadSettings":{"approvalPolicy":"never","sandboxPolicy":{"type":"dangerFullAccess"}}
        })));
        let expected = if id == "main" { AccessMode::FullAccess } else { AccessMode::WorkspaceWrite };
        assert_eq!(tracker.view().permissions.unwrap().mode(), Some(expected));
    }
    tracker.observe(Direction::ServerToClient, &notif("thread/settings/updated", json!({
        "threadId":"main","threadSettings":{"model":"new"}
    })));
    assert_eq!(tracker.permissions().unwrap().mode(), Some(AccessMode::FullAccess));
    tracker.observe(Direction::ServerToClient, &notif("thread/settings/updated", json!({
        "threadId":"main","threadSettings":{
            "approvalPolicy":{"granular":{"rules":[]}}, "sandboxPolicy":{"type":"readOnly"}
        }
    })));
    let custom = tracker.permissions().unwrap();
    assert_eq!(custom.approval_policy, "granular");
    assert_eq!(custom.mode(), None);
    tracker.observe(Direction::ClientToServer, &json!({"id":2,"method":"thread/resume","params":{}}));
    tracker.observe(Direction::ServerToClient, &json!({"id":2,"result":{"thread":{"id":"other"}}}));
    assert_eq!(tracker.permissions(), None);
}

#[test]
fn a_recorded_approval_blocks_the_block_and_its_answer_resumes_the_turn() {
    let (tracker, phases) = replay("codex-0.175-approval-and-injected-turn.jsonl");
    // The CLI's thread, not the ephemeral title thread it starts on the same connection.
    assert_eq!(tracker.thread_id(), Some("01a2684e-499b-7c2d-969a-79c00dfb0fda"));
    assert_eq!(phases, vec![Phase::Idle, Phase::Working, Phase::Blocked, Phase::Working, Phase::Done, Phase::Working, Phase::Done]);
    let turns = tracker.turns();
    assert_eq!(turns.len(), 2, "{turns:#?}");
    assert!(turns[0].prompt.as_deref().unwrap().starts_with("Run the shell command: touch approved.txt"));
    assert_eq!(turns[0].final_answer(), Some("done"));
    let command = turns[0].items.iter().find(|i| i.kind == ItemKind::Command).unwrap();
    assert_eq!(command.tool.as_deref(), Some("Bash"));
    assert!(command.text.contains("touch approved.txt"));
    // The turn the server injected on the CLI's connection shows like the CLI's own.
    assert_eq!(turns[1].prompt.as_deref(), Some("Now reply with just the word OK."));
    assert_eq!(tracker.last_final_answer(), Some("OK"));
    assert!(tracker.pending_requests().is_empty());
}

#[test]
fn the_pending_approval_carries_the_command_reason_and_decisions() {
    let path = format!("{}/tests/fixtures/app_server/codex-0.175-approval-and-injected-turn.jsonl", env!("CARGO_MANIFEST_DIR"));
    let text = std::fs::read_to_string(path).unwrap();
    let mut tracker = AppServerTracker::new("codex");
    for line in text.lines() {
        let rec: Value = serde_json::from_str(line).unwrap();
        let dir = if rec["dir"] == "c2s" { Direction::ClientToServer } else { Direction::ServerToClient };
        tracker.observe(dir, &rec["msg"]);
        if tracker.phase() == Phase::Blocked {
            break;
        }
    }
    let pending = &tracker.pending_requests()[0];
    assert_eq!(pending.kind, RequestKind::Command);
    assert_eq!(pending.id, json!(0));
    assert_eq!(pending.command.as_deref(), Some("/bin/zsh -lc 'touch approved.txt'"));
    assert!(pending.reason.as_deref().unwrap().contains("approved.txt"));
    assert_eq!(pending.available_decisions.first(), Some(&json!("accept")));
    let report = tracker.report(30_000).unwrap();
    assert_eq!(report.phase, Phase::Blocked);
    assert_eq!(report.blocked_kind, Some(BlockedKind::Approval));
    assert_eq!(report.message.as_deref(), Some("/bin/zsh -lc 'touch approved.txt'"));
}

#[test]
fn a_failed_turn_reports_its_error() {
    let (tracker, phases) = replay("codex-0.175-unsupported-model-error.jsonl");
    assert_eq!(tracker.thread_id(), Some("01a26845-3f87-7be6-a1fe-ce45a14c52f0"));
    assert_eq!(phases.last(), Some(&Phase::Error));
    let report = tracker.report(30_000).unwrap();
    assert!(report.error.as_deref().unwrap().contains("model is not supported"), "{report:?}");
    // The title the CLI set from its ephemeral thread's answer.
    assert_eq!(tracker.thread_name(), Some("Say hi in three words"));
}

fn notif(method: &str, params: Value) -> Value {
    json!({"method": method, "params": params})
}

fn started(tracker: &mut AppServerTracker, thread: &str) {
    tracker.observe(Direction::ClientToServer, &json!({"id": 1, "method": "thread/start", "params": {"ephemeral": false}}));
    tracker.observe(Direction::ServerToClient, &json!({"id": 1, "result": {"thread": {"id": thread, "ephemeral": false, "cwd": "/w"}, "model": "gpt-x"}}));
}

#[test]
fn streamed_deltas_build_the_message_until_the_completed_item_replaces_it() {
    let mut t = AppServerTracker::new("traex");
    started(&mut t, "th");
    t.observe(Direction::ServerToClient, &notif("turn/started", json!({"threadId": "th", "turn": {"id": "tu", "status": "inProgress", "items": []}})));
    for d in ["Hel", "lo"] {
        t.observe(Direction::ServerToClient, &notif("item/agentMessage/delta", json!({"threadId": "th", "turnId": "tu", "itemId": "m1", "delta": d})));
    }
    assert_eq!(t.turns()[0].items[0].text, "Hello");
    assert_eq!(t.phase(), Phase::Working);
    t.observe(Direction::ServerToClient, &notif("item/completed", json!({"threadId": "th", "turnId": "tu", "item": {"type": "agentMessage", "id": "m1", "text": "Hello there", "phase": "final_answer"}})));
    t.observe(Direction::ServerToClient, &notif("turn/completed", json!({"threadId": "th", "turn": {"id": "tu", "status": "completed", "items": []}})));
    assert_eq!(t.last_final_answer(), Some("Hello there"));
    assert_eq!(t.phase(), Phase::Done);
    assert_eq!(t.report(1000).unwrap().provider, "traex");
}

#[test]
fn other_threads_on_the_connection_are_ignored() {
    let mut t = AppServerTracker::new("codex");
    started(&mut t, "th");
    // A sub-agent's thread and an ephemeral one.
    t.observe(Direction::ServerToClient, &notif("thread/started", json!({"thread": {"id": "sub", "parentThreadId": "th"}})));
    t.observe(Direction::ServerToClient, &notif("turn/started", json!({"threadId": "sub", "turn": {"id": "x", "status": "inProgress"}})));
    t.observe(Direction::ServerToClient, &json!({"id": 9, "method": "item/commandExecution/requestApproval", "params": {"threadId": "sub", "command": "rm -rf /"}}));
    assert_eq!(t.phase(), Phase::Idle);
    assert!(t.turns().is_empty());
}

#[test]
fn questions_block_until_resolved_or_answered_by_the_cli() {
    let mut t = AppServerTracker::new("codex");
    started(&mut t, "th");
    t.observe(Direction::ServerToClient, &notif("turn/started", json!({"threadId": "th", "turn": {"id": "tu", "status": "inProgress"}})));
    let q = json!({"id": "q-1", "method": "item/tool/requestUserInput", "params": {"threadId": "th", "turnId": "tu", "itemId": "i", "questions": [
        {"id": "color", "header": "Color", "question": "Which color?", "options": [{"label": "Red", "description": "warm"}, {"label": "Blue", "description": ""}]}
    ]}});
    t.observe(Direction::ServerToClient, &q);
    assert_eq!(t.phase(), Phase::Blocked);
    let p = &t.pending_requests()[0];
    assert_eq!((p.kind, p.message.as_str(), p.questions[0].options.len()), (RequestKind::UserInput, "Which color?", 2));
    assert_eq!(t.report(1000).unwrap().blocked_kind, Some(BlockedKind::Question));
    // The CLI answered it itself.
    t.observe(Direction::ClientToServer, &json!({"id": "q-1", "result": {"answers": {"color": {"answers": ["Red"]}}}}));
    assert_eq!(t.phase(), Phase::Working);
    // Another request, resolved by another client.
    t.observe(Direction::ServerToClient, &json!({"id": 4, "method": "item/fileChange/requestApproval", "params": {"threadId": "th", "turnId": "tu", "reason": "write a.txt"}}));
    assert_eq!(t.pending_requests()[0].message, "write a.txt");
    t.observe(Direction::ServerToClient, &notif("serverRequest/resolved", json!({"threadId": "th", "requestId": 4})));
    assert_eq!(t.phase(), Phase::Working);
}

/// Codex's `request_user_input_async`: an `agentMessage` item with `delivery: "async"` and its
/// questions. The turn goes on, working; once it is over the thread waits on the user (blocked, a
/// question, its title as the message) until a reply to it, or any prompt, comes as a user message.
#[test]
fn an_async_question_blocks_after_the_turn_until_the_user_replies() {
    let mut t = AppServerTracker::new("codex");
    started(&mut t, "th");
    t.observe(Direction::ServerToClient, &notif("turn/started", json!({"threadId": "th", "turn": {"id": "tu", "status": "inProgress"}})));
    let asked = json!({"threadId": "th", "turnId": "tu", "item": {"type": "agentMessage", "id": "call_ask", "text": "Ship it today?\n- Yes\n- Tomorrow", "phase": "final_answer",
        "delivery": "async", "questions": [{"title": "Ship it today?", "options": ["Yes", "Tomorrow"]}]}});
    t.observe(Direction::ServerToClient, &notif("item/completed", asked));
    assert_eq!(t.phase(), Phase::Working);
    let report = t.report(1000).unwrap();
    assert_eq!((report.blocked_kind, report.message.as_deref()), (None, None));
    let q = t.async_question().unwrap();
    assert_eq!((q.call_id.as_str(), q.questions[0].options.len()), ("call_ask", 2));
    // A message to the user (`send_message_to_user_async`) asks nothing.
    t.observe(Direction::ServerToClient, &notif("item/completed", json!({"threadId": "th", "turnId": "tu", "item": {"type": "agentMessage", "id": "call_msg", "text": "FYI: the VPN is slow", "delivery": "async"}})));
    assert_eq!(t.async_question().unwrap().call_id, "call_ask");
    // The turn ends: now it is the user's turn.
    t.observe(Direction::ServerToClient, &notif("turn/completed", json!({"threadId": "th", "turn": {"id": "tu", "status": "completed"}})));
    assert_eq!(t.phase(), Phase::Blocked);
    let report = t.report(1000).unwrap();
    assert_eq!((report.blocked_kind, report.message.as_deref()), (Some(BlockedKind::Question), Some("Ship it today?")));
    // The reply comes as a user message of the next turn.
    let reply = crate::codex_ask::reply_text("call_ask", &[(0, "Ship it today?", "Tomorrow")]);
    t.observe(Direction::ServerToClient, &notif("turn/started", json!({"threadId": "th", "turn": {"id": "tu2", "status": "inProgress"}})));
    t.observe(Direction::ServerToClient, &notif("item/completed", json!({"threadId": "th", "turnId": "tu2", "item": {"type": "userMessage", "id": "u2", "content": [{"type": "text", "text": reply}]}})));
    assert!(t.async_question().is_none());
    assert_eq!(t.phase(), Phase::Working);
    assert_eq!(t.report(1000).unwrap().blocked_kind, None);
}

#[test]
fn the_plan_becomes_the_todo_list() {
    let mut t = AppServerTracker::new("codex");
    started(&mut t, "th");
    t.observe(Direction::ServerToClient, &notif("turn/plan/updated", json!({"threadId": "th", "turnId": "tu", "explanation": "why", "plan": [
        {"step": "write", "status": "completed"}, {"step": "read", "status": "inProgress"}, {"step": "answer", "status": "pending"}
    ]})));
    let (session, snapshot) = t.todos().unwrap();
    assert_eq!(session, "codex:th");
    let snapshot = snapshot.unwrap();
    assert_eq!(snapshot.source, TodoSource::CodexPlan);
    let statuses: Vec<_> = snapshot.items.iter().map(|i| (i.text.as_str(), i.status)).collect();
    assert_eq!(statuses, vec![("write", TodoStatus::Completed), ("read", TodoStatus::InProgress), ("answer", TodoStatus::Pending)]);
    assert_eq!(snapshot.explanation.as_deref(), Some("why"));
}

#[test]
fn a_resumed_thread_replaces_the_previous_one_with_its_history() {
    let mut t = AppServerTracker::new("codex");
    started(&mut t, "old");
    t.observe(Direction::ServerToClient, &notif("thread/name/updated", json!({"threadId": "old", "threadName": "Old"})));
    t.observe(Direction::ClientToServer, &json!({"id": "r", "method": "thread/resume", "params": {"threadId": "new"}}));
    t.observe(Direction::ServerToClient, &json!({"id": "r", "result": {"thread": {"id": "new", "name": "Resumed", "turns": [
        {"id": "t1", "status": "completed", "items": [
            {"type": "userMessage", "id": "u", "content": [{"type": "text", "text": "hi"}]},
            {"type": "agentMessage", "id": "a", "text": "hello", "phase": "final_answer"}
        ]}
    ]}}}));
    assert_eq!(t.thread_id(), Some("new"));
    assert_eq!(t.thread_name(), Some("Resumed"));
    assert_eq!(t.turns()[0].prompt.as_deref(), Some("hi"));
    assert_eq!(t.last_final_answer(), Some("hello"));
    // A completed history is not a fresh done for the block.
    assert_eq!(t.phase(), Phase::Idle);
}

/// A tracker whose CLI resumed `th` with an answer that leaves the turns out.
fn resumed_without_turns() -> AppServerTracker {
    let mut t = AppServerTracker::new("codex");
    t.observe(Direction::ClientToServer, &json!({"id": 5, "method": "thread/resume", "params": {"threadId": "th", "excludeTurns": true}}));
    t.observe(Direction::ServerToClient, &json!({"id": 5, "result": {"thread": {"id": "th", "name": "Long", "turns": []}}}));
    t
}

fn past_turn(id: &str, prompt: &str, answer: &str) -> Value {
    json!({"id": id, "status": "completed", "startedAt": 10, "completedAt": 20, "items": [
        {"type": "userMessage", "id": format!("{id}-u"), "content": [{"type": "text", "text": prompt}]},
        {"type": "agentMessage", "id": format!("{id}-a"), "text": answer, "phase": "final_answer"}
    ]})
}

/// A server restart: the CLI resumes its thread and pages the history for itself, so the answer
/// has no turns and the conversation was empty until the next prompt.
#[test]
fn a_resume_that_leaves_the_turns_out_asks_for_them_once() {
    let mut t = resumed_without_turns();
    assert!(t.history_pending());
    assert_eq!(t.take_missing_history().as_deref(), Some("th"));
    assert_eq!(t.take_missing_history(), None, "asked for once");
    assert!(t.history_pending(), "still not here");
    // Another thread's answer comes too late to matter.
    t.add_history("other", &[past_turn("x", "x", "x")]);
    assert!(t.history_pending() && t.turns().is_empty());

    let before = t.revision();
    t.add_history("th", &[past_turn("t1", "first", "one"), past_turn("t2", "second", "two")]);
    assert!(!t.history_pending() && t.revision() > before);
    assert_eq!(t.turns().iter().map(|r| r.prompt.as_deref().unwrap()).collect::<Vec<_>>(), ["first", "second"]);
    assert_eq!(t.last_final_answer(), Some("two"));
    assert_eq!(t.phase(), Phase::Idle, "history is not a fresh done");
}

#[test]
fn history_goes_before_the_turns_seen_since() {
    let mut t = resumed_without_turns();
    t.take_missing_history();
    // The turn the restart cut in two goes on, and the next one starts, before the pages come.
    t.observe(Direction::ServerToClient, &notif("item/completed", json!({"threadId": "th", "turnId": "t2", "item": {"type": "agentMessage", "id": "t2-b", "text": "more"}})));
    t.observe(Direction::ServerToClient, &notif("turn/completed", json!({"threadId": "th", "turn": {"id": "t2", "status": "failed", "error": {"message": "broke"}}})));
    t.observe(Direction::ServerToClient, &notif("turn/started", json!({"threadId": "th", "turn": {"id": "t3", "status": "inProgress"}})));
    let mut cut = past_turn("t2", "second", "two");
    cut["status"] = json!("inProgress");
    t.add_history("th", &[past_turn("t1", "first", "one"), cut]);
    assert_eq!(t.turns().iter().map(|r| r.id.as_str()).collect::<Vec<_>>(), ["t1", "t2", "t3"]);
    let second = &t.turns()[1];
    assert_eq!(second.items.iter().map(|i| i.id.as_str()).collect::<Vec<_>>(), ["t2-u", "t2-a", "t2-b"]);
    assert_eq!((second.status.as_str(), second.prompt.as_deref(), second.error.as_deref()), ("failed", Some("second"), Some("broke")));
    assert_eq!(t.phase(), Phase::Working);
}

#[test]
fn a_thread_that_needs_no_history_is_not_asked_for_it() {
    let mut t = AppServerTracker::new("codex");
    started(&mut t, "new");
    assert!(!t.history_pending() && t.take_missing_history().is_none(), "a new thread");
    t.observe(Direction::ClientToServer, &json!({"id": 6, "method": "thread/resume", "params": {"threadId": "old"}}));
    t.observe(Direction::ServerToClient, &json!({"id": 6, "result": {"thread": {"id": "old", "turns": [past_turn("t1", "p", "a")]}}}));
    assert!(!t.history_pending() && t.take_missing_history().is_none(), "its answer had the turns");
    // Resumed and left for a new one before anyone asked.
    let mut t = resumed_without_turns();
    started(&mut t, "new");
    assert!(!t.history_pending() && t.take_missing_history().is_none());
}

#[test]
fn an_interrupted_turn_is_idle() {
    let mut t = AppServerTracker::new("codex");
    started(&mut t, "th");
    t.observe(Direction::ServerToClient, &notif("turn/started", json!({"threadId": "th", "turn": {"id": "tu", "status": "inProgress"}})));
    t.observe(Direction::ServerToClient, &notif("turn/completed", json!({"threadId": "th", "turn": {"id": "tu", "status": "interrupted"}})));
    assert_eq!(t.phase(), Phase::Idle);
}

#[test]
fn recorded_tool_items_become_rows_in_order() {
    let (tracker, phases) = replay("codex-0.175-file-change-and-command.jsonl");
    assert_eq!(phases, vec![Phase::Idle, Phase::Working, Phase::Done]);
    let turn = tracker.turns().last().unwrap();
    let rows: Vec<(ItemKind, Option<&str>)> = turn
        .items
        .iter()
        .filter(|i| matches!(i.kind, ItemKind::Command | ItemKind::FileChange))
        .map(|i| (i.kind, i.tool.as_deref()))
        .collect();
    assert_eq!(rows, vec![(ItemKind::FileChange, Some("Edit")), (ItemKind::Command, Some("Bash"))]);
    let edit = turn.items.iter().find(|i| i.kind == ItemKind::FileChange).unwrap();
    assert_eq!(edit.text, "/scratch/A/notes.txt");
    let cat = turn.items.iter().find(|i| i.kind == ItemKind::Command).unwrap();
    assert_eq!(cat.output.as_deref().map(str::trim), Some("hello"));
    assert_eq!(cat.exit_code, Some(0));
    assert_eq!(turn.final_answer(), Some("finished"));
    // Commentary is not the answer.
    let commentary = turn.items.iter().filter(|i| i.phase.as_deref() == Some("commentary")).count();
    assert!(commentary >= 2, "{turn:#?}");
    assert_eq!(tracker.thread_name(), Some("Create hello notes file"));
}

#[test]
fn the_threads_service_tier_follows_the_app_server_and_accepted_turns() {
    let mut t = AppServerTracker::new("codex");
    // Nothing named yet.
    started(&mut t, "th");
    assert_eq!((t.service_tier(), t.view().service_tier), (None, None));
    // A resumed thread's tier from the response (null: the standard one).
    t.observe(Direction::ClientToServer, &json!({"id": 2, "method": "thread/resume", "params": {"threadId": "th"}}));
    t.observe(Direction::ServerToClient, &json!({"id": 2, "result": {"thread": {"id": "th"}, "model": "gpt-x", "serviceTier": "priority"}}));
    assert_eq!(t.service_tier(), Some("priority"));
    // A turn asking for the standard tier: taken once the app-server answers it.
    let rev = t.revision();
    t.observe(Direction::ClientToServer, &json!({"id": 3, "method": "turn/start", "params": {"threadId": "th", "input": [], "serviceTier": "default"}}));
    assert_eq!(t.service_tier(), Some("priority"));
    t.observe(Direction::ServerToClient, &json!({"id": 3, "result": {"turn": {"id": "tu", "status": "inProgress"}}}));
    assert_eq!(t.service_tier(), Some("default"));
    assert!(t.revision() > rev);
    // A refused turn changes nothing; a turn naming none keeps the thread's.
    t.observe(Direction::ClientToServer, &json!({"id": 4, "method": "turn/start", "params": {"threadId": "th", "input": [], "serviceTier": "priority"}}));
    t.observe(Direction::ServerToClient, &json!({"id": 4, "error": {"code": -32600, "message": "unsupported service tier"}}));
    t.observe(Direction::ClientToServer, &json!({"id": 5, "method": "turn/start", "params": {"threadId": "th", "input": []}}));
    t.observe(Direction::ServerToClient, &json!({"id": 5, "result": {"turn": {"id": "tu2"}}}));
    assert_eq!(t.service_tier(), Some("default"));
    // Another thread's turn on the connection is not this one's.
    t.observe(Direction::ClientToServer, &json!({"id": 6, "method": "turn/start", "params": {"threadId": "sub", "input": [], "serviceTier": "priority"}}));
    t.observe(Direction::ServerToClient, &json!({"id": 6, "result": {"turn": {"id": "x"}}}));
    assert_eq!(t.service_tier(), Some("default"));
    // The thread's settings, as the app-server reports a change.
    t.observe(Direction::ServerToClient, &notif("thread/settings/updated", json!({"threadId": "th", "threadSettings": {"serviceTier": "priority"}})));
    assert_eq!(t.view().service_tier.as_deref(), Some("priority"));
    t.observe(Direction::ServerToClient, &notif("thread/settings/updated", json!({"threadId": "th", "threadSettings": {"serviceTier": null}})));
    assert_eq!(t.service_tier(), Some("default"));
    // A new thread starts unknown again.
    t.observe(Direction::ClientToServer, &json!({"id": 7, "method": "thread/start", "params": {}}));
    t.observe(Direction::ServerToClient, &json!({"id": 7, "result": {"thread": {"id": "fresh"}}}));
    assert_eq!((t.thread_id(), t.service_tier()), (Some("fresh"), None));
    let view = serde_json::to_value(t.view()).unwrap();
    assert!(view.get("service_tier").is_none());
}

#[test]
fn codex_account_rate_limits_updated_is_observed_without_thread_id_and_ignored_for_trae() {
    let mut codex = AppServerTracker::new("codex");
    assert_eq!(codex.rate_limits(), None);
    assert_eq!(codex.rate_limits_seq(), 0);
    let rev_before = codex.revision();

    // Account-level notification carries no threadId and uses camelCase `windowDurationMins`.
    let changed = codex.observe(
        Direction::ServerToClient,
        &notif(
            "account/rateLimits/updated",
            json!({
                "rateLimits": {
                    "limitId": "codex",
                    "primary": {"usedPercent": 12.5, "windowDurationMins": 300, "resetsAt": 1_800_010_800},
                    "secondary": {"usedPercent": 42.0, "windowDurationMins": 10_080, "resetsAt": 1_800_500_000},
                    "planType": "pro",
                    "credits": {"hasCredits": true, "unlimited": false, "balance": "15.0"}
                }
            }),
        ),
    );
    assert!(!changed, "account quota push does not churn the thread transcript revision");
    assert_eq!(codex.revision(), rev_before);
    assert_eq!(codex.rate_limits_seq(), 1);
    let limits = codex.rate_limits().expect("rate limits captured");
    assert_eq!(limits.windows.len(), 2);
    assert_eq!((limits.windows[0].id.as_str(), limits.windows[0].window_minutes, limits.windows[0].used_percent), ("primary", 300, 12.5));
    assert_eq!(limits.windows[0].resets_at_ms, Some(1_800_010_800_000));
    assert_eq!((limits.windows[1].id.as_str(), limits.windows[1].window_minutes, limits.windows[1].used_percent), ("secondary", 10_080, 42.0));
    assert_eq!(limits.plan_type.as_deref(), Some("pro"));
    assert_eq!(limits.credits.as_ref().unwrap().balance.as_deref(), Some("15.0"));

    // ProMax style: primary is directly 7d (10080 min), secondary is null.
    codex.observe(
        Direction::ServerToClient,
        &notif(
            "account/rateLimits/updated",
            json!({
                "rateLimits": {
                    "primary": {"usedPercent": 0.0, "windowDurationMins": 10_080, "resetsAt": 1_800_600_000},
                    "secondary": null,
                    "planType": "promax"
                }
            }),
        ),
    );
    assert_eq!(codex.rate_limits_seq(), 2);
    let promax = codex.rate_limits().unwrap();
    assert_eq!(promax.windows.len(), 1);
    assert_eq!(promax.windows[0].window_minutes, 10_080);
    assert_eq!(promax.plan_type.as_deref(), Some("promax"));

    // Null / empty windows do not clobber the existing reading.
    codex.observe(
        Direction::ServerToClient,
        &notif("account/rateLimits/updated", json!({"rateLimits": {"primary": null, "secondary": null}})),
    );
    assert_eq!(codex.rate_limits_seq(), 2);

    // TRAE must ignore rate limits (unsupported agent).
    let mut trae = AppServerTracker::new("traex");
    trae.observe(
        Direction::ServerToClient,
        &notif(
            "account/rateLimits/updated",
            json!({"rateLimits": {"primary": {"usedPercent": 10.0, "windowDurationMins": 300}}}),
        ),
    );
    assert_eq!(trae.rate_limits(), None);
    assert_eq!(trae.rate_limits_seq(), 0);
}

#[test]
fn parse_codex_rate_limits_supports_snake_case_rollout_and_by_limit_id_forms() {
    let rollout = json!({
        "limit_id": "codex",
        "primary": {"used_percent": 34.6, "window_minutes": 300, "resets_at": 1_800_007_200},
        "secondary": {"used_percent": 82.0, "window_minutes": 10_080, "resets_at": 1_800_500_000},
        "credits": {"has_credits": false, "unlimited": false, "balance": "0"},
        "plan_type": "promax"
    });
    let parsed = parse_codex_rate_limits(&rollout).expect("snake_case rollout parses");
    assert_eq!(parsed.windows.len(), 2);
    assert_eq!(parsed.windows[0].used_percent, 34.6);
    assert_eq!(parsed.windows[0].window_minutes, 300);
    assert_eq!(parsed.windows[0].resets_at_ms, Some(1_800_007_200_000));
    assert_eq!(parsed.plan_type.as_deref(), Some("promax"));

    let by_id = json!({
        "rateLimitsByLimitId": {
            "codex": {
                "primary": {"usedPercent": 7.0, "windowDurationMins": 10_080, "resetsAt": "2027-01-20T00:00:00Z"}
            }
        }
    });
    let parsed_by_id = parse_codex_rate_limits(&by_id).expect("rateLimitsByLimitId parses");
    assert_eq!(parsed_by_id.windows.len(), 1);
    assert_eq!(parsed_by_id.windows[0].window_minutes, 10_080);
    assert_eq!(parsed_by_id.windows[0].resets_at_ms, Some(1_800_403_200_000));
}
