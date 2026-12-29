//! The to-do suite: every `tests/fixtures/todos/<agent>-<case>.json` is a list of steps feeding an
//! agent's own records through the real readers (Claude Code's log fold, the Codex/TRAE rollout
//! line reader, Cursor's blob reader, Antigravity's transcript line reader) into the activity
//! machine, and the activity expected after.
//!
//! ```json
//! {"about": "…", "seeded_from": "…", "agent": "claude", "steps": [
//!   {"session": "s1", "records": [ {…}, … ]},
//!   {"expect": {"todos.done": 1, "todos.items.0.status": "completed", "todos_changed": true}}]}
//! ```
//!
//! `agent` sets the foreground program (`claude`, `codex`, `traex`, `cursor-agent`, `agy`). A step's
//! `session` (default: the previous one) names the log the records come from: another session is
//! another log (a new fold). `records` are fed in order and the fold's list is handed to the
//! machine as `Signal::Todos`. `exit` (code) and `prompt_start` end the agent. `t` (ms) defaults to
//! the previous step's.
//!
//! `expect` maps dotted paths of the activity's JSON to values (null = absent), plus
//! `todos_changed` and `prev.*` (the last transition's), `changed` (whether the last step changed
//! the activity) and `history.*` (`block.todos`'s history; `history.len` is its length).

use fugue_agents::logs::agy::feed_transcript_line;
use fugue_agents::logs::claude::ClaudeLogFold;
use fugue_agents::logs::codex::feed_rollout_line;
use fugue_agents::todos::TodoFold;
use fugue_agents::{ActivityMachine, ProcessFacts, Signal, Transition};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::{Path, PathBuf};

const BASE_MS: i64 = 1_700_000_000_000;

enum Reader {
    Claude(Box<ClaudeLogFold>),
    Rollout(TodoFold),
    Cursor(TodoFold),
    Agy(TodoFold),
}

impl Reader {
    fn new(agent: &str) -> Self {
        match agent {
            "claude" => {
                let mut fold = ClaudeLogFold::new();
                fold.set_live(true);
                Reader::Claude(Box::new(fold))
            }
            "codex" | "traex" => Reader::Rollout(TodoFold::new()),
            "cursor-agent" | "cursor" => Reader::Cursor(TodoFold::new()),
            "agy" => Reader::Agy(TodoFold::new()),
            other => panic!("no to-do reader for {other}"),
        }
    }

    fn feed(&mut self, record: &Value) {
        let line = match record {
            Value::String(raw) => raw.clone(),
            other => other.to_string(),
        };
        match self {
            Reader::Claude(fold) => fold.feed_line(&line),
            Reader::Rollout(fold) => feed_rollout_line(fold, &line),
            Reader::Agy(fold) => feed_transcript_line(fold, &line),
            Reader::Cursor(fold) => {
                if let Ok(blob) = serde_json::from_str::<Value>(&line) {
                    fold.feed_cursor(&blob);
                }
            }
        }
    }

    fn fold(&self) -> &TodoFold {
        match self {
            Reader::Claude(fold) => fold.todos(),
            Reader::Rollout(fold) | Reader::Cursor(fold) | Reader::Agy(fold) => fold,
        }
    }
}

fn lookup<'a>(v: &'a Value, path: &str) -> &'a Value {
    let mut cur = v;
    for key in path.split('.') {
        cur = match cur {
            Value::Array(items) => key
                .parse::<usize>()
                .ok()
                .and_then(|i| items.get(i))
                .unwrap_or(&Value::Null),
            _ => cur.get(key).unwrap_or(&Value::Null),
        };
    }
    cur
}

