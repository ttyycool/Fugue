//! The activity parity suite: every `tests/fixtures/activity/<agent>-<case>.json` is a timed list
//! of signals and the activity expected after them (server-state design 5.2).
//!
//! ```json
//! {"about": "…", "seeded_from": "…", "agent": "claude", "restored": false, "steps": [
//!   {"t": 0, "process": {"program": "claude", "title": "", "argv": [], "group": 100}},
//!   {"t": 0, "records": {"": {"state": "working", "app": "claude-code", "msg": "Thinking"}}},
//!   {"expect": {"phase": "working", "working.sub": "turn", "unread": false}}]}
//! ```
//!
//! A step's `t` (ms) defaults to the previous step's. Its signals apply in this order: `process`,
//! `exit` (code), `mark_restored` (the restore flag set after creation), `prompt_start`,
//! `records` (the whole map after the server applied a report; a record keeps its `since` while
//! its state stays, like the server, unless the fixture gives `since`), `prompt_sent` ({"id",
//! "client", "text"?: its text, hashed as a client would}), `interrupt`, `acknowledge`, `seen`,
//! `screen` (screen facts as JSON), `screen_file` / `screen_text` (a real screen, from
//! `tests/fixtures/screens/<file>` or inline: the detectors for the block's agent read it, as the
//! server's pump does, and feed its facts and Cursor's probe), then `answer_since` (`Signal::AnswerSince`), `log` (LogFacts as JSON),
//! `claude_log` (Claude Code log records through the real fold: {"attach": [...]} starts a log
//! read as backlog, {"append": [...]} adds records read live; a record is a JSON object or a raw
//! line), `app_server` (an AppServerReport), `cursor`, `agent_hook` (the hook's event, "stop");
//! then timers run.
//!
//! `expect` maps dotted paths of the activity's JSON to values (null = absent), plus `unread`,
//! `since` and `answering_since` (relative to t = 0; null when the agent answers nothing), `changed` (whether the last step that fed signals changed the
//! activity), `prev.*` (the last transition's `prev`) and `cursor_record.*` (the raw record
//! synthesised for old clients, null when none). Array items are addressed by index
//! (`background.tasks.0.kind`).

use fugue_agents::facts::{AppServerReport, CursorObservation, LogFacts, ScreenFacts};
use fugue_agents::logs::claude::{prompt_sha256, ClaudeLogFold};
use fugue_agents::screen::{read_screen, ScreenConfig};
use fugue_agents::{ActivityMachine, ProcessFacts, Signal, Transition};
use fugue_protocol::{PrevActivity, ProgramStatusRecord};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

const BASE_MS: i64 = 1_700_000_000_000;

fn state_code(v: &Value) -> i32 {
    match v {
        Value::Number(n) => n.as_i64().unwrap() as i32,
        Value::String(s) => match s.as_str() {
            "idle" => 0,
            "working" => 1,
            "done" => 2,
            "blocked" => 3,
            "error" => 4,
            other => panic!("unknown state {other}"),
        },
        _ => panic!("bad state {v}"),
    }
}

fn kind_code(v: Option<&Value>) -> i32 {
    match v {
        None | Some(Value::Null) => 0,
        Some(Value::Number(n)) => n.as_i64().unwrap() as i32,
        Some(Value::String(s)) => match s.as_str() {
            "" => 0,
            "permission" => 1,
            "question" => 2,
            "auth" => 3,
            other => panic!("unknown kind {other}"),
        },
        Some(v) => panic!("bad kind {v}"),
    }
}

fn str_field(v: &Value, keys: &[&str]) -> String {
    keys.iter()
        .find_map(|k| v.get(*k).and_then(|x| x.as_str()))
        .unwrap_or("")
        .to_string()
}

fn records(
    spec: &Value,
    previous: &BTreeMap<String, ProgramStatusRecord>,
    now: i64,
) -> BTreeMap<String, ProgramStatusRecord> {
    let mut out = BTreeMap::new();
    for (id, r) in spec.as_object().expect("records is an object") {
        let state = state_code(&r["state"]);
        let since = match r.get("since").and_then(|s| s.as_i64()) {
            Some(rel) => BASE_MS + rel,
            None => previous
                .get(id)
                .filter(|p| p.state == state)
                .map(|p| p.updated_at_ms)
                .unwrap_or(now),
        };
        out.insert(
            id.clone(),
            ProgramStatusRecord {
                id: id.clone(),
                state,
                kind: kind_code(r.get("kind")),
                progress: -1,
                app: str_field(r, &["app"]),
                message: str_field(r, &["msg", "message"]),
                title: str_field(r, &["title"]),
                updated_at_ms: since,
                seen: false,
            },
        );
    }
    out
}

