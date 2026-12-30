use super::*;
use serde_json::json;

fn write_log(name: &str, records: &[Value]) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("fugue-deck-log-{}-{name}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join(format!("{name}.jsonl"));
    let mut text = String::new();
    let mut parent: Option<String> = None;
    for (i, r) in records.iter().enumerate() {
        let mut r = r.clone();
        let id = format!("{name}-{i}");
        r["uuid"] = json!(id);
        r["parentUuid"] = json!(parent);
        r["cwd"] = json!("/work/proj");
        parent = Some(id);
        text.push_str(&r.to_string());
        text.push('\n');
    }
    std::fs::write(&path, text).unwrap();
    path
}

fn user(text: &str) -> Value {
    json!({ "type": "user", "message": { "role": "user", "content": text } })
}

fn assistant(content: Value) -> Value {
    json!({ "type": "assistant", "message": { "role": "assistant", "model": "claude-opus-5-5", "content": content }, "effort": "high" })
}

fn result(id: &str, text: &str, extra: Value) -> Value {
    let mut r = json!({ "type": "user", "message": { "role": "user", "content": [{ "type": "tool_result", "tool_use_id": id, "content": text }] } });
    if !extra.is_null() {
        r["toolUseResult"] = extra;
    }
    r
}

#[test]
fn tool_calls_carry_their_output_diff_todos_and_duration() {
    let path = write_log(
        "tools",
        &[
            user("Fix it"),
            assistant(json!([{ "type": "thinking", "thinking": "Look first." }, { "type": "tool_use", "id": "t1", "name": "Bash", "input": { "command": "make", "description": "Build" } }])),
            json!({ "type": "user", "message": { "role": "user", "content": [{ "type": "tool_result", "tool_use_id": "t1", "content": "Exit code 2\nboom", "is_error": true }] } }),
            assistant(json!([{ "type": "tool_use", "id": "t2", "name": "Edit", "input": { "file_path": "/work/proj/src/a.rs", "old_string": "a\nb\nc", "new_string": "a\nB\nc" } }])),
            result("t2", "The file has been updated", json!({ "filePath": "/work/proj/src/a.rs", "structuredPatch": [{ "oldStart": 4, "newStart": 4, "lines": [" a", "-b", "+B", " c"] }] })),
            assistant(json!([{ "type": "tool_use", "id": "t3", "name": "TodoWrite", "input": { "todos": [{ "content": "one", "status": "completed" }, { "content": "two", "status": "in_progress" }] } }])),
            result("t3", "ok", json!(null)),
            assistant(json!([{ "type": "tool_use", "id": "t4", "name": "Read", "input": { "file_path": "/work/proj/README.md" } }])),
            result("t4", "hello", json!({ "file": { "startLine": 1, "numLines": 12, "totalLines": 12 }, "durationMs": 7 })),
            assistant(json!([{ "type": "text", "text": "Done." }])),
        ],
    );
    let log = claude_end(&path);
    assert_eq!(log.earlier_offset, None);
    assert_eq!(log.turns.len(), 2);
    let a = &log.turns[1];
    assert_eq!(a.kind, "assistant");
    assert_eq!(a.text, "Done.");
    assert_eq!(a.model.as_deref(), Some("claude-opus-5-5"));
    assert_eq!(a.effort.as_deref(), Some("high"));
    let kinds: Vec<&str> = a.steps.iter().map(|s| s.kind).collect();
    assert_eq!(kinds, ["thinking", "tool", "tool", "tool", "tool", "text"]);
    let bash = a.steps[1].tool.as_ref().unwrap();
    assert_eq!((bash.detail.as_str(), bash.hint.as_deref(), bash.exit_code, bash.is_error), ("make", Some("Build"), Some(2), Some(true)));
    assert_eq!(bash.output.as_deref(), Some("Exit code 2\nboom"));
    let edit = a.steps[2].tool.as_ref().unwrap();
    assert_eq!(edit.detail, "src/a.rs");
    let change = &edit.file_changes.as_ref().unwrap()[0];
    assert_eq!((change.path.as_str(), change.additions, change.deletions), ("src/a.rs", 1, 1));
    assert_eq!(change.hunks[0].old_start, Some(4));
    let todo = a.steps[3].tool.as_ref().unwrap();
    assert_eq!((todo.detail.as_str(), todo.result_summary.as_deref()), ("two", Some("1/2")));
    assert_eq!(todo.todos.as_ref().unwrap().len(), 2);
    let read = a.steps[4].tool.as_ref().unwrap();
    assert_eq!((read.result_summary.as_deref(), read.duration_ms), (Some("12 行"), Some(7)));
    // Ids count from each record's place in the file.
    let second = std::fs::read_to_string(&path).unwrap().find('\n').unwrap() as u64 + 1;
    assert_eq!(a.id, format!("claude-a-{}", second + 3));
    assert_eq!(log.turns[0].id, "claude-u-1");
    // On the wire the summary fields go.
    let wire = wire_turns(&log.turns);
    assert!(wire[1].get("tools").is_none() && wire[1]["steps"][1]["tool"]["exitCode"] == json!(2));
    assert_eq!(wire[1]["steps"][2]["tool"]["fileChanges"][0]["omittedLines"], json!(0));
}

