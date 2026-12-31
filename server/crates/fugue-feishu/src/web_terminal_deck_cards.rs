//! Deck mode's cards above the composer on the Web Shell page: what Fugue Agents reads from an
//! agent's screen and answers there (`DeckComposerView`'s gate cards), done by the server for the
//! page. The chrome's other actions are `deck_ui`.
//!
//! Nav actions, each on a pane the workspace shows:
//! - `deckScreen {pane}`: what the screen and the server know besides the conversation: an
//!   interstitial (folder trust, hooks, update) or a Claude Code session dialog (paused, a
//!   choice) with its options (`DeckAgentInterstitial`); Claude Code's `/btw` panel
//!   (`DeckClaudeSidePanel`); the text in the agent's input box; the to-do list (`activity.todos`);
//!   Codex's or TRAE's running model and effort from its footer (`DeckRunningModel.codexFooter`),
//!   agy's from its status line (`DeckRunningModel.antigravityStatus`);
//!   the hosted app-server's thread (pending approvals and questions, plan, model).
//! - `deckChoose {pane, index, labels}`: picks an interstitial's option as Deck does
//!   (`chooseInterstitialOption`): its hotkey, else ↑/↓ to it and Return, after checking the
//!   screen still shows the same options.
//! - `deckClear {pane}`: empties the agent's own input box before a prompt is typed
//!   (`clearTerminalInputBeforeSending`), closing Claude Code's `/btw` panel first.
//! - `deckAppServer {pane, op: respond|prompt, …}`: the hosted app-server's request answered
//!   (`app_server.respond`), or a prompt sent to its thread (`app_server.prompt`, with Plan mode
//!   and the speed picked: `speed`, the turn's service tier).
//! - `deckSideClose {pane, id?, forget?}`: closes the agent's `/btw` panel or side chat in the terminal
//!   (`side_question`), `forget` with what it said; that is in `deckScreen`'s `side_question`.
//! - `deckSideAsk {pane, id?, text}`: asks on in a side chat.
//! - `deckTodos {pane}`: the to-do list's changes this session (`block.todos`).
//! - `deckFolder {path, create?}`: a new conversation's folder on this machine checked, or
//!   created (`DeckFolderSheets`).
//! - `deckAnswer` for a Cursor, Codex, TRAE or Antigravity picker (`answer_picker`, called by
//!   `deck_ui::answer`).

use super::deck_ui::{bad, field, gone, home, pane_block, screen, submit, wait_screen, write};
use super::{remote, NavOutcome, WebTerminalState};
use axum::http::StatusCode;
use fugue_conversations::agent_screen::{agent_id, empty_box, gate, shown_box, InputBoxHeld};
use fugue_conversations::codex_speed;
use fugue_conversations::folder_wait::within;
use fugue_protocol::BlockSnapshot;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::time::Duration;

pub(super) fn perform(state: &WebTerminalState, request: &Value) -> Option<NavOutcome> {
    let action = request.get("action").and_then(Value::as_str)?;
    Some(match action {
        "deckScreen" => screen_facts(state, request),
        "deckChoose" => choose(state, request),
        "deckClear" => clear(state, request),
        "deckAppServer" => app_server(state, request),
        "deckTodos" => todos(state, request),
        "deckSideClose" => side_question(state, request, if request["forget"] == json!(true) { "dismiss" } else { "close" }),
        "deckSideAsk" => side_question(state, request, "ask"),
        "deckFolder" => folder(request),
        _ => return None,
    })
}

// MARK: - The screen