fn run_fixture(path: &Path) -> Vec<String> {
    let fixture: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap())
        .unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    let name = path.file_name().unwrap().to_string_lossy().to_string();
    let agent = fixture["agent"].as_str().expect("agent").to_string();
    let mut machine = ActivityMachine::new(BASE_MS, false);
    let mut now = BASE_MS;
    machine.apply(
        Signal::Process(ProcessFacts {
            program_name: agent.clone(),
            argv: Vec::new(),
            title: String::new(),
            foreground_group: 100,
            entered_tui: None,
        }),
        now,
    );
    let mut readers: HashMap<String, Reader> = HashMap::new();
    let mut session = "s1".to_string();
    let mut last: Option<Transition> = None;
    let mut changed = false;
    let mut failures = Vec::new();

    for (i, step) in fixture["steps"].as_array().unwrap().iter().enumerate() {
        if let Some(t) = step.get("t").and_then(|t| t.as_i64()) {
            now = BASE_MS + t;
        }
        let mut signals = Vec::new();
        if let Some(s) = step.get("session").and_then(|s| s.as_str()) {
            session = s.to_string();
        }
        if let Some(records) = step.get("records").and_then(|r| r.as_array()) {
            let reader = readers
                .entry(session.clone())
                .or_insert_with(|| Reader::new(&agent));
            for record in records {
                reader.feed(record);
            }
            signals.push(Signal::Todos {
                session: session.clone(),
                snapshot: reader.fold().snapshot().cloned(),
            });
        }
        if step.get("prompt_start").and_then(|v| v.as_bool()) == Some(true) {
            signals.push(Signal::PromptStart);
        }
        if let Some(code) = step.get("exit").and_then(|v| v.as_i64()) {
            signals.push(Signal::Exit(code as i32));
        }
        if !signals.is_empty() {
            changed = false;
            for signal in signals {
                if let Some(t) = machine.apply(signal, now) {
                    changed = true;
                    last = Some(t);
                }
            }
        }
        let Some(expect) = step.get("expect").and_then(|e| e.as_object()) else {
            continue;
        };
        let activity = serde_json::to_value(machine.activity()).unwrap();
        let history = serde_json::to_value(machine.todos().history()).unwrap();
        for (key, want) in expect {
            let got = if key == "changed" {
                json!(changed)
            } else if key == "todos_changed" {
                json!(last.as_ref().map(|t| t.todos_changed))
            } else if let Some(rest) = key.strip_prefix("prev.") {
                let prev = last
                    .as_ref()
                    .map(|t| serde_json::to_value(t.prev).unwrap())
                    .unwrap_or(Value::Null);
                lookup(&prev, rest).clone()
            } else if key == "history.len" {
                json!(history.as_array().map(|h| h.len()).unwrap_or(0))
            } else if let Some(rest) = key.strip_prefix("history.") {
                lookup(&history, rest).clone()
            } else if key == "todos.items.len" {
                json!(activity["todos"]["items"]
                    .as_array()
                    .map(|a| a.len())
                    .unwrap_or(0))
            } else if key.ends_with(".since") {
                // A relative time: `since_ms` - t0.
                let v = lookup(&activity, &key.replace(".since", ".since_ms"));
                v.as_i64()
                    .map(|ms| json!(ms - BASE_MS))
                    .unwrap_or(Value::Null)
            } else {
                lookup(&activity, key).clone()
            };
            if &got != want {
                failures.push(format!(
                    "{name} step {i}: {key}: expected {want}, got {got}\n  todos: {}",
                    activity["todos"]
                ));
            }
        }
    }
    failures
}

fn fixture_paths() -> Vec<PathBuf> {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/todos");
    let mut paths: Vec<PathBuf> = std::fs::read_dir(&dir)
        .unwrap()
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|x| x == "json"))
        .collect();
    paths.sort();
    paths
}

#[test]
fn todo_fixtures() {
    let paths = fixture_paths();
    assert!(paths.len() >= 6, "fixtures missing: {}", paths.len());
    let failures: Vec<String> = paths.iter().flat_map(|p| run_fixture(p)).collect();
    assert!(failures.is_empty(), "\n{}", failures.join("\n"));
}
