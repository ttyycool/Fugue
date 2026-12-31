//! An agent's question and its status line, end to end against a scratch server with no Terminal
//! app: `fugue __internal ask-hook` over the control socket (`ask_open`, `ask_close`), the Ask
//! card the server's bridge posts, the card action that answers it and the keys that reach the
//! terminal; and `fugue __internal statusline` writing where the bridge's card footer reads.
//! Feishu is a recording fake, the agent's picker a `cat` that keeps what is typed into it.
#![cfg(unix)]

use fugue_cli::state_dir::Env;
use fugue_conversations::statusline;
use fugue_feishu::bridge::card_footer::build_footer;
use fugue_feishu::bridge::messenger::{FeishuMessenger, RecordingMessenger, Sent};
use fugue_protocol::{FeishuConfigDto, RpcRequest};
use fugue_server::legacy_control::serve_legacy_control;
use fugue_server::rpc::handle_rpc;
use fugue_server::server_config::CliOverrides;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";
const ROOT_MESSAGE: &str = "om_topic_root";

struct Scratch {
    root: PathBuf,
    state: Arc<ServerState>,
    recorder: Arc<RecordingMessenger>,
    control: PathBuf,
    block: String,
    /// What was typed into the terminal, byte for byte.
    typed: PathBuf,
}

impl Scratch {
    fn finish(self) {
        self.state.shutdown_all();
        let _ = std::fs::remove_dir_all(&self.root);
    }

    /// The environment of a hook the agent runs in the terminal.
    fn terminal_env(&self) -> Env {
        [
            ("FUGUE_SOCKET".to_string(), self.control.to_string_lossy().into_owned()),
            ("FUGUE_PANE".to_string(), self.block.clone()),
            ("HOME".to_string(), self.root.join("home").to_string_lossy().into_owned()),
        ]
        .into_iter()
        .collect()
    }

    /// `fugue __internal ask-hook …` with `payload` on stdin, as the agent's hook runs it.
    async fn ask_hook(&self, args: &[&str], payload: Value) -> i32 {
        let args: Vec<String> = args.iter().map(|a| a.to_string()).collect();
        let env = self.terminal_env();
        let payload = payload.to_string().into_bytes();
        tokio::task::spawn_blocking(move || fugue_cli::ask_hook::run_with_payload(&args, &env, &payload)).await.unwrap()
    }

    fn cards(&self) -> Vec<(String, Value)> {
        self.recorder
            .sent()
            .into_iter()
            .filter_map(|s| match s {
                Sent::Reply { root, card, id, .. } if root == ROOT_MESSAGE => Some((id, card)),
                _ => None,
            })
            .collect()
    }

    fn patches(&self, card_id: &str) -> Vec<String> {
        self.recorder
            .sent()
            .into_iter()
            .filter_map(|s| match s {
                Sent::Patch { message_id, card } if message_id == card_id => Some(card.to_string()),
                _ => None,
            })
            .collect()
    }

    /// The Ask card posted after the first `skip` ones.
    async fn ask_card(&self, skip: usize) -> (String, Value) {
        let asking = |cards: Vec<(String, Value)>| cards.into_iter().filter(|(_, c)| c.to_string().contains("is asking")).nth(skip);
        until("the Ask card", || asking(self.cards()).is_some()).await;
        asking(self.cards()).unwrap()
    }

    fn typed(&self) -> Vec<u8> {
        std::fs::read(&self.typed).unwrap_or_default()
    }
}

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

async fn until(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(15);
    while Instant::now() < deadline {
        if done() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    panic!("timed out waiting for {what}");
}

/// A server with one terminal that has a Feishu topic. The terminal shows what Claude Code's
/// picker shows and keeps every byte typed into it.
async fn scratch(tag: &str, enabled: bool) -> Scratch {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-{tag}-{short}"));
    std::fs::create_dir_all(root.join("home")).unwrap();
    let state = ServerState::new(root.join("state"), None);
    state.init_server_config(CliOverrides::default()).unwrap();
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        enabled,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        language: Some("en".into()),
        ..FeishuConfigDto::default()
    });
    fugue_conversations::i18n::set_language(fugue_conversations::i18n::Language::English);
    let recorder = RecordingMessenger::new();
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);

    let control = root.join("control.sock");
    let (ctrl_state, ctrl_path) = (Arc::clone(&state), control.clone());
    tokio::spawn(async move {
        let _ = serve_legacy_control(ctrl_state, &ctrl_path).await;
    });
    until("the control socket", || control.exists()).await;
    state.set_endpoints(None, Some(control.to_string_lossy().into_owned()), None);

    let typed = root.join("typed.bin");
    let picker = format!("stty raw -echo; printf 'Which database?\\r\\nEnter to select\\r\\n'; exec cat > '{}'", typed.display());
    let session = rpc(&state, "session.create", json!({ "label": "Work", "cwd": root.to_string_lossy(), "command": ["/bin/sh", "-c", picker] }));
    let block = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    rpc(&state, "feishu.bind_block", json!({ "block_id": block, "chat_id": "oc_work", "root_message_id": ROOT_MESSAGE }));
    until("the terminal's picker", || rpc(&state, "block.capture", json!({ "block_id": block }))["output"].as_str().is_some_and(|t| t.contains("Enter to select"))).await;
    recorder.clear();
    Scratch { root, state, recorder, control, block, typed }
}