/// Claude Code's `/btw` panel (`DeckClaudeSidePanel.parse`) on the plain screen: a row of `▔`,
/// the `/btw` questions, the answer (or "✻ Answering…") with scroll marks in the last column, a
/// footer with "Esc to close". The question shown is the last one (bold on screen, which the
/// plain text does not carry).
pub(super) fn side_panel(text: &str) -> Option<Value> {
    let rows: Vec<&str> = text.split('\n').map(|l| l.strip_suffix('\r').unwrap_or(l)).collect();
    let top = rows.iter().rposition(|r| {
        let t = r.trim();
        t.chars().count() >= 10 && t.chars().all(|c| c == '▔')
    })?;
    let columns = rows[top].trim().chars().count();
    // "Esc to close", "esc to close" since 2.1.354, on two rows of a narrow terminal.
    let footer_end = (top + 1..rows.len()).rev().find(|&r| {
        let two = format!("{} {}", rows[r - 1].trim(), rows[r].trim()).to_lowercase();
        !rows[r].trim().is_empty() && two.ends_with("esc to close")
    })?;
    let mut questions = Vec::new();
    let mut row = top + 1;
    while row < footer_end {
        let Some(q) = rows[row].strip_prefix("  /btw") else { break };
        questions.push(q.trim().to_string());
        row += 1;
    }
    if questions.is_empty() {
        return None;
    }
    let mut footer_start = footer_end;
    while footer_start - 1 > row && !rows[footer_start - 1].trim().is_empty() {
        footer_start -= 1;
    }
    let (mut above, mut below) = (false, false);
    let mut answer: Vec<String> = Vec::new();
    for r in row..footer_start {
        let mut t = rows[r].trim_end().to_string();
        if let Some(last) = t.chars().last().filter(|c| *c == '↑' || *c == '↓') {
            if t.chars().count() + 1 >= columns {
                if last == '↑' {
                    above = true;
                } else {
                    below = true;
                }
                t.pop();
                t = t.trim_end().to_string();
            }
        }
        let indent = t.chars().take(4).take_while(|c| *c == ' ').count();
        answer.push(t[indent..].to_string());
    }
    while answer.first().is_some_and(String::is_empty) {
        answer.remove(0);
    }
    while answer.last().is_some_and(String::is_empty) {
        answer.pop();
    }
    let answering = answer.len() == 1 && answer[0].ends_with("Answering…");
    Some(json!({
        "questions": questions,
        "selected": questions.last(),
        "answering": answering,
        "rows": if answering { Vec::new() } else { answer },
        "width": columns.saturating_sub(6).max(10),
        "more_above": above,
        "more_below": below,
    }))
}

/// Claude Code's side chat (`claude_side_chat`), where the plain screen `text` may show one.
fn side_chat(state: &WebTerminalState, block: &BlockSnapshot, text: &str) -> Option<fugue_conversations::claude_side_chat::SideChatPane> {
    if !text.lines().next()?.trim_end().ends_with('✕') {
        return None;
    }
    let vt = state.bridge.capture_vt(&block.block_id).ok()?;
    fugue_conversations::claude_side_chat::parse(&String::from_utf8_lossy(&vt))
}

fn screen_facts(state: &WebTerminalState, request: &Value) -> NavOutcome {
    let block = match pane_block(state, request) {
        Ok(b) => b,
        Err(e) => return e,
    };
    let agent = agent_id(&block);
    let text = screen(state, &block);
    let mut out = json!({ "agent": agent });
    if let Some(g) = gate(&text, &agent).filter(|g| g["kind"] != "folder_trust" || !state.bridge.is_trusting_folder(&block.block_id)) {
        out["gate"] = g;
    }
    if fugue_conversations::side_question::agent_of(&block).is_some() {
        match fugue_conversations::side_question::request(state.bridge.as_ref(), &block.block_id, Default::default()) {
            Ok(mut answer) => {
                out["side_question"] = named_answers(state, &block, answer["side_question"].take());
                out["side_chats"] = json!(answer["chats"] == json!(true));
            }
            // A remote host whose server is older: the page goes by the conversation's log and this.
            Err(_) if agent == "claude" => {
                if let Some(panel) = side_panel(&text) {
                    out["side"] = panel;
                }
                if let Some(pane) = side_chat(state, &block, &text) {
                    out["side_chat"] = json!({ "question": pane.question, "answering": pane.answering, "unanswered": pane.unanswered });
                }
            }
            Err(_) => out["side_unread"] = json!(true),
        }
    }
    if let Some(input) = shown_box(state.bridge.as_ref(), &block.block_id, &agent) {
        out["input"] = json!(input);
    }
    if matches!(agent.as_str(), "codex" | "traex") {
        if let Some(footer) = codex_speed::footer(&text) {
            out["running"] = json!({ "model": footer.model, "effort": footer.effort });
        }
    }
    // A Codex on the hosted app-server names its speed with its thread (`app_server`, below).
    if agent == "codex" && !remote::is_remote_id(&block.block_id) {
        if let Some(tier) = codex_speed::block_service_tier(&block, &text) {
            out["service_tier"] = json!(tier);
        }
    }
    // agy: what it hands its status line command, else its transcript (`agent_status`); never the
    // status line's text, which is whatever the user's command prints.
    if agent == "agy" && !remote::is_remote_id(&block.block_id) {
        let status = super::deck_ui::agy_status(state, &block, None);
        if let Some(model) = status.model {
            out["running"] = match status.effort {
                Some(effort) => json!({ "model": model, "effort": effort }),
                None => json!({ "model": model }),
            };
        }
    }
    if let Some(list) = block.activity.as_ref().and_then(|a| a.todos.as_ref()).filter(|t| t.total > 0) {
        let turn = block.activity.as_ref().map(|a| a.turn).unwrap_or(0);
        out["todos"] = json!({ "list": list, "turn": turn });
    }
    if let Some(thread) = state.bridge.app_server_thread(&block.block_id) {
        out["app_server"] = app_server_view(&thread);
    }
    NavOutcome::with(out)
}

