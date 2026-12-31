//! Owner pages' work that a remote terminal's id alone does not route, and history search.
//!
//! - History search (`searchHistory {pane, query, have, transcript?}`): the find bar's "History
//!   Matches" panel (the app's `TerminalHistorySearchPanel`). A page's xterm keeps the last
//!   10,000 lines; the server's terminal keeps far more. [`search_history`] finds the query in the
//!   server's scrollback above the page's lines (`have`) and, when the page asks (`transcript`:
//!   the pane shows its alternate screen or the page found nothing, as the app asks), in the pane's
//!   coding-agent transcript. A remote pane is searched on its host (`block.search_history`).
//! - On a remote host's session (owner pages only): Go to Directory lists the host's folders
//!   (`listDirs {pane}`), and New Tab / Split with a coding agent start one installed on the host,
//!   in the host's folder (`newTab {session, launch?, cwd?}`, `splitPane {pane, launch}`).
//!
//! - Deck mode (the page's Fugue Agents view of a tab, any page of the workspace): the agent's
//!   conversation in a terminal (`deckTranscript`, `web_terminal_deck.rs`) and a
//!   prompt sent to it as Fugue Agents sends one (`deckSend {pane, text, raw?}`: Codex/TRAE's own
//!   queue, else the text typed and Enter once it shows, `fugue_conversations::agent_input`; with `raw`, a short
//!   key sequence as it is). A remote pane's conversation is asked of its host.
//!
//! A host whose (older) server lacks the call refuses with `unsupported` and the reason as `key`.

use super::{remote, same_page_id, Grant, NavOutcome, WebTerminalState};
use axum::http::StatusCode;
use fugue_conversations::dual_track::{extract_structured_transcript, TranscriptTurnKind};
use fugue_protocol::{BlockSnapshot, SessionSnapshot};
use serde_json::{json, Value};

/// Matches a search returns at most (the app's limit).
pub const HISTORY_LIMIT: usize = 200;
/// The transcript turns searched, newest last (the app's `maxTurns`).
const TRANSCRIPT_TURNS: usize = 200;
/// The longest query a page may send.
const MAX_QUERY: usize = 512;

/// Nav actions this module answers; `None` leaves the request to `nav_perform`.
pub(super) fn perform(state: &WebTerminalState, session: &Grant, request: &Value) -> Option<NavOutcome> {
    let action = request.get("action").and_then(Value::as_str)?;
    let field = |k: &str| request.get(k).and_then(Value::as_str).unwrap_or("");
    // Deck mode's conversation, images and seen state (`web_terminal_deck.rs`).
    if let Some(done) = super::deck::perform(state, request) {
        return Some(done);
    }
    match action {
        "searchHistory" => Some(history(state, request)),
        "deckSend" => Some(deck_send(state, request)),
        "submitInput" => Some(submit_input(state, request)),
        "listDirs" if remote::is_remote_id(field("pane")) => {
            let sessions = state.bridge.list_sessions();
            let Some(block) = block_named(&sessions, field("pane")) else { return Some(gone()) };
            let params = json!({ "id": block.block_id, "path": field("path"), "prefix": field("prefix") });
            Some(match state.bridge.remote_host_action("list_dirs", &params) {
                Ok(listing @ Value::Object(_)) => NavOutcome::with(listing),
                Ok(_) => NavOutcome::failure("path", StatusCode::BAD_REQUEST),
                Err(err) => refusal(&err).unwrap_or_else(|| NavOutcome::failure("path", StatusCode::BAD_REQUEST)),
            })
        }
        "newTab" if remote::is_remote_id(field("session")) && remote::owner(session) => {
            let sessions = state.bridge.list_sessions();
            let target = sessions.iter().find(|s| same_page_id(&s.session_id, field("session")))?;
            // The host checks the folder: it is the host's, not this machine's.
            let cwd = match request.get("cwd") {
                None | Some(Value::Null) => None,
                Some(Value::String(dir)) if dir.starts_with('/') || dir.starts_with('~') => Some(dir.clone()),
                Some(_) => return Some(NavOutcome::failure("cwd", StatusCode::BAD_REQUEST)),
            };
            let place = json!({ "kind": "new_window", "session_id": target.session_id });
            let started = match launch_of(request) {
                Some(agent) => launch(state, &target.session_id, agent, cwd.as_deref(), place),
                None => state.bridge.new_tab(&target.session_id, cwd.as_deref()).map(|b| b.block_id),
            };
            Some(match started {
                Ok(block) => NavOutcome::open(block),
                Err(err) => refusal(&err).unwrap_or_else(|| NavOutcome::failure("create", StatusCode::CONFLICT)),
            })
        }
        "splitPane" if remote::is_remote_id(field("pane")) && launch_of(request).is_some() && remote::owner(session) => {
            let sessions = state.bridge.list_sessions();
            let anchor = block_named(&sessions, field("pane")).filter(|b| b.exited.is_none())?;
            let direction = match field("direction") {
                d @ ("right" | "down" | "left" | "up") => d,
                "" if field("axis") == "rows" => "down",
                "" => "right",
                _ => return Some(NavOutcome::failure("request", StatusCode::BAD_REQUEST)),
            };
            let place = json!({ "kind": "split", "block_id": anchor.block_id, "direction": direction });
            let agent = launch_of(request)?;
            Some(match launch(state, &anchor.block_id, agent, Some(&anchor.cwd), place) {
                Ok(block) => NavOutcome::focus(block),
                Err(err) => refusal(&err).unwrap_or_else(|| NavOutcome::failure("create", StatusCode::CONFLICT)),
            })
        }
        _ => None,
    }
}