/// Claude Code's PreToolUse payload for AskUserQuestion.
fn claude_question(call: &str) -> Value {
    json!({
        "hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion", "tool_use_id": call,
        "tool_input": { "questions": [{
            "header": "Database", "question": "Which database?", "multiSelect": false,
            "options": [{ "label": "SQLite (Recommended)", "description": "Zero-config" }, { "label": "PostgreSQL" }]
        }]}
    })
}

/// The value of the card's button for option `index`, exactly as the card carries it.
fn quick_button(card: &Value, index: &str) -> Option<Value> {
    match card {
        Value::Object(map) => {
            if map.get("op").and_then(Value::as_str) == Some("ask_quick") && map.get("opt_index").and_then(Value::as_str) == Some(index) {
                return Some(card.clone());
            }
            map.values().find_map(|v| quick_button(v, index))
        }
        Value::Array(items) => items.iter().find_map(|v| quick_button(v, index)),
        _ => None,
    }
}

fn card_action(event_id: &str, operator: &str, card_id: &str, value: Value) -> Vec<u8> {
    json!({
        "schema": "2.0",
        "header": { "event_id": event_id, "event_type": "card.action.trigger" },
        "event": {
            "operator": { "open_id": operator },
            "context": { "open_message_id": card_id, "open_chat_id": "oc_work" },
            "action": { "value": value }
        }
    })
    .to_string()
    .into_bytes()
}

#[tokio::test]
async fn a_question_is_asked_in_feishu_and_its_answer_typed_into_the_terminal() {
    let s = scratch("ask", true).await;
    let feishu = Arc::clone(s.state.feishu());

    // The agent's hook before the question.
    assert_eq!(s.ask_hook(&["--agent", "claude", "--phase", "pre"], claude_question("toolu_1")).await, 0);
    let (card_id, card) = s.ask_card(0).await;
    let text = card.to_string();
    assert!(text.contains("Claude Code is asking") && text.contains("Which database?") && text.contains("Zero-config"), "{text}");
    assert!(feishu.has_active_ask(&s.block));

    // Someone else's click is refused; the owner's answers.
    let button = quick_button(&card, "1").expect("a button for PostgreSQL");
    let refused = feishu.handle_inbound_payload(&card_action("ev-ask-0", "ou_someone_else", &card_id, button.clone())).await.expect("an answer");
    assert_eq!(refused["toast"]["type"], json!("warning"), "{refused}");
    assert!(feishu.has_active_ask(&s.block));
    let answer = feishu.handle_inbound_payload(&card_action("ev-ask-1", OWNER, &card_id, button)).await.expect("an answer");
    assert_eq!(answer["toast"], json!({ "type": "success", "content": "Answer submitted." }), "{answer}");
    let resolved = answer["card"]["data"].to_string();
    assert!(resolved.contains("<text_tag color='green'>Answered</text_tag>") && resolved.contains("PostgreSQL"), "{resolved}");
    assert!(!feishu.has_active_ask(&s.block));

    // The second option: down, Enter, typed once the picker is on screen.
    until("the keys in the terminal", || s.typed().ends_with(b"\r")).await;
    assert_eq!(s.typed(), b"\x1b[B\r");

    // The hook after the tool reports the answer Feishu typed: the card stays "Answered".
    let answered = json!({
        "hook_event_name": "PostToolUse", "tool_name": "AskUserQuestion", "tool_use_id": "toolu_1",
        "tool_response": { "answers": { "Which database?": "PostgreSQL" } }
    });
    assert_eq!(s.ask_hook(&["--agent", "claude", "--phase", "post"], answered).await, 0);
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(s.patches(&card_id).is_empty(), "{:?}", s.patches(&card_id));

    // A second question, answered in the terminal: its card says so, with the answer.
    assert_eq!(s.ask_hook(&["--agent", "claude"], claude_question("toolu_2")).await, 0);
    let (second, _) = s.ask_card(1).await;
    let in_terminal = json!({
        "hook_event_name": "PostToolUse", "tool_name": "AskUserQuestion", "tool_use_id": "toolu_2",
        "tool_response": { "answers": { "Which database?": "SQLite" } }
    });
    assert_eq!(s.ask_hook(&["--agent", "claude"], in_terminal).await, 0);
    until("the second card's update", || !s.patches(&second).is_empty()).await;
    let settled = s.patches(&second).pop().unwrap();
    assert!(settled.contains("Answered in Terminal") && settled.contains("SQLite"), "{settled}");
    assert!(!feishu.has_active_ask(&s.block));

    // A third, still open when the agent's turn ends (its Stop hook).
    assert_eq!(s.ask_hook(&["--agent", "claude"], claude_question("toolu_3")).await, 0);
    let (third, _) = s.ask_card(2).await;
    rpc(&s.state, "block.agent_hook", json!({ "block_id": s.block, "event": "Stop" }));
    until("the third card's update", || !s.patches(&third).is_empty()).await;
    assert!(s.patches(&third).pop().unwrap().contains("Answered in Terminal"));

    // A click on a card that is over types nothing.
    let late = quick_button(&card, "0").unwrap();
    let over = feishu.handle_inbound_payload(&card_action("ev-ask-2", OWNER, &card_id, late)).await.expect("an answer");
    assert_eq!(over["toast"], json!({ "type": "warning", "content": "This question is no longer active." }));
    assert_eq!(s.typed(), b"\x1b[B\r");
    s.finish();
}