/// What the page draws of a hosted app-server thread (`ThreadView`): its phase, model and effort,
/// pending requests, plan and usage; the turns come through the conversation.
fn app_server_view(thread: &Value) -> Value {
    let mut out = json!({});
    for key in ["provider", "thread_id", "thread_name", "model", "reasoning_effort", "service_tier", "phase", "pending_requests", "plan", "plan_explanation", "token_usage", "active_turn_id"] {
        if let Some(v) = thread.get(key).filter(|v| !v.is_null()) {
            out[key] = v.clone();
        }
    }
    out
}

// MARK: - Choosing an interstitial's option

fn choose(state: &WebTerminalState, request: &Value) -> NavOutcome {
    let block = match pane_block(state, request) {
        Ok(b) => b,
        Err(e) => return e,
    };
    let agent = agent_id(&block);
    let Some(index) = request.get("index").and_then(Value::as_u64).map(|i| i as usize) else { return bad("request") };
    let wanted: Vec<String> = request
        .get("labels")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
        .unwrap_or_default();
    // The screen must still show the same choices (Deck: 终端里的提示已经变了).
    let Some(g) = gate(&screen(state, &block), &agent) else { return NavOutcome::failure("changed", StatusCode::CONFLICT) };
    let options = g["options"].as_array().cloned().unwrap_or_default();
    let labels: Vec<String> = options.iter().filter_map(|o| o["label"].as_str().map(String::from)).collect();
    // Codex asks for every command with the same choices: what it asks about counts too.
    let other = g["kind"] == "permission" && request.get("message").is_some_and(|m| *m != g["message"]);
    if labels != wanted || index >= options.len() || other {
        return NavOutcome::failure("changed", StatusCode::CONFLICT);
    }
    let keys = choice_keys(index, g["highlighted"].as_u64().map(|h| h as usize), options[index]["hotkey"].as_str());
    let Some(keys) = keys else { return NavOutcome::failure("keys", StatusCode::CONFLICT) };
    for k in keys {
        // Return only once the highlight stands on the option that was clicked.
        if k == b"\r" && (g["kind"] == "permission" || agent == "agy" && g["kind"] == "choice") {
            let there = |text: &str| {
                gate(text, &agent).is_some_and(|v| {
                    v["options"] == g["options"] && v["heading"] == g["heading"] && v["message"] == g["message"] && v["highlighted"] == index
                })
            };
            if !wait_screen(state, &block, Duration::from_millis(600), there) {
                return NavOutcome::failure("changed", StatusCode::CONFLICT);
            }
        }
        if let Err(e) = write(state, &block, &k) {
            return e;
        }
        std::thread::sleep(Duration::from_millis(80));
    }
    NavOutcome::with(json!({ "chosen": index }))
}

/// The keys that pick option `index`: its hotkey, else ↑/↓ from the highlighted one and Return;
/// None when neither is known.
pub(super) fn choice_keys(index: usize, highlighted: Option<usize>, hotkey: Option<&str>) -> Option<Vec<Vec<u8>>> {
    if let Some(h) = hotkey.filter(|h| !h.is_empty()) {
        return Some(vec![h.as_bytes().to_vec()]);
    }
    let from = highlighted?;
    let mut keys = Vec::new();
    let step: &[u8] = if index > from { b"\x1b[B" } else { b"\x1b[A" };
    for _ in 0..index.abs_diff(from) {
        keys.push(step.to_vec());
    }
    keys.push(b"\r".to_vec());
    Some(keys)
}