fn gone() -> NavOutcome {
    NavOutcome::failure("gone", StatusCode::CONFLICT)
}

fn block_named<'a>(sessions: &'a [SessionSnapshot], page: &str) -> Option<&'a BlockSnapshot> {
    sessions
        .iter()
        .flat_map(|s| s.windows.iter())
        .flat_map(|w| w.blocks.iter())
        .find(|b| same_page_id(&b.block_id, page))
}

/// The coding agent a request starts (`launch`), if it is not the shell.
fn launch_of(request: &Value) -> Option<&str> {
    request.get("launch").and_then(Value::as_str).filter(|id| !id.is_empty() && *id != "shell")
}

/// Starts `agent`, installed on the host of `on` (a remote id), at `place`; the new terminal.
fn launch(state: &WebTerminalState, on: &str, agent: &str, cwd: Option<&str>, place: Value) -> anyhow::Result<String> {
    let known = state.bridge.remote_host_action("agent", &json!({ "id": on, "launch": agent }))?;
    let id = known.get("id").and_then(Value::as_str).unwrap_or(agent);
    let mut params = json!({ "agent": id, "target": place, "focus": false });
    if let Some(cwd) = cwd.filter(|c| !c.trim().is_empty()) {
        params["cwd"] = json!(cwd);
    }
    let launched = state.bridge.launch_agent(&params)?;
    launched
        .get("block_id")
        .and_then(Value::as_str)
        .map(String::from)
        .ok_or_else(|| anyhow::anyhow!("agent.launch gave no block"))
}

/// A host's refusal (`unsupported: <reason>`, `launch: …`) as the page's answer.
pub(super) fn refusal(err: &anyhow::Error) -> Option<NavOutcome> {
    let message = err.to_string();
    let (code, text) = message.split_once(':')?;
    let error = match code.trim() {
        "unsupported" => "unsupported",
        "launch" => "launch",
        "offline" => "offline",
        "timeout" => "timeout",
        _ => return None,
    };
    let status = if error == "timeout" { StatusCode::GATEWAY_TIMEOUT } else { StatusCode::CONFLICT };
    Some(NavOutcome { key: Some(text.trim().to_string()), ..NavOutcome::failure(error, status) })
}