#[tokio::test]
async fn the_hook_is_quiet_without_a_server_and_with_feishu_off() {
    // Feishu off: the request is taken, nothing is posted, the hook exits 0.
    let s = scratch("askoff", false).await;
    assert_eq!(s.ask_hook(&["--agent", "claude", "--phase", "pre"], claude_question("toolu_1")).await, 0);
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(!s.state.feishu().has_active_ask(&s.block));
    assert!(s.recorder.sent().is_empty(), "{:?}", s.recorder.sent());

    // No server behind the socket the terminal names: still 0, and soon.
    let mut env = s.terminal_env();
    env.insert("FUGUE_SOCKET".into(), s.root.join("gone.sock").to_string_lossy().into_owned());
    let payload = claude_question("toolu_2").to_string().into_bytes();
    let started = Instant::now();
    let status = tokio::task::spawn_blocking(move || {
        fugue_cli::ask_hook::run_with_payload(&["--agent".to_string(), "claude".to_string()], &env, &payload)
    })
    .await
    .unwrap();
    assert_eq!(status, 0);
    assert!(started.elapsed() < Duration::from_secs(3));
    s.finish();
}

#[tokio::test]
async fn the_status_line_command_writes_where_the_card_footer_reads() {
    let s = scratch("sl", true).await;
    let expected_dir = s.root.join("state").join("statusline");
    assert_eq!(s.state.statusline_dir, expected_dir, "with --state-dir the reports are kept in it");

    // A terminal of the server is told the directory.
    let seen = s.root.join("statusline-dir.txt");
    let command = format!("printf %s \"$FUGUE_STATUSLINE_DIR\" > '{}'; exec cat", seen.display());
    rpc(&s.state, "session.create", json!({ "label": "Env", "cwd": s.root.to_string_lossy(), "command": ["/bin/sh", "-c", command] }));
    until("the terminal's environment", || std::fs::read_to_string(&seen).is_ok_and(|t| !t.is_empty())).await;
    let named = std::fs::read_to_string(&seen).unwrap();
    assert_eq!(Path::new(&named), expected_dir);

    // Claude Code's status line command, run in that terminal.
    let mut env = s.terminal_env();
    env.insert("FUGUE_STATUSLINE_DIR".into(), named);
    let report = json!({
        "session_id": "s-1", "model": { "id": "claude-opus-4-8", "display_name": "Opus 4.8" },
        "context_window": { "context_window_size": 1_000_000, "used_percentage": 41.6 }
    })
    .to_string()
    .into_bytes();
    let args = vec!["--agent".to_string(), "claude".to_string()];
    let status = fugue_cli::statusline::run_with(&args, None, &env, Some(&report), None, Duration::from_secs(1));
    assert_eq!(status, 0);
    assert!(!s.root.join("home").join("Library").exists(), "nothing is written under the home directory");

    // The bridge reads it, and the footer shows the agent's own numbers.
    let now_ms = chrono::Utc::now().timestamp_millis();
    let key = statusline::pane_key(&s.block).expect("a server's block id is a UUID");
    let read = statusline::read_fresh(&expected_dir, &key, now_ms).expect("the report the command wrote");
    assert_eq!(read.context_percent, Some(41.6));
    assert_eq!(read.context_window_tokens, Some(1_000_000));
    assert_eq!(read.session_id.as_deref(), Some("s-1"));
    let usage = statusline::merge_usage(None, Some(&read), Some("claude"), "s-1", now_ms).expect("usage for the footer");
    assert_eq!(build_footer(Some(&usage), None, false, &[], chrono::Utc::now()).as_deref(), Some("claude-opus-4-8 · ctx 42%"));
    s.finish();
}