// MARK: - Emptying the agent's input box

pub(super) fn clear(state: &WebTerminalState, request: &Value) -> NavOutcome {
    let block = match pane_block(state, request) {
        Ok(b) => b,
        Err(e) => return e,
    };
    match empty_box(state.bridge.as_ref(), &block) {
        Ok(true) => NavOutcome::with(json!({ "cleared": true })),
        Ok(false) => NavOutcome::with(json!({ "cleared": false, "reads": false })),
        Err(err) if err.is::<InputBoxHeld>() => NavOutcome::failure("input", StatusCode::CONFLICT),
        Err(err) => super::more::refusal(&err).unwrap_or_else(gone),
    }
}

/// The images that the answers name, for the page to show (`TurnImages::name_answer`).
fn named_answers(state: &WebTerminalState, block: &BlockSnapshot, asked: Value) -> Value {
    let mut asked = state.images.name_answer(asked, &block.block_id, &block.cwd);
    // `get_mut`: null, no side chat at all, stays null (an index would make an object of it).
    if let Some(exchanges) = asked.get_mut("exchanges").and_then(Value::as_array_mut) {
        for one in exchanges {
            one["markdown"] = json!(true);
            *one = state.images.name_answer(one.take(), &block.block_id, &block.cwd);
        }
    }
    asked
}

/// `deckSideClose`, `deckSideAsk`: `{side_question, refused?}` (`side_question::request`).
fn side_question(state: &WebTerminalState, request: &Value, op: &str) -> NavOutcome {
    let block = match pane_block(state, request) {
        Ok(b) => b,
        Err(e) => return e,
    };
    let asked = fugue_conversations::side_question::Request { op, id: field(request, "id"), text: field(request, "text") };
    match fugue_conversations::side_question::request(state.bridge.as_ref(), &block.block_id, asked) {
        Ok(mut answer) => {
            answer["side_question"] = named_answers(state, &block, answer["side_question"].take());
            NavOutcome::with(answer)
        }
        Err(err) => {
            tracing::warn!(block = %block.block_id, op, error = %err, "the side question did not take it");
            NavOutcome::failure("input", StatusCode::CONFLICT)
        }
    }
}

// MARK: - The hosted app-server

fn app_server(state: &WebTerminalState, request: &Value) -> NavOutcome {
    let block = match pane_block(state, request) {
        Ok(b) => b,
        Err(e) => return e,
    };
    if state.bridge.app_server_thread(&block.block_id).is_none() {
        return NavOutcome::failure("unsupported", StatusCode::CONFLICT);
    }
    let answer = match field(request, "op") {
        "respond" => {
            let mut params = json!({});
            for key in ["request_id", "decision", "answers"] {
                if let Some(v) = request.get(key).filter(|v| !v.is_null()) {
                    params[key] = v.clone();
                }
            }
            state.bridge.app_server_respond(&block.block_id, &params)
        }
        "prompt" => {
            let text = field(request, "text");
            if text.trim().is_empty() || text.chars().count() > 32_000 {
                return bad("request");
            }
            let mut params = json!({ "text": text, "mode": field(request, "mode") });
            if request.get("plan").and_then(Value::as_bool) == Some(true) {
                params["plan"] = json!(true);
            }
            // The model picker's speed (Codex's service tier), until the thread reports it.
            let speed = field(request, "speed").trim();
            if !speed.is_empty() && speed.len() <= 64 {
                params["speed"] = json!(speed);
            }
            state.bridge.app_server_prompt_with(&block.block_id, &params)
        }
        "interrupt" => state.bridge.app_server_interrupt(&block.block_id),
        _ => return bad("request"),
    };
    match answer {
        Ok(v) => NavOutcome::with(v),
        Err(err) => NavOutcome { extra: Some(json!({ "detail": err.to_string() })), ..NavOutcome::failure("app_server", StatusCode::CONFLICT) },
    }
}

fn todos(state: &WebTerminalState, request: &Value) -> NavOutcome {
    let block = match pane_block(state, request) {
        Ok(b) => b,
        Err(e) => return e,
    };
    match state.bridge.block_todos(&block.block_id) {
        Ok(v) => NavOutcome::with(v),
        Err(err) => NavOutcome { extra: Some(json!({ "detail": err.to_string() })), ..NavOutcome::failure("todos", StatusCode::CONFLICT) },
    }
}