fn history(state: &WebTerminalState, request: &Value) -> NavOutcome {
    let field = |k: &str| request.get(k).and_then(Value::as_str).unwrap_or("");
    let query: String = field("query").chars().take(MAX_QUERY).collect();
    let have = request.get("have").and_then(Value::as_u64).unwrap_or(0) as usize;
    let transcript = request.get("transcript").and_then(Value::as_bool).unwrap_or(false);
    let sessions = state.bridge.list_sessions();
    let Some(block) = block_named(&sessions, field("pane")) else { return gone() };
    if remote::is_remote_id(&block.block_id) {
        let params = json!({ "id": block.block_id, "query": query, "have": have, "transcript": transcript });
        return match state.bridge.remote_host_action("search_history", &params) {
            Ok(found @ Value::Object(_)) => NavOutcome::with(found),
            Ok(_) => gone(),
            Err(err) => refusal(&err).unwrap_or_else(gone),
        };
    }
    let plain = state.bridge.capture_plain(&block.block_id, true).unwrap_or_default();
    let viewport = state.bridge.capture_viewport(&block.block_id, false).unwrap_or_default();
    NavOutcome::with(search_history(block, &plain, &viewport, &query, have, transcript, HISTORY_LIMIT))
}

/// The longest prompt Deck mode sends, in characters.
const DECK_PROMPT_MAX: usize = 32_000;

/// `deckSend`: the prompt to the pane's agent as Fugue Agents' desktop sends one to an agent in a
/// terminal tab (`fugue_conversations::agent_input`): a Codex/TRAE not on the hosted app-server gets it through
/// its own queue (`<cli> queue --thread <id> --message=<text>`), Codex only while it works; else
/// it is typed (after the
/// agent's input box is emptied, with `clear`), and Enter follows once the text shows in the
/// terminal and the screen is still (Codex and TRAE take an Enter within 120 ms of a burst of
/// text as part of a paste, a newline). The answer says which: `{sent, via: "queue"|"typed"}`,
/// with `left: true` when the text still stands in Claude Code's input box after the Enter.
/// With `raw`, a key sequence of at most 16 characters written as it is (an approval's choice,
/// Ctrl-C to stop), as Deck's `sendRawInput`.
fn deck_send(state: &WebTerminalState, request: &Value) -> NavOutcome {
    let raw = request.get("raw").and_then(Value::as_bool) == Some(true);
    let given = request.get("text").and_then(Value::as_str).unwrap_or("");
    let text = if raw { given } else { given.trim() };
    if text.is_empty() {
        return NavOutcome::failure("request", StatusCode::BAD_REQUEST);
    }
    if text.chars().count() > if raw { 16 } else { DECK_PROMPT_MAX } {
        return NavOutcome::failure("size", StatusCode::PAYLOAD_TOO_LARGE);
    }
    let pane = request.get("pane").and_then(Value::as_str).unwrap_or("");
    let sessions = state.bridge.list_sessions();
    let Some(block) = block_named(&sessions, pane).filter(|b| b.exited.is_none()) else { return gone() };
    if raw {
        // Ctrl+C is the page's Stop.
        let wrote = if text == "\u{3}" {
            fugue_conversations::interrupt::interrupt(state.bridge.clone(), &block.block_id, text.as_bytes())
        } else {
            state.bridge.write_block(&block.block_id, text.as_bytes())
        };
        return match wrote {
            Ok(()) => NavOutcome::with(json!({ "sent": true })),
            Err(err) => refusal(&err).unwrap_or_else(gone),
        };
    }
    let clears = request.get("clear").and_then(Value::as_bool) == Some(true);
    if fugue_conversations::agent_input::try_queue(state.bridge.as_ref(), block, text, clears) {
        return NavOutcome::with(json!({ "sent": true, "via": "queue" }));
    }
    // Nothing else of Fugue's types between the emptied box and the prompt.
    let turn = fugue_conversations::agent_input::typing(state.bridge.as_ref(), &block.block_id);
    let _turn = turn.lock();
    // Typed: the agent's input box emptied first when the page asks (`clear`, as `deckClear`);
    // a box that cannot be emptied refuses the prompt (`input`).
    if clears {
        let cleared = super::deck_cards::clear(state, request);
        if cleared.error.is_some() {
            return cleared;
        }
    }
    let typed = fugue_conversations::agent_input::type_and_submit(state.bridge.as_ref(), &block.block_id, text, &fugue_conversations::agent_input::SubmitTiming::for_text(text));
    match typed {
        Ok(submitted) if submitted.left_in_input => NavOutcome::with(json!({ "sent": true, "via": "typed", "left": true })),
        Ok(_) => NavOutcome::with(json!({ "sent": true, "via": "typed" })),
        Err(err) => refusal(&err).unwrap_or_else(gone),
    }
}