#[test]
fn notices_commands_and_background_work() {
    let path = write_log(
        "notices",
        &[
            user("<command-name>/review</command-name>\n<command-args></command-args>"),
            user("<local-command-stdout>\u{1b}[1mReviewed\u{1b}[0m 3 files</local-command-stdout>"),
            user("<command-name>/model</command-name><command-args>opus</command-args>"),
            user("<local-command-stdout>Set model to opus</local-command-stdout>"),
            user("Start the build"),
            assistant(json!([{ "type": "tool_use", "id": "bg", "name": "Bash", "input": { "command": "sleep 9", "run_in_background": true } }])),
            result("bg", "Command running in background", json!({ "backgroundTaskId": "b1" })),
            user("[Request interrupted by user]"),
            user("<task-notification><tool-use-id>bg</tool-use-id><status>completed</status><summary>Background command \"sleep\" completed (exit code 0)</summary><result>slept</result></task-notification>"),
        ],
    );
    let log = claude_end(&path);
    let kinds: Vec<(&str, &str)> = log.turns.iter().map(|t| (t.kind, t.text.as_str())).collect();
    assert_eq!(kinds, [("command", "/review"), ("user", "Start the build"), ("assistant", ""), ("notice", "已中断")]);
    assert_eq!(log.turns[0].output.as_deref(), Some("Reviewed 3 files"));
    let tool = log.turns[2].steps[0].tool.as_ref().unwrap();
    assert_eq!((tool.output.as_deref(), tool.exit_code, tool.result_summary.as_deref()), (Some("slept"), Some(0), None));
}

#[test]
fn earlier_pages_read_back_to_the_start() {
    let mut records = vec![];
    for i in 0..60 {
        records.push(user(&format!("prompt {i} {}", "x".repeat(2000))));
        records.push(assistant(json!([{ "type": "text", "text": format!("answer {i}") }])));
    }
    let path = write_log("pages", &records);
    let window = read_window(&path, 30_000, None, None).unwrap();
    let end = fold_window(&path, false, &window);
    assert!(end.earlier_offset.is_some());
    let first = end.turns[0].id.clone();
    let mut before = end.earlier_offset;
    let mut all = end.turns.clone();
    while let Some(b) = before {
        let w = read_window(&path, 30_000, Some(b), None).unwrap();
        let page = fold_window(&path, false, &w);
        assert!(page.turns.iter().all(|t| t.at.unwrap() < b));
        let mut turns = page.turns;
        turns.extend(all);
        all = turns;
        before = page.earlier_offset.filter(|n| *n < b);
    }
    assert_eq!(all.len(), 120);
    assert_eq!(all[0].text, format!("prompt 0 {}", "x".repeat(2000)));
    assert!(all.iter().any(|t| t.id == first));
    // The whole log in one read: the same turns, the same ids.
    let whole = claude_end(&path);
    assert_eq!(whole.turns.len(), MAX_RETURNED_TURNS);
    assert_eq!(whole.turns.last().unwrap().id, all.last().unwrap().id);
}