// MARK: - A new conversation's folder

/// `{path, exists, is_dir, readable}` of a folder on this machine, `~` expanded; with `create`,
/// made first (with its parents) when missing.
fn folder(request: &Value) -> NavOutcome {
    let raw = field(request, "path").trim();
    if raw.is_empty() || raw.len() > 4096 {
        return bad("request");
    }
    let path = expand(raw);
    if !path.is_absolute() {
        return bad("request");
    }
    if request.get("create").and_then(Value::as_bool) == Some(true) && !path.exists() {
        if let Err(err) = std::fs::create_dir_all(&path) {
            return NavOutcome { extra: Some(json!({ "detail": err.to_string() })), ..NavOutcome::failure("create", StatusCode::CONFLICT) };
        }
    }
    let place = path.clone();
    // One that does not answer is one that cannot be read, now.
    let info = within(&place, Duration::from_secs(16), move || dir_info(&path));
    NavOutcome::with(info.unwrap_or_else(|_| json!({ "path": place.to_string_lossy(), "exists": true, "is_dir": true, "readable": false, "held": true })))
}

fn expand(raw: &str) -> PathBuf {
    match (raw.strip_prefix('~'), home()) {
        (Some(rest), Some(h)) if rest.is_empty() || rest.starts_with('/') => h.join(rest.trim_start_matches('/')),
        _ => PathBuf::from(raw),
    }
}

fn dir_info(path: &std::path::Path) -> Value {
    let exists = path.exists();
    let is_dir = path.is_dir();
    let readable = is_dir && std::fs::read_dir(path).is_ok();
    json!({ "path": path.to_string_lossy(), "exists": exists, "is_dir": is_dir, "readable": readable })
}

// MARK: - Answering a Cursor, Codex, TRAE or Antigravity picker

const DOWN: &[u8] = b"\x1b[B";
const UP: &[u8] = b"\x1b[A";