/// `submitInput`: the Web Shell's Compose box sent with Return (the page's `pasteText`), into the
/// pane as the box pastes it: lines ending in `\r`, escape characters left out, between `ESC[200~`
/// and `ESC[201~` when the terminal asked for bracketed paste (`bracketed`, as the page sees it).
/// Then one Enter, once the terminal shows the text and is still (`agent_input::paste_and_submit`).
/// The page sent Return 50 ms after the paste. A busy agent read both at once: Codex and TRAE took
/// the Enter for part of a paste, and Cursor CLI holds an Enter that comes in the same read as a
/// paste's end until the next key. A shell at its prompt gets the same text and Return as before.
/// `{sent: true}`. A tree with `submitInput` says the server has it; the page pastes and sends
/// Return itself otherwise.
fn submit_input(state: &WebTerminalState, request: &Value) -> NavOutcome {
    let given = request.get("text").and_then(Value::as_str).unwrap_or("");
    let text = given.replace('\x1b', "").replace("\r\n", "\r").replace('\n', "\r");
    if text.is_empty() {
        return NavOutcome::failure("request", StatusCode::BAD_REQUEST);
    }
    if text.chars().count() > DECK_PROMPT_MAX {
        return NavOutcome::failure("size", StatusCode::PAYLOAD_TOO_LARGE);
    }
    let bracketed = request.get("bracketed").and_then(Value::as_bool) == Some(true);
    let pane = request.get("pane").and_then(Value::as_str).unwrap_or("");
    let sessions = state.bridge.list_sessions();
    let Some(block) = block_named(&sessions, pane).filter(|b| b.exited.is_none()) else { return gone() };
    let timing = fugue_conversations::agent_input::SubmitTiming::for_text(&text);
    match fugue_conversations::agent_input::paste_and_submit(state.bridge.as_ref(), &block.block_id, &text, bracketed, &timing) {
        Ok(_) => NavOutcome::with(json!({ "sent": true })),
        Err(err) => refusal(&err).unwrap_or_else(gone),
    }
}

/// One history match.
struct Found {
    text: String,
    before: Option<String>,
    after: Option<String>,
    source: String,
}