fn lookup<'a>(v: &'a Value, path: &str) -> &'a Value {
    path.split('.').fold(v, |cur, key| {
        let next = match key.parse::<usize>() {
            Ok(i) if cur.is_array() => cur.get(i),
            _ => cur.get(key),
        };
        next.unwrap_or(&Value::Null)
    })
}

fn run_fixture(path: &Path) -> Vec<String> {
    let name = path.file_name().unwrap().to_string_lossy().into_owned();
    let raw = std::fs::read_to_string(path).unwrap();
    let fixture: Value = serde_json::from_str(&raw).unwrap_or_else(|e| panic!("{name}: {e}"));
    let restored = fixture
        .get("restored")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let steps = fixture["steps"]
        .as_array()
        .unwrap_or_else(|| panic!("{name}: no steps"));
    let mut failures = Vec::new();
    let mut now = BASE_MS;
    let mut machine = ActivityMachine::new(now, restored);
    let mut current_records = BTreeMap::new();
    let mut claude_log = ClaudeLogFold::new();
    let mut last_prev: Option<PrevActivity> = None;
    let mut last_changed = false;
    let mut expects = 0;
    let mut title = String::new();

    for (index, step) in steps.iter().enumerate() {
        if let Some(t) = step.get("t").and_then(|t| t.as_i64()) {
            now = BASE_MS + t;
        }
        let mut changed = false;
        let mut feed = |machine: &mut ActivityMachine, signal: Signal, now: i64| {
            if let Some(Transition { prev, .. }) = machine.apply(signal, now) {
                changed = true;
                last_prev = Some(prev);
            }
        };
        if let Some(p) = step.get("process") {
            title = str_field(p, &["title"]);
            let argv = p.get("argv").and_then(|a| a.as_array()).map(|a| {
                a.iter()
                    .filter_map(|x| x.as_str().map(String::from))
                    .collect()
            });
            feed(
                &mut machine,
                Signal::Process(ProcessFacts {
                    program_name: str_field(p, &["program"]),
                    argv: argv.unwrap_or_default(),
                    title: str_field(p, &["title"]),
                    foreground_group: p.get("group").and_then(|g| g.as_i64()).unwrap_or(100) as i32,
                    entered_tui: p.get("entered_tui").and_then(|t| t.as_bool()),
                }),
                now,
            );
        }
        if let Some(code) = step.get("exit").and_then(|c| c.as_i64()) {
            feed(&mut machine, Signal::Exit(code as i32), now);
        }
        if step.get("mark_restored").and_then(|v| v.as_bool()) == Some(true) {
            machine.mark_restored();
        }
        if step.get("prompt_start").and_then(|v| v.as_bool()) == Some(true) {
            feed(&mut machine, Signal::PromptStart, now);
        }
        if let Some(spec) = step.get("records") {
            current_records = records(spec, &current_records, now);
            feed(&mut machine, Signal::Records(current_records.clone()), now);
        }
        if let Some(p) = step.get("prompt_sent") {
            feed(
                &mut machine,
                Signal::PromptSent {
                    prompt_id: str_field(p, &["id"]),
                    client: str_field(p, &["client"]),
                    text_sha256: p.get("text").and_then(|t| t.as_str()).map(prompt_sha256),
                },
                now,
            );
        }
        if step.get("interrupt").and_then(|v| v.as_bool()) == Some(true) {
            feed(&mut machine, Signal::Interrupt, now);
        }
        if step.get("acknowledge").and_then(|v| v.as_bool()) == Some(true) {
            feed(&mut machine, Signal::Acknowledge, now);
        }
        if step.get("seen").and_then(|v| v.as_bool()) == Some(true) {
            feed(&mut machine, Signal::Seen, now);
        }
        if let Some(s) = step.get("screen") {
            let facts: ScreenFacts =
                serde_json::from_value(s.clone()).unwrap_or_else(|e| panic!("{name}: screen: {e}"));
            feed(&mut machine, Signal::Screen(facts), now);
        }
        let screen_text = match (step.get("screen_file"), step.get("screen_text")) {
            (Some(file), _) => Some(
                std::fs::read_to_string(
                    Path::new(env!("CARGO_MANIFEST_DIR"))
                        .join("tests/fixtures/screens")
                        .join(file.as_str().unwrap()),
                )
                .unwrap_or_else(|e| panic!("{name}: screen_file: {e}")),
            ),
            (None, Some(text)) => Some(text.as_str().unwrap().to_string()),
            _ => None,
        };
        if let Some(text) = screen_text {
            let agent =
                machine.activity().agent.clone().unwrap_or_else(|| {
                    panic!("{name} step {index}: a screen needs a detected agent")
                });
            if let Some(reading) = read_screen(&agent, &text, &title, &ScreenConfig::default()) {
                feed(&mut machine, Signal::Screen(reading.facts), now);
                if let Some(obs) = reading.cursor {
                    feed(&mut machine, Signal::Cursor(obs), now);
                }
            }
        }
        if let Some(at) = step.get("answer_since") {
            feed(&mut machine, Signal::AnswerSince(at.as_i64().map(|t| BASE_MS + t)), now);
        }
        if let Some(l) = step.get("log") {
            let facts: LogFacts =
                serde_json::from_value(l.clone()).unwrap_or_else(|e| panic!("{name}: log: {e}"));
            feed(&mut machine, Signal::Log(facts), now);
        }
        if let Some(spec) = step.get("claude_log") {
            let line = |v: &Value| match v {
                Value::String(raw) => raw.clone(),
                other => other.to_string(),
            };
            if let Some(lines) = spec.get("attach").and_then(|a| a.as_array()) {
                claude_log.reset();
                claude_log.set_live(false);
                for l in lines {
                    claude_log.feed_line(&line(l));
                }
                claude_log.set_live(true);
            }
            if let Some(lines) = spec.get("append").and_then(|a| a.as_array()) {
                claude_log.set_live(true);
                for l in lines {
                    claude_log.feed_line(&line(l));
                }
            }
            feed(&mut machine, Signal::Log(claude_log.facts()), now);
        }
        if let Some(a) = step.get("app_server") {
            let report: AppServerReport = serde_json::from_value(a.clone())
                .unwrap_or_else(|e| panic!("{name}: app_server: {e}"));
            feed(&mut machine, Signal::AppServer(report), now);
        }
        if let Some(c) = step.get("cursor") {
            let obs: CursorObservation =
                serde_json::from_value(c.clone()).unwrap_or_else(|e| panic!("{name}: cursor: {e}"));
            feed(&mut machine, Signal::Cursor(obs), now);
        }
        if let Some(event) = step.get("agent_hook").and_then(|e| e.as_str()) {
            feed(
                &mut machine,
                Signal::AgentHook {
                    event: event.to_string(),
                },
                now,
            );
        }
        if let Some(Transition { prev, .. }) = machine.tick(now) {
            changed = true;
            last_prev = Some(prev);
        }

        // `changed` is about the last step that fed anything (an expect-only step feeds nothing).
        if step
            .as_object()
            .is_some_and(|o| o.keys().any(|k| k != "expect"))
        {
            last_changed = changed;
        }

        if let Some(expect) = step.get("expect").and_then(|e| e.as_object()) {
            expects += 1;
            let activity = serde_json::to_value(machine.activity()).unwrap();
            for (path, want) in expect {
                let got = match path.as_str() {
                    "unread" => json!(machine.activity().is_unread()),
                    "since" => json!(machine.activity().since_ms - BASE_MS),
                    "answering_since" => json!(machine.activity().answering_since_ms.map(|at| at - BASE_MS)),
                    "changed" => json!(last_changed),
                    p if p.starts_with("cursor_record") => {
                        let record = serde_json::to_value(machine.cursor_status_record()).unwrap();
                        match p.strip_prefix("cursor_record.") {
                            Some(rest) => lookup(&record, rest).clone(),
                            None => record,
                        }
                    }
                    p if p.starts_with("prev.") => {
                        let prev = serde_json::to_value(last_prev).unwrap();
                        let mut got = lookup(&prev, &p["prev.".len()..]).clone();
                        if p == "prev.since_ms" {
                            got = json!(got.as_i64().map(|s| s - BASE_MS));
                        }
                        got
                    }
                    p => lookup(&activity, p).clone(),
                };
                if &got != want {
                    failures.push(format!(
                        "{name} step {index}: `{path}` is {got}, expected {want}\n    activity: {activity}\n    debug: {}",
                        machine.debug()
                    ));
                }
            }
        }
    }
    if expects == 0 {
        failures.push(format!("{name}: no expect step"));
    }
    failures
}

fn fixture_files() -> Vec<PathBuf> {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/activity");
    let mut files: Vec<PathBuf> = std::fs::read_dir(&dir)
        .unwrap()
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().is_some_and(|x| x == "json"))
        .collect();
    files.sort();
    files
}

#[test]
fn activity_fixtures() {
    let files = fixture_files();
    assert!(
        files.len() >= 20,
        "expected the seeded fixtures, found {}",
        files.len()
    );
    let mut failures = Vec::new();
    for file in &files {
        let name = file.file_name().unwrap().to_string_lossy();
        assert!(
            name.split_once('-')
                .is_some_and(|(agent, case)| !agent.is_empty() && !case.is_empty()),
            "fixture names are <agent>-<case>.json: {name}"
        );
        failures.extend(run_fixture(file));
    }
    assert!(
        failures.is_empty(),
        "{} failure(s):\n{}",
        failures.len(),
        failures.join("\n")
    );
    eprintln!("{} activity fixtures passed", files.len());
}