#[test]
fn goal_records_and_subagent_logs() {
    let path = write_log(
        "goal",
        &[
            user("<command-name>/goal</command-name>\n<command-args>Ship the page</command-args>"),
            json!({ "type": "attachment", "attachment": { "type": "goal_status", "condition": "Ship the page", "met": false } }),
        ],
    );
    assert_eq!(claude_goal(&path), Some(Some(("Ship the page".to_string(), false))));
    assert!(is_subagent_log_of(&path, &format!("{}/subagents/agent-a1b2.jsonl", path.with_extension("").display())));
    for other in ["subagents/../x.jsonl", "subagents/more/agent-a1b2.jsonl", "agent-a1b2.jsonl", "subagents/agent-a1b2.meta.json"] {
        assert!(!is_subagent_log_of(&path, &format!("{}/{other}", path.with_extension("").display())), "{other}");
    }
    assert!(!is_subagent_log_of(&path, "/etc/passwd"));
}

#[test]
fn background_work_nests_subagents_and_opens_their_logs() {
    let path = write_log("bg", &[user("Explore the code")]);
    let subs = path.with_extension("").join("subagents");
    std::fs::create_dir_all(&subs).unwrap();
    let side = |text: &str| json!({ "type": "user", "isSidechain": true, "uuid": "s1", "message": { "role": "user", "content": text } }).to_string() + "\n";
    std::fs::write(subs.join("agent-a1.jsonl"), side("Read the docs")).unwrap();
    std::fs::write(subs.join("agent-a2.jsonl"), side("Read the server")).unwrap();
    std::fs::write(subs.join("agent-a1.meta.json"), r#"{"agentType":"Explore","description":"Read the docs","model":"haiku"}"#).unwrap();
    std::fs::write(subs.join("agent-a2.meta.json"), r#"{"agentType":"general-purpose","description":"Read the server","parentAgentId":"a1","finished":true}"#).unwrap();
    let bg = json!({ "phase": "waiting_for_agents", "own_turn_over": true, "agents": 3, "shells": 1, "other": 0, "tasks": [
        { "id": "a1", "kind": "agent", "title": "Read the docs", "since_ms": 1 },
        { "id": "a9", "kind": "agent", "title": "Gone", "since_ms": 2 },
        { "id": "a2", "kind": "agent", "title": "Read the server", "since_ms": 3 },
        { "id": "b1", "kind": "shell", "title": "sleep 90", "since_ms": 4 },
    ] });
    let view = background_view(&bg, Some(&path)).unwrap();
    assert_eq!(view["phase"], json!("waiting_for_agents"));
    let rows: Vec<(String, u64, bool)> = view["tasks"].as_array().unwrap().iter()
        .map(|t| (t["id"].as_str().unwrap().to_string(), t["depth"].as_u64().unwrap(), t.get("log").is_some()))
        .collect();
    assert_eq!(rows, [("a1".into(), 0, true), ("a2".into(), 1, true), ("a9".into(), 0, false), ("b1".into(), 0, false)]);
    // A log not on this machine: a flat list, nothing opens.
    let flat = background_view(&bg, None).unwrap();
    assert!(flat["tasks"].as_array().unwrap().iter().all(|t| t["depth"] == json!(0) && t.get("log").is_none()));
    // Only counts known.
    let counts = background_view(&json!({ "phase": "turn_ended", "agents": 0, "shells": 2, "other": 0, "tasks": [] }), None).unwrap();
    assert_eq!(counts["tasks"].as_array().unwrap().len(), 2);
    assert!(background_view(&json!({ "phase": "alongside", "agents": 0, "shells": 0, "other": 0, "tasks": [] }), None).is_none());
    // Its whole conversation: the task, the meta, running while listed.
    let a1 = subs.join("agent-a1.jsonl");
    let whole = subagent_view(&a1, &["a1".to_string()]);
    assert_eq!(whole["turns"][0]["text"], json!("Read the docs"));
    assert_eq!((whole["meta"]["agentType"].as_str(), whole["meta"]["model"].as_str(), whole["running"].as_bool()), (Some("Explore"), Some("haiku"), Some(true)));
    assert_eq!(subagent_view(&subs.join("agent-a2.jsonl"), &[])["running"], json!(false));
    // Through deck_view, by path, only a subagent log of this conversation.
    let summary = json!({ "source": "track_a_claude", "source_path": path.display().to_string(), "background": bg });
    let read = deck_view(summary.clone(), &json!({ "subagent": a1.display().to_string(), "whole": true })).unwrap();
    assert_eq!(read["meta"]["description"], json!("Read the docs"));
    assert!(deck_view(summary.clone(), &json!({ "subagent": "/etc/passwd", "whole": true })).is_err());
    let main = deck_view(summary, &json!({})).unwrap();
    assert_eq!(main["background"]["tasks"][1]["depth"], json!(1));
    assert_eq!(subagent_log_path(&a1, "a2"), Some(subs.join("agent-a2.jsonl")));
    assert_eq!(subagent_log_path(&path, "../x"), None);
}

#[test]
fn line_diff_keeps_context_and_orders_removals_first() {
    let a: Vec<String> = ["x", "a", "b", "y"].iter().map(|s| s.to_string()).collect();
    let b: Vec<String> = ["x", "A", "B", "y"].iter().map(|s| s.to_string()).collect();
    assert_eq!(line_diff(&a, &b), [" x", "-a", "-b", "+A", "+B", " y"]);
    let ansi = strip_ansi("\u{1b}[31mred\u{1b}[0m\r\n\n\n\nok");
    assert_eq!(ansi, "red\n\nok");
}

/// Each turn as Deck shows it (the summary fields `tools` and `thinking` left out, as on the wire).
fn shown(turns: Value) -> Vec<Value> {
    turns
        .as_array()
        .unwrap()
        .iter()
        .map(|t| {
            let mut t = t.clone();
            let o = t.as_object_mut().unwrap();
            o.remove("at");
            if o.get("steps").and_then(Value::as_array).is_some_and(|s| !s.is_empty()) {
                o.remove("tools");
                o.remove("thinking");
            }
            if o.get("images").and_then(Value::as_array).is_some_and(|i| i.is_empty()) {
                o.remove("images");
            }
            t
        })
        .collect()
}

/// The server reads Codex rollouts as Fugue Agents does: the expected files are Deck's own reading
/// of the same logs (`DeckWebParityProbeTests.testWriteDecksCodexReading`).
#[test]
fn codex_rollouts_read_as_deck_reads_them() {
    let data = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/data");
    for name in ["deck-codex-legacy.jsonl", "deck-codex-items.jsonl"] {
        let log = data.join(name);
        let mine = shown(Value::Array(wire_turns(&codex_end(&log).turns)));
        let deck: Value = serde_json::from_str(&std::fs::read_to_string(data.join(format!("{name}.deck.json"))).unwrap()).unwrap();
        let deck = shown(deck);
        assert_eq!(mine.len(), deck.len(), "{name}: {mine:#?}");
        for (m, d) in mine.iter().zip(deck.iter()) {
            assert_eq!(m, d, "{name}");
        }
    }
}

#[test]
fn screen_says_compacting_and_retrying() {
    assert!(screen_compacting("✻ Compacting conversation… (12s)\n> "));
    assert!(!screen_compacting("all good"));
    assert_eq!(
        screen_api_retry("output\n✻ Waiting for API response · will retry in 3s · check your network (attempt 2/10)\n"),
        Some("等待 API 响应，3s 后重试 · 第 2/10 次 · 请检查网络".to_string())
    );
    assert_eq!(screen_api_retry("⎿ API Error (500) · Retrying in 0 seconds…"), Some("等待 API 响应，正在重试".to_string()));
    // A reply quoting the words is not Claude's status line.
    assert_eq!(screen_api_retry("Waiting for API response is what it said"), None);
}

/// How long the end of a long log takes to read (run with `--ignored --nocapture`, best in release).
#[test]
#[ignore]
fn time_reading_a_long_log() {
    let mut records = vec![];
    for i in 0..600 {
        records.push(user(&format!("Step {i}: run the check")));
        records.push(assistant(json!([{ "type": "tool_use", "id": format!("t{i}"), "name": "Bash", "input": { "command": format!("./check {i}") } }])));
        records.push(result(&format!("t{i}"), &format!("line {i} {}\n", "x".repeat(90)).repeat(100), json!(null)));
        records.push(assistant(json!([{ "type": "text", "text": format!("Check {i} passed.") }])));
    }
    let path = write_log("timing", &records);
    let started = std::time::Instant::now();
    let window = read_window(&path, TAIL_BYTES, None, Some(WINDOW_QUANTUM)).unwrap();
    let read = fold_window(&path, false, &window);
    let first = started.elapsed();
    let started = std::time::Instant::now();
    let again = claude_end(&path);
    let _ = claude_end(&path);
    eprintln!(
        "log {} bytes: end window read and folded in {:?} ({} turns); cached read {:?}",
        std::fs::metadata(&path).unwrap().len(),
        first,
        read.turns.len(),
        started.elapsed()
    );
    assert_eq!(again.turns.len(), MAX_RETURNED_TURNS);
    let summary = json!({ "source": "track_a_claude", "source_path": path.display().to_string(), "turns": [], "viewport_tail": "" });
    for _ in 0..2 {
        let t = std::time::Instant::now();
        let _ = claude_goal(&path);
        let goal = t.elapsed();
        let t = std::time::Instant::now();
        let _ = wire_turns(&again.turns);
        let wire = t.elapsed();
        let t = std::time::Instant::now();
        let view = deck_view(summary.clone(), &json!({})).unwrap();
        let all = t.elapsed();
        let t = std::time::Instant::now();
        let _ = crate::web_terminal::deck::answer(view, None);
        eprintln!("goal {goal:?}, wire {wire:?}, deck_view {all:?}, answer {:?}", t.elapsed());
    }
}

#[test]
fn a_source_without_a_log_keeps_the_screen_until_it_has_turns() {
    let screen = json!({ "source": "viewport", "turns": [], "viewport_tail": "$ grok\n\n" });
    assert_eq!(deck_view(screen, &json!({})).unwrap()["viewport_tail"], json!("$ grok"));
    let read = json!({ "source": "viewport", "turns": [{ "id": "a", "kind": "assistant", "text": "hi", "tools": [], "steps": [] }], "viewport_tail": "x" });
    assert!(deck_view(read, &json!({})).unwrap().get("viewport_tail").is_none());
    let claude = json!({ "source": "track_a_claude", "turns": [], "viewport_tail": "x" });
    assert!(deck_view(claude, &json!({})).unwrap().get("viewport_tail").is_none());
}

#[test]
fn codex_rollouts_name_their_goal() {
    let dir = std::env::temp_dir().join(format!("fugue-deck-codex-goal-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("rollout-goal.jsonl");
    let ev = |goal: Value| json!({ "type": "event_msg", "payload": { "type": "thread_goal_updated", "goal": goal } }).to_string();
    std::fs::write(&path, [ev(json!({ "objective": "Ship it", "status": "active" })), ev(json!({ "objective": "Ship it", "status": "budgetLimited" }))].join("\n") + "\n").unwrap();
    assert_eq!(codex_goal(&path), Some(Some(("Ship it".to_string(), "paused"))));
    let summary = json!({ "source": "track_a_codex", "source_path": path.display().to_string(), "turns": [], "viewport_tail": "",
        "goal_state": { "objective": "长期目标执行中", "status": "active", "duration_label": "2m" } });
    let view = deck_view(summary, &json!({})).unwrap();
    assert_eq!(view["goal_state"], json!({ "objective": "Ship it", "status": "active", "duration_label": "2m" }));
    // Followed as the rollout grows: other lines keep the goal, a new record replaces it.
    use std::io::Write;
    let mut f = std::fs::OpenOptions::new().append(true).open(&path).unwrap();
    writeln!(f, "{}", json!({ "type": "event_msg", "payload": { "type": "agent_message", "message": "hi" } })).unwrap();
    assert_eq!(codex_goal(&path), Some(Some(("Ship it".to_string(), "paused"))));
    writeln!(f, "{}", ev(json!({ "objective": "Ship it", "status": "complete" }))).unwrap();
    assert_eq!(codex_goal(&path), Some(Some(("Ship it".to_string(), "complete"))));
    let _ = std::fs::remove_dir_all(&dir);
}

/// Codex's async tools in a synthetic rollout (codex 0.179's records): `request_user_input_async`
/// reads as Claude Code's AskUserQuestion row (the questions and their options), waiting as the
/// question card (`pending_question`, `codex_async`) until the user's reply, which then marks the
/// row answered and shows as the user's answer, never as its tagged JSON; the call's
/// `{"accepted":true}` is no answer; `send_message_to_user_async` reads as the agent's message.
#[test]
fn codex_async_questions_read_as_question_cards_until_answered() {
    use fugue_agents::codex_ask;
    let dir = std::env::temp_dir().join(format!("fugue-deck-codex-ask-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("rollout-2026-12-19T10-00-00-01a2b3c4-0000-4000-8000-00000000a5c1.jsonl");
    let ev = |payload: Value| json!({ "type": "event_msg", "payload": payload }).to_string();
    let ri = |payload: Value| json!({ "type": "response_item", "payload": payload }).to_string();
    let item = |item: Value| ev(json!({ "type": "item_completed", "turn_id": "t1", "item": item }));
    let user = |text: &str| item(json!({ "type": "UserMessage", "id": format!("u-{}", text.len()), "content": [{ "type": "text", "text": text }] }));
    let args = json!({ "questions": [{ "title": "Which region should the demo run in?", "options": ["us-east", "eu-west"] }] }).to_string();
    let lines = vec![
        user("Set up the demo environment"),
        ri(json!({ "type": "function_call", "name": codex_ask::ASK_TOOL, "call_id": "call_ask1", "arguments": args })),
        item(json!({ "type": "AgentMessage", "id": "call_ask1", "phase": "final_answer", "delivery": "async",
            "content": [{ "type": "Text", "text": "Which region should the demo run in?\n- us-east\n- eu-west" }],
            "questions": [{ "title": "Which region should the demo run in?", "options": ["us-east", "eu-west"] }] })),
        ri(json!({ "type": "function_call_output", "call_id": "call_ask1", "output": "{\"accepted\":true}" })),
        ri(json!({ "type": "function_call", "name": codex_ask::MESSAGE_TOOL, "call_id": "call_msg1", "arguments": "{\"message\":\"Provisioning takes about 5 minutes.\"}" })),
        item(json!({ "type": "AgentMessage", "id": "call_msg1", "phase": "final_answer", "delivery": "async",
            "content": [{ "type": "Text", "text": "Provisioning takes about 5 minutes." }] })),
        ri(json!({ "type": "function_call_output", "call_id": "call_msg1", "output": "{\"accepted\":true}" })),
    ];
    std::fs::write(&path, lines.join("\n") + "\n").unwrap();
    let summary = || json!({ "source": "track_a_codex", "source_path": path.display().to_string(), "turns": [], "viewport_tail": "" });

    // Asked: the question row, the message, and the card waiting.
    let pending = crate::dual_track::codex_pending_question_in_log(&path, "codex").expect("the question waits");
    assert_eq!((pending.tool_use_id.as_str(), pending.picker_kind.as_deref()), ("call_ask1", Some("codex_async")));
    assert_eq!(pending.questions[0].options.iter().map(|o| o.label.as_str()).collect::<Vec<_>>(), ["us-east", "eu-west"]);
    let turns = shown(deck_view(summary(), &json!({})).unwrap()["turns"].clone());
    let steps = turns[1]["steps"].as_array().unwrap();
    assert_eq!(steps[0]["tool"], json!({ "name": "AskUserQuestion", "detail": "Which region should the demo run in?",
        "output": "Which region should the demo run in?\n  · us-east\n  · eu-west" }));
    assert_eq!((steps[1]["kind"].as_str(), steps[1]["text"].as_str()), (Some("text"), Some("Provisioning takes about 5 minutes.")));
    assert_eq!(steps.len(), 2, "{steps:?}");

    // The reply: answered, shown as the answer.
    let reply = codex_ask::reply_text("call_ask1", &[(0, "Which region should the demo run in?", "eu-west")]);
    use std::io::Write;
    let mut f = std::fs::OpenOptions::new().append(true).open(&path).unwrap();
    writeln!(f, "{}", ri(json!({ "type": "message", "role": "user", "content": [{ "type": "input_text", "text": reply }] }))).unwrap();
    writeln!(f, "{}", user(&reply)).unwrap();
    writeln!(f, "{}", item(json!({ "type": "AgentMessage", "id": "m2", "phase": "final_answer", "content": [{ "type": "Text", "text": "Using eu-west." }] }))).unwrap();
    drop(f);
    assert!(crate::dual_track::codex_pending_question_in_log(&path, "codex").is_none());
    let turns = shown(deck_view(summary(), &json!({})).unwrap()["turns"].clone());
    assert_eq!(turns[1]["steps"][0]["tool"]["resultSummary"], "eu-west");
    assert_eq!((turns[2]["kind"].as_str(), turns[2]["text"].as_str()), (Some("user"), Some("eu-west")));
    assert!(!turns.iter().any(|t| t["text"].as_str().is_some_and(|x| x.contains("send_user_message_question_reply"))), "{turns:?}");

    // A rollout without item events (an older CLI): the calls themselves.
    let legacy = dir.join("rollout-2026-12-19T11-00-00-01a2b3c4-0000-4000-8000-00000000a5c2.jsonl");
    let old_lines = vec![
        ev(json!({ "type": "user_message", "message": "Set up the demo environment" })),
        ri(json!({ "type": "function_call", "name": codex_ask::ASK_TOOL, "call_id": "call_ask2", "arguments": args })),
        ri(json!({ "type": "function_call_output", "call_id": "call_ask2", "output": "{\"accepted\":true}" })),
        ri(json!({ "type": "function_call", "name": codex_ask::MESSAGE_TOOL, "call_id": "call_msg2", "arguments": "{\"message\":\"Provisioning takes about 5 minutes.\"}" })),
    ];
    std::fs::write(&legacy, old_lines.join("\n") + "\n").unwrap();
    let summary = json!({ "source": "track_a_codex", "source_path": legacy.display().to_string(), "turns": [], "viewport_tail": "" });
    let turns = shown(deck_view(summary, &json!({})).unwrap()["turns"].clone());
    let steps = turns[1]["steps"].as_array().unwrap();
    assert_eq!(steps[0]["tool"]["name"], "AskUserQuestion");
    assert!(steps[0]["tool"]["output"].as_str().unwrap().contains("· eu-west"), "the accepted output does not replace the questions");
    assert_eq!(steps[1]["text"], "Provisioning takes about 5 minutes.");
    assert_eq!(crate::dual_track::codex_pending_question_in_log(&legacy, "traex").map(|p| p.picker_kind), Some(Some("traex_async".into())));
    let _ = std::fs::remove_dir_all(&dir);
}

/// Claude Code's side chat (`/btw`): the latest exchange of its record, which makes no turn and
/// puts nothing of the conversation aside.
#[test]
fn the_side_chat_is_read_apart_from_the_turns() {
    let dir = std::env::temp_dir().join(format!("fugue-side-chat-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    let read = |name: &str, records: &[Value]| {
        let path = dir.join(name);
        std::fs::write(&path, records.iter().map(|r| format!("{r}\n")).collect::<String>()).unwrap();
        (claude_end(&path), side_chat_of(&path))
    };
    let user = serde_json::json!({ "type": "user", "uuid": "u1", "message": { "role": "user", "content": "build it" } });
    let reply = serde_json::json!({ "type": "assistant", "uuid": "a1", "parentUuid": "u1", "message": { "id": "m1", "role": "assistant", "content": [{ "type": "text", "text": "Built." }] } });
    let next = serde_json::json!({ "type": "user", "uuid": "u2", "parentUuid": "a1", "message": { "role": "user", "content": "now test it" } });
    let side = |value: Value| {
        serde_json::json!({ "type": "system", "subtype": "informational", "content": "", "isMeta": false, "uuid": "s1", "parentUuid": "a1",
            "pluginRow": { "plugin": "cc-plugin-btw", "name": "state:kept", "data": { "key": "chat", "id": "btw-1", "value": value } } })
    };
    let two = side(serde_json::json!([{ "question": "one?", "calls": [], "answer": "1" }, { "question": "two?", "calls": [{ "odd": 1 }], "answer": "**2**\n" }]));

    let (log, chat) = read("a.jsonl", &[user.clone(), reply.clone(), two.clone()]);
    assert_eq!(log.turns.iter().map(|t| t.kind).collect::<Vec<_>>(), ["user", "assistant"]);
    assert_eq!(serde_json::json!(chat), serde_json::json!({ "question": "two?", "answer": "**2**", "count": 2, "followed": false }));
    assert_eq!(log.side_chat, chat);

    // Written beside a prompt sent meanwhile: the prompt stays.
    let (log, _) = read("b.jsonl", &[user.clone(), reply.clone(), next.clone(), two.clone()]);
    assert_eq!(log.turns.iter().filter(|t| t.kind == "user").count(), 2);
    let (log, _) = read("c.jsonl", &[user.clone(), reply.clone(), two, next]);
    assert!(log.side_chat.as_ref().unwrap().followed);

    assert_eq!(read("d.jsonl", &[user.clone(), side(serde_json::json!([{ "answer": "x" }]))]).1, None);
    assert_eq!(read("e.jsonl", &[user, reply]).1, None);
    std::fs::remove_dir_all(&dir).ok();
}