/// History search in a terminal (the app's `AltScreenHistorySearcher`): the query (any case) in
/// the coding agent's transcript when `transcript` (its last 200 turns), then in the scrollback
/// above the last `have` lines of `plain` (the lines a page already has and searches itself),
/// newest first, each text once, never a line on screen now (`viewport`). At most `limit`
/// matches, each with the nearest non-empty lines around it; `total` counts them all.
/// `{matches: [{text, before?, after?, source}], total}`; `source` is the agent's name or
/// "Scrollback".
pub fn search_history(
    block: &BlockSnapshot,
    plain: &str,
    viewport: &str,
    query: &str,
    have: usize,
    transcript: bool,
    limit: usize,
) -> Value {
    let needle = query.trim_matches(|c| c == '\n' || c == '\r').to_lowercase();
    if needle.trim().is_empty() {
        return json!({ "matches": [], "total": 0 });
    }
    let on_screen: std::collections::HashSet<String> =
        viewport.lines().map(|l| l.trim().to_string()).filter(|l| !l.is_empty()).collect();
    let mut found: Vec<Found> = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut total = 0usize;
    let mut collect = |lines: &[String], source: &str| {
        for idx in (0..lines.len()).rev() {
            let raw = &lines[idx];
            if !raw.to_lowercase().contains(&needle) {
                continue;
            }
            let trimmed = raw.trim();
            if trimmed.is_empty() || on_screen.contains(trimmed) || !seen.insert(trimmed.to_string()) {
                continue;
            }
            total += 1;
            if found.len() < limit {
                found.push(Found {
                    text: trimmed.to_string(),
                    before: nearest_line(lines, idx as isize - 1, -1),
                    after: nearest_line(lines, idx as isize + 1, 1),
                    source: source.to_string(),
                });
            }
        }
    };
    if transcript {
        let snapshot = extract_structured_transcript(block, viewport);
        if snapshot.source.starts_with("track_a") {
            let turns = &snapshot.turns[snapshot.turns.len().saturating_sub(TRANSCRIPT_TURNS)..];
            let lines: Vec<String> = turns
                .iter()
                .filter(|t| matches!(t.kind, TranscriptTurnKind::User | TranscriptTurnKind::Assistant))
                .flat_map(|t| t.text.lines().map(|l| l.trim_end().to_string()).collect::<Vec<_>>())
                .collect();
            collect(&lines, &snapshot.agent_name);
        }
    }
    let rows: Vec<&str> = plain.lines().collect();
    let older: Vec<String> = rows[..rows.len().saturating_sub(have)].iter().map(|l| l.trim_end().to_string()).collect();
    collect(&older, "Scrollback");
    let matches: Vec<Value> = found
        .into_iter()
        .map(|f| {
            let mut m = json!({ "text": f.text, "source": f.source });
            if let Some(before) = f.before {
                m["before"] = json!(before);
            }
            if let Some(after) = f.after {
                m["after"] = json!(after);
            }
            m
        })
        .collect();
    json!({ "matches": matches, "total": total })
}

/// The nearest line within three steps that is neither empty nor chrome (rules, boxes, spinners).
fn nearest_line(lines: &[String], start: isize, step: isize) -> Option<String> {
    let mut idx = start;
    for _ in 0..3 {
        if idx < 0 || idx as usize >= lines.len() {
            return None;
        }
        let candidate = lines[idx as usize].trim();
        if !candidate.is_empty() && !is_noise(candidate) {
            return Some(candidate.to_string());
        }
        idx += step;
    }
    None
}

