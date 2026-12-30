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

use super::deck_ui::{agent_id, bad, field, gone, home, input_text, pane_block, screen, shown_rows, submit, wait_screen, within_box, write};
use super::{remote, NavOutcome, WebTerminalState};
use crate::codex_speed;
use crate::folder_wait::within;
use axum::http::StatusCode;
use fugue_agents::screen::{agy as agy_screen, claude as claude_screen, interstitial, permission, screen_lines};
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

/// An interstitial, a Claude Code session dialog or an agent's question with its choices on `text`,
/// in Deck's terms: `kind` (`folder_trust`, `hooks_review`, `update_available`, `session_paused`,
/// `choice`, `permission`), what it says, its options with their role (`accept`, `decline`, `skip`,
/// `other`) and hotkey, the highlighted one.
pub(super) fn gate(text: &str, agent: &str) -> Option<Value> {
    let lines = screen_lines(text);
    if agent == "agy" {
        if let Some(d) = agy_screen::permission_dialog(&lines) {
            let options: Vec<Value> = d.options.iter().map(|label| json!({"label": label, "role": "other"})).collect();
            return Some(json!({
                "kind": "choice", "heading": d.heading, "message": d.prompt,
                "options": options, "highlighted": d.highlighted,
            }));
        }
    }
    if let Some(i) = interstitial::detect(&lines) {
        let options: Vec<Value> = i
            .options
            .iter()
            .map(|o| json!({ "label": o.label, "hotkey": o.hotkey.map(|c| c.to_string()), "role": role(&o.label) }))
            .collect();
        return Some(json!({ "kind": i.detail, "message": i.message, "options": options, "highlighted": i.highlighted }));
    }
    if agent == "claude" {
        if let Some(d) = claude_screen::session_dialog(&lines) {
            let options: Vec<Value> = d.options.iter().map(|o| json!({ "label": o, "role": "other" })).collect();
            return Some(json!({
                "kind": if d.detail == "session_paused" { "session_paused" } else { "choice" },
                "heading": d.heading, "message": d.prompt, "details": d.details,
                "options": options, "highlighted": d.highlighted,
            }));
        }
    }
    let d = permission::dialog(&lines)?;
    let role = |label: &str| match label {
        l if permission::declines(l) => "decline",
        l if permission::accepts(l) => "accept",
        _ => "other",
    };
    let options: Vec<Value> = d.options.iter().map(|o| json!({ "label": o, "role": role(o) })).collect();
    Some(json!({
        "kind": if d.asks_permission { "permission" } else { "choice" },
        "heading": d.question, "message": d.about.join("\n"),
        "options": options, "highlighted": d.highlighted,
    }))
}