/// One step of answering a picker (`DeckClaudePickerAction`).
#[derive(Debug, PartialEq)]
pub(super) enum Step {
    Key(&'static [u8]),
    Text(String),
    /// Waits (up to 1.5 s) until the screen shows this.
    Wait(String),
}

/// The highlighted option of a Codex / TRAE / Antigravity picker on screen: the numbered row with
/// a marker in front, under its last "Question X/Y" line.
fn numbered_highlight(text: &str) -> Option<usize> {
    let lines: Vec<&str> = text.lines().collect();
    let tail = &lines[lines.len().saturating_sub(60)..];
    let start = tail.iter().rposition(|l| l.trim_start().starts_with("Question "))?;
    let mut index = 0;
    for line in &tail[start + 1..] {
        let mut t = line.trim_start().trim_start_matches('│').trim_start();
        let marked = t.starts_with(['❯', '›', '>', '▶']);
        if marked {
            t = t[t.chars().next().map_or(0, char::len_utf8)..].trim_start();
        }
        let digits: String = t.chars().take_while(char::is_ascii_digit).collect();
        if digits.is_empty() || !t[digits.len()..].starts_with(['.', ')']) {
            continue;
        }
        if marked {
            return Some(index);
        }
        index += 1;
    }
    None
}

/// `DeckCursorQuestion.pickerActions` (Cursor, and Antigravity's picker) and
/// `DeckAgentQuestions.pickerActions` (Codex and TRAE: the custom row takes Return before the text).
pub(super) fn picker_steps(kind: &str, pending: &Value, answers: &[Value], highlighted: usize) -> Vec<Step> {
    let questions = pending["questions"].as_array().cloned().unwrap_or_default();
    let total = pending["total_questions"].as_u64().map(|n| n as usize).unwrap_or(0).max(questions.len());
    let start = pending["current_question"].as_u64().unwrap_or(0) as usize;
    let codex = matches!(kind, "codex" | "traex");
    let mut steps = Vec::new();
    for (index, q) in questions.iter().enumerate() {
        let count = q["options"].as_array().map(Vec::len).unwrap_or(0);
        let multi = q["multi_select"].as_bool().unwrap_or(false);
        let a = answers.get(index).cloned().unwrap_or(Value::Null);
        let custom = a["text"].as_str().map(|s| s.split_whitespace().collect::<Vec<_>>().join(" ")).filter(|s| !s.is_empty());
        let mut picked: Vec<usize> = a["selected"].as_array().map(|v| v.iter().filter_map(Value::as_u64).map(|n| n as usize).filter(|&n| n < count).collect()).unwrap_or_default();
        picked.sort_unstable();
        picked.dedup();
        let mut cursor = if index == 0 { highlighted.min(count) } else { 0 };
        let mut go = |target: usize, steps: &mut Vec<Step>| {
            let t = target.min(count);
            for _ in t..cursor {
                steps.push(Step::Key(UP));
            }
            for _ in cursor..t {
                steps.push(Step::Key(DOWN));
            }
            cursor = t;
        };
        if codex {
            if let Some(custom) = custom {
                go(count, &mut steps);
                steps.push(Step::Key(b"\r"));
                steps.push(Step::Text(custom));
                steps.push(Step::Key(b"\r"));
            } else {
                go(picked.first().copied().unwrap_or(0), &mut steps);
                steps.push(Step::Key(b"\r"));
            }
        } else if multi {
            if let Some(custom) = custom {
                for &p in &picked {
                    go(p, &mut steps);
                    steps.push(Step::Key(b" "));
                }
                go(count, &mut steps);
                steps.push(Step::Text(custom));
                steps.push(Step::Key(b"\r"));
            } else if let Some((&last, rest)) = picked.split_last() {
                for &p in rest {
                    go(p, &mut steps);
                    steps.push(Step::Key(b" "));
                }
                go(last, &mut steps);
                steps.push(Step::Key(b"\r"));
            }
        } else if let Some(custom) = custom {
            go(count, &mut steps);
            steps.push(Step::Text(custom));
            steps.push(Step::Key(b"\r"));
        } else {
            go(picked.first().copied().unwrap_or(0), &mut steps);
            steps.push(Step::Key(b"\r"));
        }
        if index + 1 < questions.len() {
            let n = start + index + 2;
            steps.push(Step::Wait(if codex { format!("Question {n}/{total}") } else { format!("Question {n} of {total}") }));
        }
    }
    steps
}

/// Answers the picker of `pending` (its `picker_kind` set) with `answers`, or skips it (Esc).
pub(super) fn answer_picker(state: &WebTerminalState, block: &BlockSnapshot, pending: &Value, answers: &[Value], skip: bool) -> NavOutcome {
    let kind = pending["picker_kind"].as_str().unwrap_or("");
    if skip {
        return match write(state, block, b"\x1b") {
            Ok(()) => NavOutcome::with(json!({ "skipped": true })),
            Err(e) => e,
        };
    }
    let questions = pending["questions"].as_array().map(Vec::len).unwrap_or(0);
    if questions == 0 || answers.len() != questions {
        return bad("request");
    }
    let live = screen(state, block);
    let highlighted = match kind {
        "cursor" => fugue_conversations::dual_track::cursor_pending_question_on_screen(&live).and_then(|q| q.highlighted_option),
        _ => numbered_highlight(&live),
    }
    .or_else(|| pending["highlighted_option"].as_u64().map(|n| n as usize))
    .unwrap_or(0);
    let steps = picker_steps(kind, pending, answers, highlighted);
    if !steps.iter().any(|s| matches!(s, Step::Key(b"\r"))) {
        return bad("request");
    }
    let mut steps = steps.into_iter().peekable();
    while let Some(step) = steps.next() {
        match step {
            Step::Key(k) => {
                if let Err(e) = write(state, block, k) {
                    return e;
                }
                std::thread::sleep(Duration::from_millis(if k == b"\r" { 220 } else { 70 }));
            }
            // Text of the user's own and its Enter: the Enter once the field shows the text
            // (`agent_input`), not after a fixed pause the agent may not have read it in.
            Step::Text(t) if steps.peek() == Some(&Step::Key(b"\r")) => {
                steps.next();
                if let Err(e) = submit(state, block, &t) {
                    return e;
                }
                std::thread::sleep(Duration::from_millis(220));
            }
            Step::Text(t) => {
                if let Err(e) = write(state, block, t.as_bytes()) {
                    return e;
                }
                std::thread::sleep(Duration::from_millis(160));
            }
            Step::Wait(token) => {
                wait_screen(state, block, Duration::from_millis(1500), |s| s.contains(&token));
            }
        }
    }
    NavOutcome::with(json!({ "answered": true }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn claude_btw_panel_is_read_from_the_plain_screen() {
        let screen = format!(
            "earlier output\n{}\n  /btw what is 2+2\n  /btw and what is the capital of France\n\n    Paris is the capital of France.\n    It is on the Seine.{}↓\n\n  ↑/↓ to scroll · ⇧←/→ to browse · c to copy · f to fork · Esc to close\n",
            "▔".repeat(40),
            " ".repeat(16)
        );
        let p = side_panel(&screen).expect("panel");
        assert_eq!(p["questions"].as_array().unwrap().len(), 2);
        assert_eq!(p["selected"], "and what is the capital of France");
        assert_eq!(p["answering"], false);
        assert_eq!(p["rows"][0], "Paris is the capital of France.");
        assert_eq!(p["rows"][1], "It is on the Seine.");
        assert_eq!(p["more_below"], true);
        let asking = format!("{}\n  /btw quick one\n\n    ✻ Answering…\n\n  Esc to close\n", "▔".repeat(30));
        assert_eq!(side_panel(&asking).unwrap()["answering"], true);
        assert!(side_panel("❯ hello\n").is_none());
    }

    #[test]
    fn a_choice_is_picked_by_its_hotkey_else_from_the_highlighted_one() {
        assert_eq!(choice_keys(1, Some(0), Some("q")), Some(vec![b"q".to_vec()]));
        assert_eq!(choice_keys(1, Some(0), None), Some(vec![b"\x1b[B".to_vec(), b"\r".to_vec()]));
        assert_eq!(choice_keys(0, Some(2), None), Some(vec![b"\x1b[A".to_vec(), b"\x1b[A".to_vec(), b"\r".to_vec()]));
        assert_eq!(choice_keys(1, None, None), None);
    }

    #[test]
    fn picker_keys_follow_each_agents_picker() {
        let q = json!({ "picker_kind": "codex", "total_questions": 2, "current_question": 0, "questions": [
            { "question": "A?", "options": [{ "label": "x" }, { "label": "y" }, { "label": "z" }] },
            { "question": "B?", "options": [{ "label": "p" }, { "label": "q" }] } ] });
        let steps = picker_steps("codex", &q, &[json!({ "selected": [2] }), json!({ "text": "my own" })], 0);
        assert_eq!(steps, vec![
            Step::Key(DOWN), Step::Key(DOWN), Step::Key(b"\r"), Step::Wait("Question 2/2".into()),
            Step::Key(DOWN), Step::Key(DOWN), Step::Key(b"\r"), Step::Text("my own".into()), Step::Key(b"\r"),
        ]);
        let multi = json!({ "picker_kind": "cursor", "questions": [{ "question": "M?", "multi_select": true, "options": [{ "label": "a" }, { "label": "b" }, { "label": "c" }] }] });
        assert_eq!(picker_steps("cursor", &multi, &[json!({ "selected": [0, 2] })], 1), vec![
            Step::Key(UP), Step::Key(b" "), Step::Key(DOWN), Step::Key(DOWN), Step::Key(b"\r"),
        ]);
        let two = json!({ "picker_kind": "agy", "total_questions": 2, "questions": [{ "question": "A", "options": [{ "label": "a" }] }, { "question": "B", "options": [{ "label": "b" }] }] });
        let s = picker_steps("agy", &two, &[json!({ "selected": [0] }), json!({ "text": "t" })], 0);
        assert_eq!(s[1], Step::Wait("Question 2 of 2".into()));
        assert_eq!(s.last(), Some(&Step::Key(b"\r")));
        assert_eq!(numbered_highlight("Question 1/2: pick\n  1. a\n› 2. b\n  3. None of the above\n"), Some(1));
    }

    #[test]
    fn folder_info_and_create() {
        let dir = std::env::temp_dir().join(format!("deck-folder-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let missing = dir.join("a/b");
        let info = dir_info(&missing);
        assert_eq!((info["exists"].as_bool(), info["is_dir"].as_bool()), (Some(false), Some(false)));
        let made = folder(&json!({ "path": missing.to_string_lossy(), "create": true }));
        assert!(made.error.is_none());
        assert!(missing.is_dir());
        assert!(folder(&json!({ "path": "relative/path" })).error.is_some());
        let _ = std::fs::remove_dir_all(&dir);
    }
}