/// A line of nothing but box drawing, block elements, braille spinners, rules and spaces.
fn is_noise(line: &str) -> bool {
    !line.chars().any(|c| {
        let v = c as u32;
        let boxy = (0x2500..=0x259F).contains(&v) || (0x2800..=0x28FF).contains(&v);
        !boxy && !matches!(c, '-' | '_' | '=' | '─' | '━' | '│') && !c.is_whitespace()
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    fn shell_block() -> BlockSnapshot {
        serde_json::from_value(json!({
            "block_id": "block:a", "window_id": "window:a", "session_id": "session:s", "title": "zsh",
            "label": null, "program_name": "zsh", "cwd": "/work", "cols": 80, "rows": 24, "cell_width": 8,
            "cell_height": 16, "pid": 1, "foreground_group": 1, "starting": false, "exited": null,
            "output_seq": 0, "statuses": {}
        }))
        .unwrap()
    }

    #[test]
    fn history_finds_the_scrollback_above_the_pages_lines_newest_first() {
        let plain = "build one ok\n────────\nneedle alpha\nbetween\nNEEDLE beta\nafter\nrecent needle\nprompt $ needle on screen";
        let viewport = "prompt $ needle on screen";
        // The page has the last two lines: those are its own to search.
        let found = search_history(&shell_block(), plain, viewport, "needle", 2, false, 10);
        let texts: Vec<&str> = found["matches"].as_array().unwrap().iter().map(|m| m["text"].as_str().unwrap()).collect();
        assert_eq!(texts, ["NEEDLE beta", "needle alpha"]);
        assert_eq!(found["total"], 2);
        assert_eq!(found["matches"][0]["before"], "between");
        assert_eq!(found["matches"][0]["after"], "after");
        assert_eq!(found["matches"][1]["before"], "build one ok", "rules are skipped for context");
        assert_eq!(found["matches"][0]["source"], "Scrollback");
        // Each text once, the limit kept, the total counting all.
        let repeated = "x needle\nx needle\ny needle\nz needle\n";
        let found = search_history(&shell_block(), repeated, "", "needle", 0, false, 2);
        assert_eq!(found["matches"].as_array().unwrap().len(), 2);
        assert_eq!(found["total"], 3);
        assert_eq!(search_history(&shell_block(), plain, viewport, " \n", 0, false, 10)["total"], 0);
    }

    /// A workspace of one session with `block:A` (Claude Code, running) and `block:B` (exited); the
    /// transcript it answers for `block:A` and the input written to each terminal.
    struct DeckBridge {
        async_question: bool,
        written: parking_lot::Mutex<Vec<(String, String, std::time::Instant)>>,
    }

    impl fugue_conversations::ServerBridge for DeckBridge {
        fn list_sessions(&self) -> Vec<SessionSnapshot> {
            let mut agent = shell_block();
            agent.program_name = if self.async_question { "codex" } else { "claude" }.into();
            let mut done = shell_block();
            done.block_id = "block:b".into();
            done.exited = Some(0);
            serde_json::from_value(json!([{ "session_id": "session:s", "label": "s", "cwd": "/work", "active_window_id": null,
                "revision": 1, "windows": [{ "window_id": "window:a", "session_id": "session:s", "label": "", "focused_block_id": "block:a",
                "layout": { "type": "terminal", "block_id": "block:a" }, "floating": [], "zoomed_block_id": null,
                "blocks": [agent, done], "activity": null, "muted": false, "recent_focus": [] }] }]))
            .unwrap()
        }
        fn get_block(&self, _: &str) -> Option<BlockSnapshot> {
            None
        }
        fn create_block(&self, _: Option<&str>, _: Option<&str>, _: Option<Vec<String>>, _: Option<String>) -> anyhow::Result<BlockSnapshot> {
            anyhow::bail!("not here")
        }
        fn write_block(&self, id: &str, data: &[u8]) -> anyhow::Result<()> {
            self.written.lock().push((id.to_string(), String::from_utf8_lossy(data).into_owned(), std::time::Instant::now()));
            Ok(())
        }
        fn resize_block(&self, _: &str, _: u16, _: u16) -> anyhow::Result<()> {
            Ok(())
        }
        fn capture_plain(&self, _: &str, _: bool) -> anyhow::Result<String> {
            Ok(String::new())
        }
        fn capture_viewport(&self, id: &str, _: bool) -> anyhow::Result<String> {
            // The terminal shows what was typed into it, at once.
            Ok(self.written.lock().iter().filter(|(b, _, _)| b == id).map(|(_, t, _)| t.as_str()).collect())
        }
        fn capture_vt(&self, _: &str) -> anyhow::Result<Vec<u8>> {
            Ok(Vec::new())
        }
        fn subscribe_raw_output(&self, _: &str) -> anyhow::Result<tokio::sync::broadcast::Receiver<Vec<u8>>> {
            anyhow::bail!("not here")
        }
        fn app_server_thread(&self, _: &str) -> Option<Value> {
            self.async_question.then(|| json!({"thread_id":"hosted"}))
        }
        fn block_transcript(&self, id: &str) -> anyhow::Result<Value> {
            if self.async_question {
                return Ok(json!({"pending_question": {"picker_kind":"codex_async","tool_use_id":"call-1",
                    "questions":[{"question":"Where?", "options":[{"label":"A"},{"label":"B"}]}]}}));
            }
            anyhow::ensure!(id == "block:a", "block not found: {id}");
            let turns: Vec<Value> = (0..5)
                .map(|i| json!({ "id": format!("t{i}"), "kind": if i % 2 == 0 { "user" } else { "assistant" }, "text": format!("turn {i}"), "tools": [] }))
                .collect();
            Ok(json!({ "agent_name": "Claude Code", "activity": "working", "source": "track_a_claude", "turns": turns,
                "viewport_tail": "", "goal_state": { "objective": "ship it", "status": "active" } }))
        }
    }

    fn deck_page() -> (Arc<WebTerminalState>, Arc<DeckBridge>, Grant) {
        let bridge = Arc::new(DeckBridge { written: Default::default(), async_question: false });
        let state = WebTerminalState::new(bridge.clone());
        (state, bridge, super::super::permanent_session_grant("t", 0))
    }

    fn answer(state: &WebTerminalState, grant: &Grant, request: Value) -> (Option<&'static str>, Value) {
        let outcome = perform(state, grant, &request).expect("a Deck action");
        (outcome.error, outcome.extra.unwrap_or(Value::Null))
    }

    #[test]
    fn deck_async_reply_reaches_the_asking_terminal_once_even_when_hosted() {
        let bridge = Arc::new(DeckBridge { written: Default::default(), async_question: true });
        let state = WebTerminalState::new(bridge.clone());
        let mut request = json!({ "action":"deckAnswer", "pane":"A", "tool_use_id":"older", "answers":[{"selected":[1]}] });
        assert!(super::super::deck_ui::perform(&state, &request).unwrap().error.is_some());
        assert!(bridge.written.lock().is_empty());
        request["tool_use_id"] = json!("call-1");
        let outcome = super::super::deck_ui::perform(&state, &request).unwrap();
        assert_eq!(outcome.error, None);
        let writes = bridge.written.lock();
        let text = fugue_agents::codex_ask::reply_text("call-1", &[(0, "Where?", "B")]);
        assert_eq!(writes.len(), 2);
        assert_eq!(writes[0].1, format!("\x1b[200~{text}\x1b[201~"));
        assert_eq!(writes[1].1, "\r");
    }

    /// A prompt from Deck mode to Claude Code is typed as Fugue Agents types it: the text, then
    /// Enter on its own once the text shows, at least a quarter of a second later; nothing for an
    /// empty prompt or an exited terminal.
    #[test]
    fn deck_send_types_the_text_then_enter_after_a_pause() {
        let (state, bridge, grant) = deck_page();
        let (error, sent) = answer(&state, &grant, json!({ "action": "deckSend", "pane": "A", "text": "  fix the build\nthen test \n" }));
        assert_eq!((error, sent), (None, json!({ "sent": true, "via": "typed" })));
        let written = bridge.written.lock().clone();
        assert_eq!(written.iter().map(|(id, text, _)| (id.as_str(), text.as_str())).collect::<Vec<_>>(),
                   [("block:a", "fix the build\nthen test"), ("block:a", "\r")]);
        assert!(written[1].2 - written[0].2 >= fugue_conversations::agent_input::MIN_SUBMIT_DELAY);
        assert_eq!(answer(&state, &grant, json!({ "action": "deckSend", "pane": "A", "text": " \n " })).0, Some("request"));
        assert_eq!(answer(&state, &grant, json!({ "action": "deckSend", "pane": "b", "text": "hi" })).0, Some("gone"));
        let long = "x".repeat(DECK_PROMPT_MAX + 1);
        assert_eq!(answer(&state, &grant, json!({ "action": "deckSend", "pane": "A", "text": long })).0, Some("size"));
        assert_eq!(bridge.written.lock().len(), 2);
        // A key sequence (an approval's choice, Ctrl-C) goes as it is, with no Enter after it.
        assert_eq!(answer(&state, &grant, json!({ "action": "deckSend", "pane": "a", "text": "\u{3}", "raw": true })).0, None);
        assert_eq!(answer(&state, &grant, json!({ "action": "deckSend", "pane": "a", "text": "x".repeat(17), "raw": true })).0, Some("size"));
        let written = bridge.written.lock().clone();
        assert_eq!(written.iter().skip(2).map(|(_, text, _)| text.as_str()).collect::<Vec<_>>(), ["\u{3}"]);
    }

    /// The Web Shell's Compose box with Return (`submitInput`): pasted as the box pastes it
    /// (bracketed when asked, lines ending in `\r`, no escape characters), then Return on its own
    /// once the text shows; nothing for an empty box or an exited terminal.
    #[test]
    fn submit_input_pastes_as_the_box_does_then_presses_return() {
        let (state, bridge, grant) = deck_page();
        let (error, sent) = answer(&state, &grant, json!({ "action": "submitInput", "pane": "A", "text": "ls\n\u{1b}[201~pwd", "bracketed": true }));
        assert_eq!((error, sent), (None, json!({ "sent": true })));
        let (error, _) = answer(&state, &grant, json!({ "action": "submitInput", "pane": "A", "text": "echo hi " }));
        assert_eq!(error, None);
        let written = bridge.written.lock().clone();
        assert_eq!(
            written.iter().map(|(_, text, _)| text.as_str()).collect::<Vec<_>>(),
            ["\u{1b}[200~ls\r[201~pwd\u{1b}[201~", "\r", "echo hi ", "\r"],
            "a paste the text cannot end early, and a plain one as typed"
        );
        assert!(written[1].2 - written[0].2 >= fugue_conversations::agent_input::MIN_SUBMIT_DELAY);
        assert_eq!(answer(&state, &grant, json!({ "action": "submitInput", "pane": "A", "text": "\u{1b}" })).0, Some("request"));
        assert_eq!(answer(&state, &grant, json!({ "action": "submitInput", "pane": "b", "text": "hi" })).0, Some("gone"));
        assert_eq!(bridge.written.lock().len(), 4);
    }

    /// The page's Stop, a raw Ctrl+C: the prompt Claude Code puts back does not go along with the
    /// page's next one. Another raw key is only written.
    #[test]
    fn deck_stop_deletes_the_prompt_that_comes_back() {
        use fugue_conversations::claude_terminal_stand_in::ClaudeTerminal;
        let term = Arc::new(ClaudeTerminal { returns_after: std::time::Duration::from_millis(200), ..Default::default() });
        let state = WebTerminalState::new(term.clone());
        let grant = super::super::permanent_session_grant("t", 0);
        let send = |more: Value| {
            let mut request = json!({ "action": "deckSend", "pane": "claude" });
            request.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
            assert_eq!(answer(&state, &grant, request).1["sent"], true);
        };
        send(json!({ "text": "the old task" }));
        send(json!({ "text": "\u{3}", "raw": true }));
        send(json!({ "text": "the new one", "clear": true }));
        assert_eq!(term.prompts(), ["the old task", "the new one"]);
        send(json!({ "text": "\u{1b}", "raw": true }));
        std::thread::sleep(std::time::Duration::from_millis(400));
        assert_eq!(term.input(), "the new one", "Esc is not the page's Stop");

        // While the prompt that came back is being deleted, the page neither empties the box nor types.
        let before = term.writes().len();
        let deleting = term.last.typing.write();
        std::thread::scope(|scope| {
            let sending = scope.spawn(|| send(json!({ "text": "one more", "clear": true })));
            std::thread::sleep(std::time::Duration::from_millis(300));
            assert_eq!(term.writes().len(), before);
            drop(deleting);
            sending.join().unwrap();
        });
        assert_eq!(term.prompts().last().unwrap(), "one more");
    }

    #[test]
    fn noise_lines_are_rules_boxes_and_spinners() {
        assert!(is_noise("──── ═"));
        assert!(is_noise("⠋ "));
        assert!(!is_noise("── ok ──"));
    }
}