/// `DeckAgentInterstitial.Option.role`.
fn role(label: &str) -> &'static str {
    let l = label.to_lowercase();
    if l.starts_with("skip") {
        "skip"
    } else if l.starts_with("yes") || l == "trust and continue" || l.starts_with("trust all") || l.starts_with("trust this workspace") {
        "accept"
    } else if l.starts_with("no,") || l == "quit" || l == "open restricted" || l.starts_with("continue without trusting") {
        "decline"
    } else {
        "other"
    }
}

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
fn side_chat(state: &WebTerminalState, block: &BlockSnapshot, text: &str) -> Option<crate::claude_side_chat::SideChatPane> {
    if !text.lines().next()?.trim_end().ends_with('✕') {
        return None;
    }
    let vt = state.bridge.capture_vt(&block.block_id).ok()?;
    crate::claude_side_chat::parse(&String::from_utf8_lossy(&vt))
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
    if crate::side_question::agent_of(&block).is_some() {
        match crate::side_question::request(state.bridge.as_ref(), &block.block_id, Default::default()) {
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

/// Placeholders Cursor shows in an empty input box (faint on screen, plain here).
const CURSOR_PLACEHOLDERS: &[&str] = &["plan, search, build anything", "add a follow-up"];

/// What is typed in the agent's input box, from the screen's rows as `vt_rows` gives them:
/// `full` to find the box, `typed` (nothing faint: no placeholder, no suggestion) for its text.
fn box_text(full: &str, typed: &str, agent: &str) -> Option<String> {
    if agent == "cursor" {
        // Cursor draws its "→" faint too while the box is empty: found on the whole screen.
        let rows: Vec<&str> = full.lines().collect();
        let at = rows.iter().rposition(|l| l.trim_start().trim_start_matches('│').trim_start().starts_with('→')).filter(|at| rows.len() - at <= 20)?;
        let line = typed.lines().nth(at).unwrap_or("").trim().trim_matches('│').trim();
        if full != typed && !line.starts_with('→') {
            // A faint marker: the box is empty (its own cursor is drawn on the placeholder's
            // first letter, not faint). A placeholder that asks for an answer ("Waiting for
            // decision (y/n/p)...", "Answer questions (Enter to select/next, Esc to skip)") is a
            // question, not the input: a key typed there answers it.
            let asks = ["(y/n", "Enter to", "Esc to"].iter().any(|q| rows[at].contains(q));
            return if asks { None } else { Some(String::new()) };
        }
        let t = cursor_bar_text(typed, at);
        return Some(if CURSOR_PLACEHOLDERS.iter().any(|p| t.to_lowercase().starts_with(p)) { String::new() } else { t });
    }
    input_text(&within_box(full, typed))
}

/// The text in Cursor's prompt bar, opened by the "→" in row `at`: a long one goes on in rows four
/// columns in, over the status rows at two.
pub(crate) fn cursor_bar_text(typed: &str, at: usize) -> String {
    let mut rows = typed.lines().skip(at);
    let first = rows.next().unwrap_or("").trim().trim_matches('│').trim().trim_start_matches('→').trim();
    let first = first.strip_suffix("ctrl+c to stop").unwrap_or(first).trim_end();
    let more = rows.take_while(|row| row.trim().is_empty() || row.starts_with("    ")).map(str::trim);
    std::iter::once(first).chain(more).collect::<Vec<_>>().join("\n").trim().to_string()
}

/// `box_text` of what the block shows now.
fn shown_box(bridge: &dyn crate::ServerBridge, id: &str, agent: &str) -> Option<String> {
    let (full, typed) = shown_rows(bridge.capture_vt(id), || bridge.capture_viewport(id, false).unwrap_or_default());
    box_text(&full, &typed, agent)
}

/// The writes that empty an input box showing `text`: Backspaces, for the cursor at its end; when
/// those left something, also from a cursor further back (`DeckStore.clearingKeys`): to the
/// line's end (⌃E), Backspaces, then Delete for what follows on later lines.
fn clearing_keys(text: &str, at_end: bool) -> Vec<Vec<u8>> {
    let count = text.chars().count() + 8;
    let back = vec![0x7fu8; count];
    if at_end {
        return vec![back];
    }
    vec![b"\x05".to_vec(), back, b"\x1b[3~".repeat(count)]
}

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

/// The agent's input box holds text that could not be taken out of it.
#[derive(Debug)]
pub(crate) struct InputBoxHeld;

impl std::fmt::Display for InputBoxHeld {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the terminal's input box holds unsent text")
    }
}

impl std::error::Error for InputBoxHeld {}

/// Empties the agent's input box, so that a prompt typed next stands there alone. False: there is
/// none to read (another agent, a dialog in its place). Err: [`InputBoxHeld`], or the terminal
/// took no keys.
pub(crate) fn empty_box(bridge: &dyn crate::ServerBridge, block: &BlockSnapshot) -> anyhow::Result<bool> {
    let agent = agent_id(block);
    if !matches!(agent.as_str(), "claude" | "codex" | "traex" | "cursor" | "agy") {
        return Ok(false);
    }
    let id = block.block_id.as_str();
    let screen = || bridge.capture_viewport(id, false).unwrap_or_default();
    // Waits while an interrupted prompt is deleted (`interrupt`), and lets go at once: the prompt
    // sent next takes this lock itself.
    drop(bridge.last_prompt(id).as_ref().map(|last| last.typing.read()));
    let text = screen();
    if gate(&text, &agent).is_some() {
        return Ok(false);
    }
    // A side chat or side question has the keys: they go back to the conversation, whose box is
    // emptied.
    if let Err(err) = crate::agent_input::leave_side_chat(bridge, id) {
        tracing::warn!(block = %id, error = %err, "the input box was not emptied");
        return Err(InputBoxHeld.into());
    }
    if agent == "agy" {
        return crate::typed_queue::empty_agy_box(bridge, id).map_err(|_| InputBoxHeld.into());
    }
    let shown_box = || shown_box(bridge, id, &agent);
    // No input box on screen (a dialog, or the agent's own screen): nothing to clear here.
    let Some(mut current) = shown_box() else { return Ok(false) };
    // Whether the box shows empty within half a second, and what it shows else.
    let emptied = |current: &mut String| {
        for _ in 0..6 {
            std::thread::sleep(Duration::from_millis(80));
            *current = shown_box().unwrap_or_default();
            if current.is_empty() {
                return true;
            }
        }
        false
    };
    let mut probed = false;
    for round in 0..3 {
        if current.is_empty() {
            return Ok(true);
        }
        let before = current.clone();
        for keys in clearing_keys(&current, round == 0) {
            bridge.write_block(id, &keys)?;
            std::thread::sleep(Duration::from_millis(60));
        }
        if emptied(&mut current) {
            return Ok(true);
        }
        // Nothing went: perhaps the agent's own suggestion, drawn as typed text. It gives way to
        // a typed space; typed text stays. The space goes again either way.
        if !probed && current == before {
            probed = true;
            bridge.write_block(id, b" ")?;
            let suggestion = emptied(&mut current);
            bridge.write_block(id, b"\x7f")?;
            if suggestion {
                return Ok(true);
            }
        }
    }
    Err(InputBoxHeld.into())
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
    let asked = crate::side_question::Request { op, id: field(request, "id"), text: field(request, "text") };
    match crate::side_question::request(state.bridge.as_ref(), &block.block_id, asked) {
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
        "cursor" => crate::dual_track::cursor_pending_question_on_screen(&live).and_then(|q| q.highlighted_option),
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
    fn agy_permissions_have_six_distinct_choices_and_require_a_live_cursor() {
        let text = include_str!("../../fugue-agents/tests/fixtures/screens/agy-tool-permission.txt");
        let g = gate(text, "agy").unwrap();
        assert_eq!(g["heading"], "tool:manage_task");
        assert_eq!(g["options"].as_array().unwrap().len(), 6);
        assert_eq!(g["highlighted"], 1);
        assert!(gate(&text.replace("> 2.", "  2."), "agy").is_none());
        assert!(gate(&format!("{text}\n> new prompt"), "agy").is_none());
        assert!(gate(&text.replace("in this conversation", "in this\nconversation"), "agy").is_some());
        assert!(gate(text, "codex").is_none());
    }

    #[test]
    fn interstitials_and_dialogs_with_roles_and_keys() {
        let codex = "\n> You are in /tmp/x\n\n  Trust this folder? Codex can read, edit, and run files here.\n\n› 1. Yes, continue\n  2. No, quit\n\n  Press enter to continue\n";
        let g = gate(codex, "codex").expect("folder trust");
        assert_eq!(g["kind"], "folder_trust");
        assert_eq!(g["highlighted"], 0);
        assert_eq!(g["options"][0]["role"], "accept");
        assert_eq!(g["options"][1]["role"], "decline");
        let cursor = "Workspace Trust Required\n\nDo you trust the contents of this directory?\n\n▶ [a] Trust this workspace\n  [q] Quit\n";
        let g = gate(cursor, "cursor").expect("cursor trust");
        assert_eq!(g["options"][0]["hotkey"], "a");
        assert_eq!(g["options"][1]["hotkey"], "q");
        assert_eq!(choice_keys(1, Some(0), Some("q")), Some(vec![b"q".to_vec()]));
        assert_eq!(choice_keys(1, Some(0), None), Some(vec![b"\x1b[B".to_vec(), b"\r".to_vec()]));
        assert_eq!(choice_keys(0, Some(2), None), Some(vec![b"\x1b[A".to_vec(), b"\x1b[A".to_vec(), b"\r".to_vec()]));
        assert_eq!(choice_keys(1, None, None), None);
        let update = "  ✨ Update available! 0.173.0 -> 0.174.0\n\n› 1. Update now (runs `npm i -g`)\n  2. Skip\n  3. Skip until next version\n";
        let g = gate(update, "codex").expect("update");
        assert_eq!(g["kind"], "update_available");
        assert_eq!(g["options"][1]["role"], "skip");
        assert!(gate("just a reply mentioning trust this folder?\n❯ \n", "claude").is_none());
    }

    /// What an agent asks permission for is on the card, with its own choices, whichever agent.
    #[test]
    fn permission_dialogs_say_what_is_asked() {
        macro_rules! at {
            ($name:literal) => {
                include_str!(concat!("../../fugue-agents/tests/fixtures/screens/", $name))
            };
        }
        let g = gate(at!("codex-approve-command.txt"), "codex").expect("codex");
        assert_eq!(g["kind"], "permission");
        assert_eq!(g["heading"], "Would you like to run the following command?");
        assert!(g["message"].as_str().unwrap().contains("$ make fetch"), "{g}");
        assert_eq!(g["highlighted"], 0);
        assert_eq!((&g["options"][0]["role"], &g["options"][2]["role"]), (&json!("accept"), &json!("decline")));
        for (text, agent, what) in [
            (at!("trae-approve-command.txt"), "traex", "$ git push origin demo"),
            (at!("claude-permission-dialog.txt"), "claude", "echo deck-probe > probe.txt"),
            (at!("agy-approve-command.txt"), "agy", "Requesting permission for: make deploy"),
            (at!("cursor-run-command.txt"), "cursor", "git push origin demo"),
        ] {
            let g = gate(text, agent).unwrap_or_else(|| panic!("{agent}"));
            assert_eq!(g["kind"], "permission", "{g}");
            assert!(g["message"].as_str().unwrap().contains(what), "{g}");
        }
        // The model list the user opened asks nothing.
        assert!(gate(at!("trae-model-picker.txt"), "traex").is_none());
        assert!(gate(at!("codex-model-picker.txt"), "codex").is_none());
    }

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

    /// A screen as the server formats it (`format_vt`): rules, the box's row, a footer, the
    /// closing cursor position and keyboard mode.
    fn vt_screen(box_row: &str) -> String {
        let rule = format!("\x1b[0m\x1b[38;2;128;128;128m{}\x1b[0m", "─".repeat(40));
        format!("\x1b]104\x07\x1b[?1049h\x1b[3g\x1b[9G\x1bH\x1b[0m\x1b[1manswer\x1b[0m\r\n{rule}\r\n{box_row}\r\n{rule}\r\n\x1b[2C\x1b[0m\x1b[38;2;246;226;183mgpt-5.5 high\x1b[0m · 62% context left\x1b[3;3H\x1b[0m\x1b[=7;1u")
    }

    #[test]
    fn a_faint_placeholder_or_suggestion_is_not_typed_text() {
        use super::super::deck_ui::vt_rows;
        // Codex's empty box: its placeholder is faint. Plain text reads it as input.
        let (full, typed) = vt_rows(&vt_screen("\x1b[0m\x1b[1m›\x1b[0m \x1b[0m\x1b[2mAsk Codex to do anything\x1b[0m"));
        assert_eq!(input_text(&full).as_deref(), Some("Ask Codex to do anything"));
        assert_eq!(box_text(&full, &typed, "codex").as_deref(), Some(""));
        // The footer and the rules are still read from the whole screen.
        assert_eq!(codex_speed::footer(&full).map(|f| (f.model, f.effort)), Some(("gpt-5.5".into(), "high".into())));
        // Typed text is plain; a colour's own numbers (38;2;2;2;2) do not make it faint.
        let (full, typed) = vt_rows(&vt_screen("\x1b[0m\x1b[1m›\x1b[0m fix the \x1b[38;2;2;2;2mbuild\x1b[0m"));
        assert_eq!(box_text(&full, &typed, "codex").as_deref(), Some("fix the build"));
        // Claude Code: typed text, then a suggestion's faint ghost text after it.
        let (full, typed) = vt_rows(&vt_screen("❯ run the\x1b[2m tests again\x1b[22m"));
        assert_eq!(box_text(&full, &typed, "claude").as_deref(), Some("run the"));
        let (full, typed) = vt_rows(&vt_screen("❯\x1b[1C\x1b[2mTry \"fix lint errors\"\x1b[0m"));
        assert_eq!(box_text(&full, &typed, "claude").as_deref(), Some(""));
        // Newer Claude Code draws its suggestion in grey, not faint: not typed after the cursor.
        // Before it (a dimmed part of what was typed), or in the text's colour, it is.
        let grey = "\x1b[38;2;95;95;95m";
        let (full, typed) = vt_rows(&vt_screen(&format!("❯\u{a0}\x1b[0m{grey}再跑一遍测试\x1b[0m")));
        assert_eq!(box_text(&full, &typed, "claude").as_deref(), Some(""));
        assert!(full.contains("再跑一遍测试"));
        let (full, typed) = vt_rows(&vt_screen(&format!("❯ {grey}run\x1b[0m the tests")).replace("\x1b[3;3H", "\x1b[3;16H"));
        assert_eq!(box_text(&full, &typed, "claude").as_deref(), Some("run the tests"));
        let (full, typed) = vt_rows(&vt_screen("❯ \x1b[38;2;20;20;20mrun the tests\x1b[0m"));
        assert_eq!(box_text(&full, &typed, "claude").as_deref(), Some("run the tests"));
        // Cursor CLI: the marker and the placeholder are faint while the box is empty; a paste's
        // token is faint and is input.
        let bar = |text: &str| format!("\x1b[48;5;236m \x1b[0m\r\n\x1b[48;5;236m {text}\x1b[0m\r\n\x1b[48;5;236m \x1b[0m");
        let (full, typed) = vt_rows(&bar("\x1b[2m→ Summarize the open pull requests\x1b[22m"));
        assert_eq!(box_text(&full, &typed, "cursor").as_deref(), Some(""));
        let (full, typed) = vt_rows(&bar("→ see \x1b[2m[Pasted text #1 +30 lines]\x1b[22m"));
        assert_eq!(box_text(&full, &typed, "cursor").as_deref(), Some("see [Pasted text #1 +30 lines]"));
        // Its own cursor is drawn in reverse video on the placeholder's first letter.
        let (full, typed) = vt_rows(&bar("\x1b[2m→ \x1b[0m\x1b[7mP\x1b[0m\x1b[2mlan, search, build anything\x1b[0m"));
        assert_eq!(box_text(&full, &typed, "cursor").as_deref(), Some(""));
        let (full, typed) = vt_rows(&bar("\x1b[2m→ Waiting for decision (y/n/p)...\x1b[0m"));
        assert_eq!(box_text(&full, &typed, "cursor"), None);
        // Codex beside its side view: the box ends at the rule's end, the view's text follows.
        let rule = format!("{}\x1b[2m│\x1b[0m side", "─".repeat(12));
        let split = |row: &str| format!("answer\n{rule}\n{row}\n{rule}\n  gpt-5.5 high");
        let (full, typed) = vt_rows(&split("\x1b[1m›\x1b[0m \x1b[2mAsk Codex\x1b[1C\x1b[0m│ notes.md ×"));
        assert_eq!(box_text(&full, &typed, "codex").as_deref(), Some(""));
        let (full, typed) = vt_rows(&split("\x1b[1m›\x1b[0m 修复构建\x1b[2C\x1b[2m│\x1b[0m notes.md ×"));
        assert_eq!(box_text(&full, &typed, "codex").as_deref(), Some("修复构建"));
        // No box on screen.
        let (full, typed) = vt_rows("\x1b[0mplain shell output\r\n$ ");
        assert_eq!(box_text(&full, &typed, "codex"), None);
        assert_eq!(box_text(&full, &typed, "cursor"), None);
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
