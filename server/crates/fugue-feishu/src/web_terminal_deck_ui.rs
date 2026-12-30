//! Deck mode's chrome and composer on the Web Shell page: what Fugue Agents does around the
//! conversation, done by the server for the page (the conversation itself is `more::deck_*`).
//!
//! Nav actions, each on a pane the workspace shows:
//! - `deckLaunch {agent, prompt, cwd?, session? | host?+sessionLabel?, replace?, model?, effort?,
//!   speed?, label?}`: a new conversation (`agent.launch` with its first prompt) in a new tab of
//!   `session`, a new session (on `host`), or in place of the agent in `replace` (Deck's handoff:
//!   the new agent beside it, then the old one closed). Like the page's other launches it never
//!   asks for a permission mode: the agent starts in its own default and asks before it acts.
//! - `deckInfo {pane}`: model, effort, context used, Claude Code's permission mode, the folder's
//!   branch and changes, the agent's `/` commands (`DeckComposerCommands`).
//! - `deckCatalog {host?, pane?, refresh?}`: the installed agents and their models (`agent.catalog`),
//!   asked of the CLIs again with `refresh`.
//! - `deckSettings {pane, model?, effort?, permission?, intoTurn?}`: `/model`, `/effort` typed
//!   into an agent that takes input now (idle, or only background work left), with an empty input;
//!   with `intoTurn` (a prompt waits for it) Claude Code's reasoning level alone also into its
//!   running turn (`takes_typed_settings`). Claude Code's permission mode by Shift-Tab until its
//!   status line shows it (`DeckStore+ModelSwitch`, `DeckStore+Permissions`).
//! - `deckQueue {pane, op: sendNow|edit, text?}`: the prompts waiting in the agent's queue sent at
//!   once, or taken back into the page's composer (`agent_queue`).
//! - `deckAnswer {pane, tool_use_id, answers: [{selected, text?}], skip?}`: Claude Code's
//!   AskUserQuestion answered in its picker (`DeckClaudeQuestion`); Cursor's, Codex's, TRAE's and
//!   Antigravity's pickers through `deck_cards::answer_picker`.
//! - `deckMentions {pane, query}`: files and folders for `@` (`DeckMentionIndex`).
//! - `deckUpload {name, data}`: an attachment saved on this Mac, its path for `@path`. Saved in
//!   the page's own folder (`uploads_dir`), kept a week: the conversation shows an image from
//!   there (`deck_images`) for as long, also after a reload.
//! - `deckGit`, `deckFiles {path}`, `deckFile {path}`: the side panel's Changes, Files, Preview
//!   (`deckFile` also takes an absolute or `~/…` path, `file_target`). Web pages, HTML, PDF, SVG,
//!   video and audio are previewed on the preview origin instead (`deckPreview`, `preview`).
//!
//! Folders, files and git are read on this machine: a remote host's pane gets `remote`, and one whose
//! folder does not answer (macOS asks whether Fugue may read it, a disk is gone) `held` in a few
//! seconds (`folder_wait`); `deckInfo` answers without what it would have read there.

use super::{remote, same_page_id, NavOutcome, WebTerminalState};
use crate::dual_track;
use crate::folder_wait::within;
use axum::http::StatusCode;
use fugue_protocol::{BlockSnapshot, SessionSnapshot};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

/// The longest first prompt a launch takes, in characters (`deckSend`'s limit).
const PROMPT_MAX: usize = 32_000;
/// The largest attachment, in bytes (decoded), and the largest request body that carries one.
const UPLOAD_MAX: usize = 12 * 1024 * 1024;
pub(super) const BODY_MAX: usize = UPLOAD_MAX / 3 * 4 + 64 * 1024;
/// A prompt's request: 32,000 characters of up to 4 bytes, escaped.
const PROMPT_BODY_MAX: usize = 192 * 1024;

/// The largest nav request body allowed for its action: attachments and prompts are larger than
/// the 4 KB the other actions get. The action is found without parsing the body.
pub(super) fn body_max(body: &[u8]) -> usize {
    let head = String::from_utf8_lossy(&body[..body.len().min(256)]);
    if head.contains("\"action\":\"deckUpload\"") {
        BODY_MAX
    } else if ["deckSend", "deckLaunch", "submitInput"].iter().any(|a| head.contains(&format!("\"action\":\"{a}\""))) {
        PROMPT_BODY_MAX
    } else {
        0
    }
}
/// The most `@` entries a query answers (`DeckMentionIndex.limit`).
const MENTION_LIMIT: usize = 50;
/// The most files the `@` index holds (`DeckMentionIndex.maxEntries`).
const INDEX_MAX: usize = 150_000;
/// The largest file `deckFile` shows, and the largest diff `deckGit` sends for one file.
/// How long a page waits for what is read in a pane's folder once the folder has opened (the page
/// itself gives up on such a read after 20 s), and for its changes, which Git may take long over.
const READ_WAIT: Duration = Duration::from_secs(16);
const GIT_WAIT: Duration = Duration::from_secs(50);
const PREVIEW_MAX: usize = 512 * 1024;
const DIFF_MAX: usize = 256 * 1024;

pub(super) fn perform(state: &WebTerminalState, request: &Value) -> Option<NavOutcome> {
    let action = request.get("action").and_then(Value::as_str)?;
    Some(match action {
        "deckLaunch" => launch(state, request),
        "deckInfo" => info(state, request),
        "deckCatalog" => catalog(state, request),
        "deckSettings" => settings(state, request),
        "deckQueue" => queue(state, request),
        "deckAnswer" => answer(state, request),
        "deckMentions" => mentions(state, request),
        "deckUpload" => upload(request),
        "deckGit" => at_folder(state, request, GIT_WAIT, git_changes),
        "deckFiles" => {
            let path = field(request, "path").to_string();
            at_folder(state, request, READ_WAIT, move |dir| files(dir, &path))
        }
        "deckFile" => file_target(state, request, field(request, "path")).map_or_else(|e| e, |path| {
            within(&folder_of(&path), READ_WAIT, move || file(&path)).unwrap_or_else(|_| held())
        }),
        _ => return None,
    })
}

pub(super) fn field<'a>(request: &'a Value, key: &str) -> &'a str {
    request.get(key).and_then(Value::as_str).unwrap_or("")
}

pub(super) fn gone() -> NavOutcome {
    NavOutcome::failure("gone", StatusCode::CONFLICT)
}

/// The folder does not answer (`folder_wait`): the page says so, and that macOS may be asking.
pub(super) fn held() -> NavOutcome {
    NavOutcome::failure("held", StatusCode::CONFLICT)
}

/// `work` in the pane's folder, or why not.
fn at_folder(state: &WebTerminalState, request: &Value, wait: Duration, work: impl FnOnce(&Path) -> NavOutcome + Send + 'static) -> NavOutcome {
    match local_dir(state, request) {
        Ok(dir) => within(&dir.clone(), wait, move || work(&dir)).unwrap_or_else(|_| held()),
        Err(e) => e,
    }
}

/// The folder `path` is in, as the place its reading waits at.
fn folder_of(path: &Path) -> PathBuf {
    path.parent().unwrap_or(path).to_path_buf()
}

pub(super) fn bad(what: &'static str) -> NavOutcome {
    NavOutcome::failure(what, StatusCode::BAD_REQUEST)
}

fn live_block(sessions: &[SessionSnapshot], page: &str) -> Option<BlockSnapshot> {
    sessions
        .iter()
        .flat_map(|s| s.windows.iter())
        .flat_map(|w| w.blocks.iter())
        .find(|b| same_page_id(&b.block_id, page) && b.exited.is_none())
        .cloned()
}

pub(super) fn pane_block(state: &WebTerminalState, request: &Value) -> Result<BlockSnapshot, NavOutcome> {
    live_block(&state.bridge.list_sessions(), field(request, "pane")).ok_or_else(gone)
}

/// The pane, one of this machine's (not a remote host's).
fn local_block(state: &WebTerminalState, request: &Value) -> Result<BlockSnapshot, NavOutcome> {
    let block = pane_block(state, request)?;
    if remote::is_remote_id(&block.block_id) {
        return Err(NavOutcome::failure("remote", StatusCode::CONFLICT));
    }
    Ok(block)
}

/// The pane's folder on this machine (not a remote host's).
fn local_dir(state: &WebTerminalState, request: &Value) -> Result<PathBuf, NavOutcome> {
    let block = local_block(state, request)?;
    let dir = PathBuf::from(&block.cwd);
    if block.cwd.is_empty() || !dir.is_dir() {
        return Err(NavOutcome::failure("cwd", StatusCode::CONFLICT));
    }
    Ok(dir)
}

pub(crate) fn agent_id(block: &BlockSnapshot) -> String {
    let agent = block.agent.as_deref().unwrap_or("").to_ascii_lowercase();
    let program = block.program_name.to_ascii_lowercase();
    let known = ["claude", "codex", "traex", "agy", "cursor", "grok", "gemini"];
    for id in known {
        if agent.contains(id) || program.contains(id) {
            return id.to_string();
        }
    }
    if agent.contains("trae") || program.contains("trae") {
        return "traex".into();
    }
    if agent.contains("antigravity") {
        return "agy".into();
    }
    agent
}

// MARK: - Launch

fn launch(state: &WebTerminalState, request: &Value) -> NavOutcome {
    let agent = field(request, "agent");
    let prompt = field(request, "prompt").trim();
    if agent.is_empty() || prompt.is_empty() {
        return bad("request");
    }
    if prompt.chars().count() > PROMPT_MAX {
        return NavOutcome::failure("size", StatusCode::PAYLOAD_TOO_LARGE);
    }
    let sessions = state.bridge.list_sessions();
    let replace = field(request, "replace");
    let replaced = (!replace.is_empty()).then(|| live_block(&sessions, replace));
    if let Some(None) = replaced {
        return gone();
    }
    let replaced = replaced.flatten();
    let session = field(request, "session");
    let host = field(request, "host");
    // Where it starts, and on which machine: a remote host's sessions and blocks carry its id.
    let (place, on) = if let Some(block) = &replaced {
        (json!({ "kind": "split", "block_id": block.block_id, "direction": "right" }), block.block_id.clone())
    } else if !session.is_empty() {
        let Some(target) = sessions.iter().find(|s| same_page_id(&s.session_id, session)) else { return gone() };
        (json!({ "kind": "new_window", "session_id": target.session_id }), target.session_id.clone())
    } else if !host.is_empty() && host != "local" {
        return launch_on_host(state, host, agent, prompt);
    } else {
        (json!("new_session"), String::new())
    };
    let remote = remote::is_remote_id(&on);
    let id = if remote {
        match state.bridge.remote_host_action("agent", &json!({ "id": on, "launch": agent })) {
            Ok(known) => known.get("id").and_then(Value::as_str).unwrap_or(agent).to_string(),
            Err(err) => return super::more::refusal(&err).unwrap_or_else(|| NavOutcome::failure("agent", StatusCode::CONFLICT)),
        }
    } else {
        match state.agent_launcher(agent) {
            Some(launcher) => launcher.id,
            None => return NavOutcome::failure("agent", StatusCode::CONFLICT),
        }
    };
    let cwd = field(request, "cwd").trim();
    let cwd = if cwd.is_empty() { replaced.as_ref().map(|b| b.cwd.clone()).unwrap_or_default() } else { cwd.to_string() };
    if !remote && !cwd.is_empty() && !cwd.starts_with('~') && !Path::new(&cwd).is_dir() {
        return NavOutcome::failure("cwd", StatusCode::CONFLICT);
    }
    let params = launch_params(&id, place, prompt, &cwd, request);
    let launched = match state.bridge.launch_agent(&params) {
        Ok(launched) => launched,
        Err(err) => return super::more::refusal(&err).unwrap_or_else(|| NavOutcome::failure("create", StatusCode::CONFLICT)),
    };
    let Some(block) = launched.get("block_id").and_then(Value::as_str).map(String::from) else {
        return NavOutcome::failure("create", StatusCode::CONFLICT);
    };
    // The handoff's old agent goes: the tab keeps the new one in its place.
    if let Some(old) = &replaced {
        let _ = state.bridge.close_block(&old.block_id);
    }
    NavOutcome::with(json!({ "pane": super::page_id(&block) }))
}

/// A new session on a remote host with `agent` (the host's `new_session`, as the page's New
/// Session on Host starts one), then its first prompt typed once the agent shows its input.
fn launch_on_host(state: &WebTerminalState, host: &str, agent: &str, prompt: &str) -> NavOutcome {
    let opened = match state.bridge.remote_host_action("new_session", &json!({ "host": host, "launch": agent, "trust_folder": true })) {
        Ok(answer) => answer,
        Err(err) => return super::more::refusal(&err).unwrap_or_else(|| NavOutcome::failure("create", StatusCode::CONFLICT)),
    };
    let Some(block_id) = opened.get("open").and_then(Value::as_str).map(String::from) else {
        return NavOutcome::failure("create", StatusCode::CONFLICT);
    };
    let bridge = state.bridge.clone();
    let text = prompt.to_string();
    let block = block_id.clone();
    std::thread::spawn(move || {
        let started = Instant::now();
        while started.elapsed() < Duration::from_secs(45) {
            std::thread::sleep(Duration::from_millis(400));
            let (full, typed) = shown_rows(bridge.capture_vt(&block), || bridge.capture_viewport(&block, false).unwrap_or_default());
            if input_text(&within_box(&full, &typed)).is_some_and(|t| t.is_empty()) {
                let timing = crate::agent_input::SubmitTiming::for_text(&text);
                let _ = crate::agent_input::type_and_submit(bridge.as_ref(), &block, &text, &timing);
                return;
            }
        }
    });
    NavOutcome::with(json!({ "pane": super::page_id(&block_id) }))
}

/// `agent.launch`'s parameters (`DeckAgentLaunch.launchParams`), without a permission mode.
fn launch_params(agent: &str, place: Value, prompt: &str, cwd: &str, request: &Value) -> Value {
    let mut params = json!({ "agent": agent, "target": place, "focus": false, "prompt": prompt, "trust_folder": true });
    if !cwd.is_empty() {
        params["cwd"] = json!(cwd);
    }
    // `speed`: Codex's service tier (the picker's Fast), `agent.launch` puts it on the command line.
    for (key, name) in [("model", "model"), ("effort", "effort"), ("speed", "speed"), ("label", "label"), ("sessionLabel", "session_label")] {
        let value = field(request, key).trim();
        if !value.is_empty() && value.chars().count() <= 128 {
            params[name] = json!(value);
        }
    }
    if matches!(agent, "codex" | "traex") {
        params["skip_update_check"] = json!(true);
    }
    params
}

// MARK: - Info

fn info(state: &WebTerminalState, request: &Value) -> NavOutcome {
    let block = match pane_block(state, request) {
        Ok(b) => b,
        Err(e) => return e,
    };
    let agent = agent_id(&block);
    let mut out = json!({ "agent": agent });
    let transcript = state.bridge.block_transcript(&block.block_id).unwrap_or(Value::Null);
    let log = transcript.get("source_path").and_then(Value::as_str).map(PathBuf::from);
    let local = !remote::is_remote_id(&block.block_id);
    if let Some(log) = log.filter(|_| local) {
        if agent == "agy" {
            let status = agy_status(state, &block, Some(&log));
            if let Some(model) = &status.model {
                out["model"] = json!(model);
            }
            if let Some(effort) = &status.effort {
                out["effort"] = json!(effort);
            }
            if let Some(context) = status.context_json() {
                out["context"] = context;
            }
        }
        let tail = if agent == "agy" { String::new() } else { read_tail(&log, 512 * 1024) };
        let usage = match agent.as_str() {
            "claude" => claude_usage(&tail),
            "agy" => None,
            _ => codex_usage(&tail),
        };
        if let Some(u) = usage {
            if let Some(model) = u.model {
                out["model"] = json!(model);
            }
            if let Some(effort) = u.effort {
                out["effort"] = json!(effort);
            }
            if u.used > 0 {
                out["context"] = json!({ "used": u.used, "window": u.window });
            }
        }
    }
    if agent == "claude" {
        let screen = state.bridge.capture_viewport(&block.block_id, false).unwrap_or_default();
        out["permission"] = json!(permission_mode(&screen));
    }
    let dir = Path::new(&block.cwd).to_path_buf();
    let found = if local && dir.is_dir() {
        let agent = agent.clone();
        within(&dir.clone(), READ_WAIT, move || folder_info(&agent, &dir)).ok()
    } else {
        None
    };
    match found {
        Some(Value::Object(found)) => out.as_object_mut().expect("an object").extend(found),
        // Its own commands, and the user's for an agent of this computer.
        _ => out["commands"] = json!(commands(&agent, Path::new("/nonexistent"), local.then(home).flatten().as_deref())),
    }
    NavOutcome::with(out)
}

/// What `deckInfo` reads in the pane's folder: `branch`, `added`, `removed`, `changed`, `commands`.
fn folder_info(agent: &str, dir: &Path) -> Value {
    let mut out = json!({});
    if let Some(branch) = git(dir, &["rev-parse", "--abbrev-ref", "HEAD"]).map(|b| b.trim().to_string()).filter(|b| !b.is_empty()) {
        out["branch"] = json!(branch);
        let (added, removed) = numstat_totals(&git(dir, &["diff", "--numstat", "HEAD"]).unwrap_or_default());
        out["added"] = json!(added);
        out["removed"] = json!(removed);
        let changed: Vec<String> = porcelain(&git(dir, &["status", "--porcelain", "-uall"]).unwrap_or_default()).into_iter().map(|(_, p)| p).collect();
        out["changed"] = json!(changed);
    }
    out["commands"] = json!(commands(agent, dir, home().as_deref()));
    out
}

pub(super) fn home() -> Option<PathBuf> {
    std::env::var_os("HOME").map(PathBuf::from)
}

pub(super) fn read_tail(path: &Path, max: u64) -> String {
    use std::io::{Read, Seek, SeekFrom};
    let Ok(mut f) = std::fs::File::open(path) else { return String::new() };
    let len = f.metadata().map(|m| m.len()).unwrap_or(0);
    let _ = f.seek(SeekFrom::Start(len.saturating_sub(max)));
    let mut buf = Vec::new();
    let _ = f.take(max).read_to_end(&mut buf);
    let text = String::from_utf8_lossy(&buf).into_owned();
    // The first line may be cut.
    if len > max {
        text.split_once('\n').map(|(_, rest)| rest.to_string()).unwrap_or_default()
    } else {
        text
    }
}

#[derive(Debug, PartialEq)]
struct Usage {
    model: Option<String>,
    effort: Option<String>,
    used: u64,
    window: u64,
}

/// Claude Code's context (`DeckLocalTrackAReader.contextUsage`): the newest assistant record of
/// the main thread with `usage`, input and cache and output summed; its window 1M for a `[1m]`
/// model, a model from Opus / Sonnet / Fable 5 on, or usage past 200K, else 200K.
fn claude_usage(log: &str) -> Option<Usage> {
    for line in log.lines().rev() {
        let Ok(rec) = serde_json::from_str::<Value>(line) else { continue };
        if rec.get("type").and_then(Value::as_str) != Some("assistant") || rec.get("isSidechain").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        let Some(usage) = rec.pointer("/message/usage") else { continue };
        let n = |k: &str| usage.get(k).and_then(Value::as_u64).unwrap_or(0);
        let used = n("input_tokens") + n("cache_creation_input_tokens") + n("cache_read_input_tokens") + n("output_tokens");
        let model = rec.pointer("/message/model").and_then(Value::as_str).map(String::from).filter(|m| !m.starts_with('<'));
        let window = crate::bridge::card_footer::claude_context_window(model.as_deref(), used as i64) as u64;
        return Some(Usage { model, effort: None, used, window });
    }
    None
}


/// Codex / TRAE rollouts: the last `token_count` (`last_token_usage.total_tokens` of
/// `model_context_window`) and the last `turn_context`'s model and effort.
fn codex_usage(log: &str) -> Option<Usage> {
    let (mut model, mut effort, mut used, mut window) = (None, None, 0u64, 0u64);
    for line in log.lines().rev() {
        let Ok(rec) = serde_json::from_str::<Value>(line) else { continue };
        let payload = rec.get("payload").unwrap_or(&Value::Null);
        let kind = rec.get("type").and_then(Value::as_str).unwrap_or("");
        if used == 0 && payload.get("type").and_then(Value::as_str) == Some("token_count") {
            if let Some(info) = payload.get("info").filter(|i| !i.is_null()) {
                used = info.pointer("/last_token_usage/total_tokens").and_then(Value::as_u64).unwrap_or(0);
                window = info.get("model_context_window").and_then(Value::as_u64).unwrap_or(0);
            }
        }
        if model.is_none() && kind == "turn_context" {
            model = payload.get("model").and_then(Value::as_str).map(String::from);
            effort = payload.get("effort").and_then(Value::as_str).map(String::from);
        }
        if used > 0 && model.is_some() {
            break;
        }
    }
    (model.is_some() || used > 0).then_some(Usage { model, effort, used, window })
}

/// What the agy in `block` runs (`agent_status`): its status line report, else its transcript
/// (`log`, found from its process when None).
pub(super) fn agy_status(state: &WebTerminalState, block: &BlockSnapshot, log: Option<&Path>) -> crate::agent_status::AgyStatus {
    let dir = state.feishu_service().and_then(|f| f.statusline_dir());
    let found;
    let log = match log {
        Some(log) => Some(log),
        None => {
            found = crate::agent_status::agy_log(block);
            found.as_deref()
        }
    };
    let now_ms = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0);
    crate::agent_status::agy_status(dir.as_deref(), block, log, now_ms)
}

/// Claude Code's permission mode from its status line (`DeckPermissionModes.detect`); None when
/// it shows no mode (Deck's 模式未知).
fn permission_mode(screen: &str) -> Option<&'static str> {
    let lines: Vec<&str> = screen.lines().collect();
    let tail = lines[lines.len().saturating_sub(8)..].join("\n").to_lowercase();
    [("bypass permissions on", "bypass"), ("auto mode on", "auto"), ("accept edits on", "acceptEdits"), ("plan mode on", "plan"), ("manual mode on", "default")]
        .into_iter()
        .find(|(marker, _)| tail.contains(marker))
        .map(|(_, mode)| mode)
}

fn git(dir: &Path, args: &[&str]) -> Option<String> {
    let out = Command::new("git").arg("-C").arg(dir).args(args).env("GIT_OPTIONAL_LOCKS", "0").output().ok()?;
    out.status.success().then(|| String::from_utf8_lossy(&out.stdout).into_owned())
}

fn numstat_totals(numstat: &str) -> (u64, u64) {
    numstat.lines().fold((0, 0), |(a, r), line| {
        let mut parts = line.split('\t');
        let add = parts.next().and_then(|v| v.parse::<u64>().ok()).unwrap_or(0);
        let del = parts.next().and_then(|v| v.parse::<u64>().ok()).unwrap_or(0);
        (a + add, r + del)
    })
}

/// `git status --porcelain` as (status letter, path): M, A, D, R, U (untracked).
fn porcelain(text: &str) -> Vec<(String, String)> {
    text.lines()
        .filter(|l| l.len() > 3)
        .map(|l| {
            let code = &l[..2];
            let path = l[3..].rsplit(" -> ").next().unwrap_or("").trim_matches('"').to_string();
            let status = if code == "??" {
                "U"
            } else if code.contains('D') {
                "D"
            } else if code.contains('A') {
                "A"
            } else if code.contains('R') {
                "R"
            } else {
                "M"
            };
            (status.to_string(), path)
        })
        .collect()
}

/// The `/` commands (`DeckComposerCommands`): the agent's built-ins, then Claude Code's custom
/// commands and skills, the project's before the user's.
fn commands(agent: &str, project: &Path, home: Option<&Path>) -> Vec<Value> {
    let builtin: &[(&str, &str, &str)] = match agent {
        "claude" => &[
            ("compact", "压缩上下文：总结目前的对话，腾出上下文空间", "<可选：总结要求>"),
            ("clear", "清空上下文，开始新会话（旧会话可在 /resume 找回）", ""),
            ("init", "分析代码库，生成或更新 CLAUDE.md", ""),
            ("add-dir", "把另一个目录加入本次会话的工作目录", "<路径>"),
            ("btw", "顺便问一句：Claude 工作时也能马上回答，不打断它，也不进入对话记录", "<问题>"),
        ],
        "codex" => &[
            ("compact", "压缩上下文：总结对话，避免撑满上下文", ""),
            ("review", "审查当前改动，找出问题", ""),
            ("init", "生成 AGENTS.md，写入给 Codex 的项目说明", ""),
            ("new", "在当前会话里开始新对话", ""),
            ("btw", "顺便问一句：Codex 工作时也能马上回答，不打断它，也不进入对话记录", "<问题>"),
        ],
        "traex" => &[
            ("compact", "压缩上下文：总结对话，避免撑满上下文", ""),
            ("init", "生成 AGENTS.md，写入项目说明", ""),
            ("btw", "顺便问一句：TRAE 工作时也能马上回答，不打断它，也不进入对话记录", "<问题>"),
        ],
        "cursor" => &[
            ("summarize", "压缩上下文（同 /compact）：总结目前的对话，腾出上下文空间", ""),
            ("clear", "开始新会话", ""),
            ("plan", "用计划模式处理任务：先出方案，不直接改代码", "<任务>"),
            ("ask", "切换问答模式：只读，不改文件也不运行命令", ""),
            ("debug", "切换调试模式，或用调试模式处理一项任务", "<可选：任务>"),
            ("goal", "设定持续目标：空闲时也继续推进，直到完成", "<目标>"),
            ("commit", "让 agent 暂存并提交当前改动（不推送）", ""),
            ("add-dir", "把另一个目录加入本次会话的工作区", "<路径>"),
            ("btw", "顺便问一句：Cursor 工作时也能马上回答，不打断它，也不进入对话记录", "<问题>"),
        ],
        "agy" => &[
            ("compact", "压缩上下文：总结对话，腾出上下文空间", ""),
            ("clear", "清空对话，开始新会话", ""),
            ("btw", "顺便问一句：Antigravity 工作时也能马上回答，不打断它，也不进入对话记录", "<问题>"),
        ],
        _ => &[],
    };
    let mut out: Vec<Value> = builtin
        .iter()
        .map(|(name, description, hint)| json!({ "name": name, "description": description, "hint": hint, "args": !hint.is_empty(), "source": "builtin" }))
        .collect();
    if agent == "claude" {
        let mut seen: std::collections::HashSet<String> = builtin.iter().map(|b| b.0.to_string()).collect();
        let roots = [(project.join(".claude"), "project"), (home.map(|h| h.join(".claude")).unwrap_or_default(), "user")];
        for (root, source) in roots {
            if root.as_os_str().is_empty() {
                continue;
            }
            for (name, description, hint) in custom_commands(&root.join("commands")).into_iter().chain(skills(&root.join("skills"))) {
                if seen.insert(name.clone()) {
                    out.push(json!({ "name": name, "description": description, "hint": hint, "args": !hint.is_empty(), "source": source }));
                }
            }
        }
    }
    out
}

/// `.claude/commands/**/*.md`: `a/b.md` is `/a:b`; its description and argument hint from the
/// front matter, else the first line.
fn custom_commands(dir: &Path) -> Vec<(String, String, String)> {
    let mut out = Vec::new();
    let mut stack = vec![(dir.to_path_buf(), String::new())];
    while let Some((at, prefix)) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&at) else { continue };
        for entry in entries.flatten().take(500) {
            let path = entry.path();
            let name = entry.file_name().to_string_lossy().into_owned();
            if path.is_dir() {
                if prefix.matches(':').count() < 3 {
                    stack.push((path, format!("{prefix}{name}:")));
                }
            } else if let Some(stem) = name.strip_suffix(".md") {
                let text = std::fs::read_to_string(&path).unwrap_or_default();
                let (description, hint) = front_matter(&text);
                out.push((format!("{prefix}{stem}"), description, hint));
            }
        }
    }
    out.sort();
    out
}

/// `.claude/skills/<name>/SKILL.md`.
fn skills(dir: &Path) -> Vec<(String, String, String)> {
    let Ok(entries) = std::fs::read_dir(dir) else { return Vec::new() };
    let mut out: Vec<(String, String, String)> = entries
        .flatten()
        .take(500)
        .filter_map(|e| {
            let text = std::fs::read_to_string(e.path().join("SKILL.md")).ok()?;
            let (description, hint) = front_matter(&text);
            Some((e.file_name().to_string_lossy().into_owned(), description, hint))
        })
        .collect();
    out.sort();
    out
}

fn front_matter(text: &str) -> (String, String) {
    let (mut description, mut hint) = (String::new(), String::new());
    let mut lines = text.lines();
    if text.starts_with("---") {
        lines.next();
        for line in lines.by_ref() {
            if line.trim() == "---" {
                break;
            }
            if let Some(v) = line.strip_prefix("description:") {
                description = v.trim().trim_matches('"').to_string();
            } else if let Some(v) = line.strip_prefix("argument-hint:") {
                hint = v.trim().trim_matches('"').to_string();
            }
        }
    }
    if description.is_empty() {
        description = lines.map(str::trim).find(|l| !l.is_empty()).unwrap_or("").trim_start_matches('#').trim().to_string();
    }
    (description.chars().take(160).collect(), hint.chars().take(60).collect())
}

// MARK: - Catalog

fn catalog(state: &WebTerminalState, request: &Value) -> NavOutcome {
    let host = field(request, "host");
    // The model picker's refresh asks the CLIs again (`agent.catalog {refresh}`).
    let refresh = request.get("refresh").and_then(Value::as_bool) == Some(true);
    let mut params = json!({ "agents": super::agents::LAUNCHABLE_AGENTS, "models": true, "refresh": refresh });
    // `pane`: a Codex conversation's own provider's models, not the configured one's.
    if let Some(Ok(block)) = request.get("pane").map(|_| pane_block(state, request)) {
        params["block_id"] = json!(block.block_id);
    }
    let read = if host.is_empty() || host == "local" {
        state.bridge.agent_catalog(&params)
    } else {
        params["host"] = json!(host);
        state.bridge.remote_host_action("catalog", &params)
    };
    match read {
        Ok(catalog) => NavOutcome::with(json!({ "agents": catalog_agents(&catalog) })),
        Err(err) => super::more::refusal(&err).unwrap_or_else(|| NavOutcome::failure("catalog", StatusCode::CONFLICT)),
    }
}

/// The installed agents in `agent.catalog`'s order of launchable ids, each with its models.
fn catalog_agents(catalog: &Value) -> Vec<Value> {
    let launchers = super::agents::launchers_from_catalog(catalog);
    let entries = catalog.get("agents").and_then(Value::as_array).cloned().unwrap_or_default();
    launchers
        .into_iter()
        .map(|a| {
            let entry = entries.iter().find(|e| e.get("id").and_then(Value::as_str) == Some(a.id.as_str()));
            let models: Vec<Value> = entry
                .and_then(|e| e.get("models"))
                .and_then(Value::as_array)
                .map(|models| {
                    models
                        .iter()
                        .filter_map(|m| {
                            let id = m.get("id").and_then(Value::as_str)?;
                            Some(json!({
                                "id": id,
                                "label": m.get("label").or_else(|| m.get("display_name")).and_then(Value::as_str).unwrap_or(id),
                                "efforts": m.get("efforts").cloned().unwrap_or(json!([])),
                                "default_effort": m.get("default_effort").cloned().unwrap_or(Value::Null),
                                "is_default": m.get("is_default").and_then(Value::as_bool).unwrap_or(false),
                                "context_window": m.get("context_window").cloned().unwrap_or(Value::Null),
                                // Codex's service tiers (Fast), for the picker's speed control.
                                "speeds": m.get("speeds").filter(|v| v.is_array()).cloned().unwrap_or(json!([])),
                                "default_speed": m.get("default_speed").filter(|v| v.is_string()).cloned().unwrap_or(Value::Null),
                            }))
                        })
                        .collect()
                })
                .unwrap_or_default();
            json!({ "id": a.id, "title": a.title, "models": models })
        })
        .collect()
}

// MARK: - Typing into the agent

pub(super) fn write(state: &WebTerminalState, block: &BlockSnapshot, data: &[u8]) -> Result<(), NavOutcome> {
    state.bridge.write_block(&block.block_id, data).map_err(|err| super::more::refusal(&err).unwrap_or_else(gone))
}

/// `text` typed into the agent, then one Enter once the terminal shows it and is still
/// (`agent_input::type_and_submit`): a command (`/model …`) or a prompt the agent must submit.
pub(super) fn submit(state: &WebTerminalState, block: &BlockSnapshot, text: &str) -> Result<(), NavOutcome> {
    crate::agent_input::type_and_submit(state.bridge.as_ref(), &block.block_id, text, &crate::agent_input::SubmitTiming::for_text(text))
        .map(|_| ())
        .map_err(|err| super::more::refusal(&err).unwrap_or_else(gone))
}

pub(super) fn screen(state: &WebTerminalState, block: &BlockSnapshot) -> String {
    state.bridge.capture_viewport(&block.block_id, false).unwrap_or_default()
}

/// Waits until `ok` holds for the screen, polling every 100 ms for up to `max`.
pub(super) fn wait_screen(state: &WebTerminalState, block: &BlockSnapshot, max: Duration, mut ok: impl FnMut(&str) -> bool) -> bool {
    let started = Instant::now();
    loop {
        if ok(&screen(state, block)) {
            return true;
        }
        if started.elapsed() >= max {
            return false;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

/// The text in the agent's input box: Claude Code's `>` / `❯` row between its rules, Codex's `›`.
pub(super) fn input_text(screen: &str) -> Option<String> {
    let lines: Vec<&str> = screen.lines().collect();
    let tail = &lines[lines.len().saturating_sub(20)..];
    let start = tail.iter().rposition(|l| opens_box(l))?;
    let ends = |line: &str| line.trim_start().starts_with(['─', '╰']);
    // A blank row inside a closed box is a blank line of the text.
    let closed = tail[start + 1..].iter().any(|l| ends(l));
    let mut text = Vec::new();
    for (i, line) in tail[start..].iter().enumerate() {
        let t = line.trim().trim_matches('│').trim();
        if i > 0 && ((t.is_empty() && !closed) || ends(line)) {
            break;
        }
        let t = if i == 0 { t.trim_start_matches(['>', '❯', '›']).trim() } else { t };
        text.push(t.to_string());
    }
    Some(text.join("\n").trim().to_string())
}

/// A row that opens the agent's input box: `>` / `❯` (Claude Code) or `›` (Codex) at its start.
fn opens_box(line: &str) -> bool {
    let t = line.trim_start().trim_start_matches('│').trim_start();
    t.starts_with('>') || t.starts_with('❯') || t.starts_with('›')
}

/// The text in Claude Code's input box on a screen as `capture_vt` gives it: the rows between the
/// last two rules, without its suggestion. A long text scrolls in the box: `❯` is off it then and
/// the upper rule says how much ("─── ↑ 45 more ───"). None when no box shows (a dialog).
pub(crate) fn claude_box_text(vt: &str) -> Option<String> {
    claude_box(vt).map(|shown| shown.text)
}

pub(crate) struct ClaudeBox {
    pub text: String,
    /// Rows of the text are scrolled out above it.
    pub scrolled: bool,
    /// Nothing shows in it, not even a hint of Claude Code's own.
    pub blank: bool,
    /// The screen's rows between its rules.
    pub rows: std::ops::Range<usize>,
}

pub(crate) fn claude_box(vt: &str) -> Option<ClaudeBox> {
    let (full, typed) = vt_rows(vt);
    let rows: Vec<&str> = full.lines().collect();
    let rule = |row: &str, least: usize| row.chars().take_while(|c| *c == '─').count() >= least;
    let bottom = rows.iter().rposition(|r| rule(r, 10))?;
    let top = rows[..bottom].iter().rposition(|r| rule(r, 3))?;
    if !(rows.get(top + 1)?.trim_start().starts_with('❯') || rows[top].contains('↑')) {
        return None;
    }
    let inside: Vec<&str> = typed.lines().skip(top + 1).take(bottom - top - 1).collect();
    let text = |rows: &[&str]| rows.join("\n").trim_start().trim_start_matches('❯').trim().to_string();
    let (blank, scrolled) = (text(&rows[top + 1..bottom]).is_empty(), rows[top].contains('↑'));
    Some(ClaudeBox { text: text(&inside), scrolled, blank, rows: top + 1..bottom })
}

/// Whether a terminal draws `c` two columns wide (`DeckVTScreen.width`).
fn wide(c: char) -> bool {
    matches!(c as u32, 0x1100..=0x115F | 0x2E80..=0x303E | 0x3041..=0x33FF | 0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xA000..=0xA4CF
        | 0xAC00..=0xD7A3 | 0xF900..=0xFAFF | 0xFE30..=0xFE4F | 0xFF00..=0xFF60 | 0xFFE0..=0xFFE6 | 0x1F300..=0x1F64F
        | 0x1F900..=0x1F9FF | 0x20000..=0x3FFFD)
}

/// `typed` with the rows of the agent's input box cut to the box's own width: the length of the
/// rule above it. Codex beside its side view draws the box in the left part of the screen (the
/// rule and the box end at a `│`), and the box's rows hold the view's text after it.
pub(super) fn within_box(full: &str, typed: &str) -> String {
    let rows: Vec<&str> = full.lines().collect();
    let from = rows.len().saturating_sub(20);
    let Some(at) = rows[from..].iter().rposition(|l| opens_box(l)).map(|i| i + from).filter(|at| *at > 0) else {
        return typed.to_string();
    };
    let width = rows[at - 1].chars().take_while(|c| *c == '─').count();
    if width < 10 {
        return typed.to_string();
    }
    let cut = |line: &str| {
        let mut columns = 0;
        line.chars().take_while(|c| { columns += if wide(*c) { 2 } else { 1 }; columns <= width }).collect::<String>()
    };
    typed.lines().enumerate().map(|(i, l)| if i >= at { cut(l) } else { l.to_string() }).collect::<Vec<_>>().join("\n")
}

/// The screen's rows as `full` (everything on it) and `typed` (what the agents draw faint left
/// blank), from the VT text the server formats a screen as (`capture_vt`, `block.format` `vt`).
///
/// The agents draw their placeholder ("Ask Codex to do anything", "Try …", "Plan, search, build
/// anything") and their suggestions faint and what was typed plain; plain text cannot tell the
/// two apart, and a placeholder read as input is never emptied (Deck: `DeckTerminalInputBox`).
/// A faint run that holds a paste or image token ("[Pasted text #1 +30 lines]", "[Image #1]",
/// faint in Cursor CLI) is input and stays.
///
/// Newer Claude Code draws its suggestion in a plain grey instead (2.1.354 in its light theme);
/// as in Deck, grey text after the cursor in a `❯` / `›` box is not typed either, nor in
/// Antigravity's `>` box: read as input, it could not be emptied, and every message from the page
/// was refused (2026-12-23).
///
/// Only what that format uses is read: SGR, cursor forward, its row breaks and the closing cursor
/// position (counted from the first row: `capture_vt` gives the screen without its scrollback).
pub(crate) fn vt_rows(vt: &str) -> (String, String) {
    let mut rows: Vec<Vec<(char, bool, bool)>> = vec![Vec::new()];
    let (mut faint, mut grey) = (false, false);
    let mut cursor: Option<(usize, usize)> = None;
    let chars: Vec<char> = vt.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        match c {
            '\u{1b}' => {
                match chars.get(i + 1) {
                    Some('[') => {
                        let mut j = i + 2;
                        while j < chars.len() && !('\u{40}'..='\u{7e}').contains(&chars[j]) {
                            j += 1;
                        }
                        let Some(&last) = chars.get(j) else { break };
                        let params: String = chars[i + 2..j].iter().collect();
                        let private = params.starts_with(['?', '<', '=', '>']);
                        if !private && last == 'm' {
                            // A colour's own numbers (38;5;n, 38;2;r;g;b) are not attributes.
                            let numbers: Vec<Option<u32>> = params.split(';').map(|n| n.parse().ok()).collect();
                            let mut k = 0;
                            while k < numbers.len().max(1) {
                                match numbers.get(k).copied().flatten().unwrap_or(if params.is_empty() { 0 } else { u32::MAX }) {
                                    0 => (faint, grey) = (false, false),
                                    22 => faint = false,
                                    2 => faint = true,
                                    90 => grey = true,
                                    30..=37 | 39 | 91..=97 => grey = false,
                                    p @ (38 | 48 | 58) => {
                                        let at = |n: usize| numbers.get(k + n).copied().flatten();
                                        let (mode, color) = (at(1), (at(2), at(3), at(4)));
                                        if p == 38 {
                                            grey = match (mode, color) {
                                                (Some(5), (Some(n), ..)) => matches!(n, 8 | 59 | 102 | 145 | 240..=249),
                                                (Some(2), (Some(r), Some(g), Some(b))) => mid_grey(r, g, b),
                                                _ => grey,
                                            };
                                        }
                                        k += match mode {
                                            Some(5) => 2,
                                            Some(2) => 4,
                                            _ => 0,
                                        };
                                    }
                                    _ => {}
                                }
                                k += 1;
                            }
                        } else if !private && last == 'C' {
                            let n = params.parse::<usize>().unwrap_or(1).clamp(1, 1000);
                            let row = rows.last_mut().expect("a row");
                            row.extend(std::iter::repeat((' ', false, false)).take(n));
                        } else if !private && last == 'H' {
                            let mut at = params.split(';').map(|n| n.parse::<usize>().unwrap_or(1).max(1) - 1);
                            cursor = Some((at.next().unwrap_or(0), at.next().unwrap_or(0)));
                        }
                        i = j + 1;
                    }
                    Some(']') => {
                        // OSC: up to BEL or ST.
                        let mut j = i + 2;
                        while j < chars.len() && chars[j] != '\u{7}' && !(chars[j] == '\u{1b}' && chars.get(j + 1) == Some(&'\\')) {
                            j += 1;
                        }
                        i = if chars.get(j) == Some(&'\u{7}') { j + 1 } else { j + 2 };
                    }
                    Some('(' | ')' | '*' | '+') => i += 3,
                    _ => i += 2,
                }
            }
            '\n' => {
                rows.push(Vec::new());
                i += 1;
            }
            c if c.is_control() => i += 1,
            c => {
                rows.last_mut().expect("a row").push((c, faint, grey));
                i += 1;
            }
        }
    }
    let token = |run: &str| ["[Pasted text ", "[Pasted Content ", "[Image "].iter().any(|t| run.contains(t));
    let opened_by = |marks: &[char]| rows.iter().rposition(|row| row.iter().map(|c| c.0).find(|c| !c.is_whitespace()).is_some_and(|c| marks.contains(&c)));
    let box_row = opened_by(&['❯', '›']).or_else(|| opened_by(&['>']));
    let after = cursor.filter(|(row, _)| box_row.is_some_and(|at| *row >= at));
    let (mut full, mut typed) = (Vec::new(), Vec::new());
    for (index, row) in rows.iter().enumerate() {
        full.push(row.iter().map(|c| c.0).collect::<String>());
        // What the agent draws beside the input: faint, or grey after the cursor.
        let mut column = 0;
        let row: Vec<(char, bool)> = row
            .iter()
            .map(|&(c, faint, grey)| {
                let hint = grey && c != '─' && after.is_some_and(|at| (index, column) >= at);
                column += if wide(c) { 2 } else { 1 };
                (c, faint || hint)
            })
            .collect();
        let mut line = String::new();
        let mut at = 0;
        while at < row.len() {
            let end = (at..row.len()).find(|&n| row[n].1 != row[at].1).unwrap_or(row.len());
            let run: String = row[at..end].iter().map(|(c, _)| *c).collect();
            if row[at].1 && !token(&run) {
                line.extend(std::iter::repeat(' ').take(run.chars().count()));
            } else {
                line.push_str(&run);
            }
            at = end;
        }
        typed.push(line);
    }
    (full.join("\n"), typed.join("\n"))
}

/// A grey between text colour and near black or white: the agents' hints (`DeckVTScreen.isGrey`).
fn mid_grey(r: u32, g: u32, b: u32) -> bool {
    r.max(g).max(b) - r.min(g).min(b) <= 12 && (80..=185).contains(&((r + g + b) / 3))
}

/// `vt_rows` of what the server shows of a block; both the plain screen when it gives no VT text
/// (a remote terminal). Without the empty rows under what the agent draws: a new conversation
/// does not fill the window, and an input box is looked for in the last rows.
pub(crate) fn shown_rows(vt: anyhow::Result<Vec<u8>>, plain: impl FnOnce() -> String) -> (String, String) {
    let (full, typed) = match vt {
        Ok(bytes) if !bytes.is_empty() => vt_rows(&String::from_utf8_lossy(&bytes)),
        _ => {
            let plain = plain();
            (plain.clone(), plain)
        }
    };
    let used = full.trim_end().lines().count();
    let cut = |rows: &str| rows.lines().take(used).collect::<Vec<_>>().join("\n");
    (cut(&full), cut(&typed))
}

/// The screen for reading what is typed in the agent's input box (`input_text`): faint text,
/// the agent's placeholder and suggestions, left blank.
pub(super) fn typed_screen(state: &WebTerminalState, block: &BlockSnapshot) -> String {
    let (full, typed) = shown_rows(state.bridge.capture_vt(&block.block_id), || screen(state, block));
    within_box(&full, &typed)
}

/// A block's screen as the server shows it (`vt_rows`' `full`), and the text typed in the agent's
/// input box there (`input_text` of `typed_screen`; None when no input box shows).
pub(crate) fn read_input_box(bridge: &dyn crate::ServerBridge, block_id: &str) -> (String, Option<String>) {
    let (full, typed) = shown_rows(bridge.capture_vt(block_id), || bridge.capture_viewport(block_id, false).unwrap_or_default());
    let typed = input_text(&within_box(&full, &typed));
    (full, typed)
}

/// `wait_screen` on `typed_screen`.
pub(super) fn wait_typed(state: &WebTerminalState, block: &BlockSnapshot, max: Duration, mut ok: impl FnMut(&str) -> bool) -> bool {
    let started = Instant::now();
    loop {
        if ok(&typed_screen(state, block)) {
            return true;
        }
        if started.elapsed() >= max {
            return false;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

fn settings(state: &WebTerminalState, request: &Value) -> NavOutcome {
    let block = match pane_block(state, request) {
        Ok(b) => b,
        Err(e) => return e,
    };
    let agent = agent_id(&block);
    if let Some(mode) = request.get("permission").and_then(Value::as_str) {
        if agent != "claude" {
            return NavOutcome::failure("unsupported", StatusCode::CONFLICT);
        }
        return switch_permission(state, &block, mode);
    }
    let model = field(request, "model").trim();
    let effort = field(request, "effort").trim();
    let valid = |v: &str| v.len() <= 80 && v.chars().all(|c| c.is_ascii_alphanumeric() || "-_.[]:/".contains(c));
    if (model.is_empty() && effort.is_empty()) || !valid(model) || !valid(effort) {
        return bad("request");
    }
    if !matches!(agent.as_str(), "claude" | "codex" | "traex" | "agy") {
        return NavOutcome::failure("unsupported", StatusCode::CONFLICT);
    }
    // Only an agent that takes input now, with an empty input, takes a typed command.
    let into_turn = request.get("intoTurn").and_then(Value::as_bool) == Some(true);
    if !takes_typed_settings(block.activity.as_ref(), &agent, model, effort, into_turn)
        || input_text(&typed_screen(state, &block)).is_some_and(|t| !t.is_empty())
    {
        return NavOutcome::failure("busy", StatusCode::CONFLICT);
    }
    let lines = setting_lines(&agent, model, effort);
    for (i, line) in lines.iter().enumerate() {
        // Enter once the command shows (Codex and TRAE take a quick one as part of a paste).
        if let Err(e) = submit(state, &block, line) {
            return e;
        }
        if i + 1 < lines.len() {
            wait_typed(state, &block, Duration::from_secs(4), |s| input_text(s).is_some_and(|t| t.is_empty()));
        }
    }
    NavOutcome::with(json!({ "typed": lines }))
}

/// Whether the agent takes `/model` and `/effort` typed now (`DeckStore+ModelSwitch`):
/// - not in a turn, or in one that is only background work (`working.sub` `background_only`:
///   Claude Code's own turn is over and its subagents or shells run; its input box takes a
///   command or a prompt at once, `terminalAgentTakesInput`). Waiting for that work to end held a
///   phone's switch, and the prompt behind it, until the page gave up ("Not sent: switch", user
///   report 2026-12-19);
/// - `into_turn` (the page holds a prompt for this switch): Claude Code's reasoning level alone
///   also goes into its running turn: it sets `/effort` at once mid-turn, with no dialog, and
///   queues the prompt typed after it (`switchGoesIntoTheTurn`). Never a model (`/model` in a turn
///   asks "Switch model?" and the next keys answer it), and never while the agent asks something.
fn takes_typed_settings(
    activity: Option<&fugue_protocol::BlockActivity>,
    agent: &str,
    model: &str,
    effort: &str,
    into_turn: bool,
) -> bool {
    use fugue_protocol::{Phase, WorkingSub};
    let Some(activity) = activity else { return true };
    if activity.phase != Phase::Working {
        return activity.phase != Phase::Blocked;
    }
    if activity.working.as_ref().is_some_and(|w| w.sub == WorkingSub::BackgroundOnly) {
        return true;
    }
    into_turn && agent == "claude" && model.is_empty() && !effort.is_empty()
}

/// Claude Code: `/model <id>` then `/effort <level>`; Codex and TRAE: one `/model <m> --reasoning=<e>`.
/// agy as Claude Code: its `/model <name>` switches (and saves the model as its default), its
/// `/effort <level>` sets the level; no `/model` for "default" (agy has no such model).
fn setting_lines(agent: &str, model: &str, effort: &str) -> Vec<String> {
    if agent == "agy" {
        let model = Some(model).filter(|m| !m.is_empty() && *m != "default").map(|m| format!("/model {m}"));
        return model.into_iter().chain(Some(effort).filter(|e| !e.is_empty()).map(|e| format!("/effort {e}"))).collect();
    }
    if agent == "claude" {
        let mut out = Vec::new();
        if !model.is_empty() {
            out.push(format!("/model {model}"));
        }
        if !effort.is_empty() {
            out.push(format!("/effort {effort}"));
        }
        return out;
    }
    let mut line = format!("/model {}", if model.is_empty() { "default" } else { model });
    if !effort.is_empty() {
        line.push_str(&format!(" --reasoning={effort}"));
    }
    vec![line]
}

const PERMISSION_MODES: &[&str] = &["bypass", "auto", "acceptEdits", "plan", "default"];

fn switch_permission(state: &WebTerminalState, block: &BlockSnapshot, mode: &str) -> NavOutcome {
    if !PERMISSION_MODES.contains(&mode) {
        return bad("request");
    }
    let mut now = permission_mode(&screen(state, block)).unwrap_or("");
    for _ in 0..8 {
        if now == mode {
            return NavOutcome::with(json!({ "permission": now }));
        }
        let before = now;
        if let Err(e) = write(state, block, b"\x1b[Z") {
            return e;
        }
        let started = Instant::now();
        while started.elapsed() < Duration::from_millis(2500) {
            std::thread::sleep(Duration::from_millis(100));
            now = permission_mode(&screen(state, block)).unwrap_or("");
            if now != before {
                break;
            }
        }
    }
    if now == mode {
        NavOutcome::with(json!({ "permission": now }))
    } else {
        NavOutcome { extra: Some(json!({ "permission": now })), ..NavOutcome::failure("mode", StatusCode::CONFLICT) }
    }
}

/// Claude Code holds prompts typed while it works: "Press up to edit queued messages".
pub(crate) fn queue_shown(screen: &str) -> bool {
    // Without its spaces: a narrow window wraps it.
    let flat = crate::agent_input::flat(screen).to_lowercase();
    flat.contains("pressuptoeditqueuedmessages") || flat.contains("entertosendthemnow")
}

/// Send Now and Edit for prompts that wait in the agent's queue (`agent_queue`).
fn queue(state: &WebTerminalState, request: &Value) -> NavOutcome {
    let block = match pane_block(state, request) {
        Ok(b) => b,
        Err(e) => return e,
    };
    let op = field(request, "op");
    if !matches!(op, "sendNow" | "edit") {
        return bad("request");
    }
    match crate::agent_queue::request(state.bridge.as_ref(), &block.block_id, op, field(request, "text")) {
        Ok(done) => NavOutcome::with(done),
        Err(why) => NavOutcome::failure(why, StatusCode::CONFLICT),
    }
}

// MARK: - Answering a question

fn answer(state: &WebTerminalState, request: &Value) -> NavOutcome {
    let block = match pane_block(state, request) {
        Ok(b) => b,
        Err(e) => return e,
    };
    let transcript = state.bridge.block_transcript(&block.block_id).unwrap_or(Value::Null);
    let Some(pending) = transcript.get("pending_question").filter(|q| !q.is_null()) else {
        return NavOutcome::failure("answered", StatusCode::CONFLICT);
    };
    if pending.get("tool_use_id").and_then(Value::as_str) != Some(field(request, "tool_use_id")) {
        return NavOutcome::failure("answered", StatusCode::CONFLICT);
    }
    // Codex's async question: answered with a reply message, not keys.
    if pending.get("picker_kind").and_then(Value::as_str).is_some_and(fugue_agents::codex_ask::is_async_picker) {
        let answers = request.get("answers").and_then(Value::as_array).cloned().unwrap_or_default();
        return answer_async(state, &block, pending, &answers);
    }
    // Cursor's, Codex's, TRAE's and Antigravity's pickers take keys of their own.
    if pending.get("picker_kind").is_some_and(|k| !k.is_null()) {
        let answers = request.get("answers").and_then(Value::as_array).cloned().unwrap_or_default();
        let skip = request.get("skip").and_then(Value::as_bool) == Some(true);
        return super::deck_cards::answer_picker(state, &block, pending, &answers, skip);
    }
    let questions = pending.get("questions").and_then(Value::as_array).cloned().unwrap_or_default();
    let answers = request.get("answers").and_then(Value::as_array).cloned().unwrap_or_default();
    if questions.is_empty() || answers.len() != questions.len() {
        return bad("request");
    }
    for (i, (q, a)) in questions.iter().zip(answers.iter()).enumerate() {
        let text = q.get("question").and_then(Value::as_str).unwrap_or("");
        let key = dual_track::claude_question_key(text);
        let options = q.get("options").and_then(Value::as_array).map(Vec::len).unwrap_or(0);
        let multi = q.get("multi_select").and_then(Value::as_bool).unwrap_or(false);
        let picked: Vec<usize> = a.get("selected").and_then(Value::as_array).map(|v| v.iter().filter_map(Value::as_u64).map(|n| n as usize).collect()).unwrap_or_default();
        let custom = a.get("text").and_then(Value::as_str).map(str::trim).filter(|t| !t.is_empty()).map(|t| t.chars().take(2000).collect::<String>());
        // The picker shows this question (the first one already, the next after the last answer).
        let mut cursor = None;
        let wait = if i == 0 { Duration::from_millis(1800) } else { Duration::from_secs(4) };
        wait_screen(state, &block, wait, |s| {
            cursor = dual_track::claude_picker_cursor_row(s, &key);
            cursor.is_some()
        });
        let Some(row) = cursor.or_else(|| dual_track::claude_picker_cursor_row(&screen(state, &block), &key)) else {
            return NavOutcome::failure("question", StatusCode::CONFLICT);
        };
        let chunks = dual_track::claude_picker_key_chunks(&picked, custom.as_deref(), options, multi, row);
        if chunks.is_empty() {
            return bad("request");
        }
        // Text of the user's own: Enter once the field shows it.
        let timing = crate::agent_input::SubmitTiming::for_text(custom.as_deref().unwrap_or(""));
        let pause = |chunk: &[u8]| Duration::from_millis(if chunk == b"\r" { 220 } else { 60 });
        if let Err(err) = crate::agent_input::type_picker_keys(state.bridge.as_ref(), &block.block_id, &chunks, &timing, pause) {
            return super::more::refusal(&err).unwrap_or_else(gone);
        }
    }
    // A form of several questions (or one multi-select) ends on its review: Enter sends it.
    if wait_screen(state, &block, Duration::from_millis(1500), dual_track::claude_review_on_screen) {
        if let Err(e) = write(state, &block, b"\r") {
            return e;
        }
    }
    NavOutcome::with(json!({ "answered": true }))
}

/// The reply to Codex's async question (`fugue_agents::codex_ask`): each answered question's pick
/// (`selected`, an option's index) or own words (`text`), as the user message Codex's terminal UI
/// sends. Paste the reply into the asking terminal with one Enter so the TUI receives
/// it even on a hosted connection. A question left blank is left out;
/// none answered is refused.
fn answer_async(state: &WebTerminalState, block: &BlockSnapshot, pending: &Value, answers: &[Value]) -> NavOutcome {
    let call_id = pending.get("tool_use_id").and_then(Value::as_str).unwrap_or("");
    let questions = pending.get("questions").and_then(Value::as_array).cloned().unwrap_or_default();
    let picked: Vec<(usize, String, String)> = questions
        .iter()
        .zip(answers.iter())
        .enumerate()
        .filter_map(|(i, (q, a))| {
            let title = q.get("question").and_then(Value::as_str).unwrap_or("").to_string();
            let own = a.get("text").and_then(Value::as_str).map(str::trim).filter(|t| !t.is_empty()).map(|t| t.chars().take(2000).collect::<String>());
            let option = a
                .get("selected")
                .and_then(Value::as_array)
                .and_then(|s| s.first())
                .and_then(Value::as_u64)
                .and_then(|n| q.get("options")?.as_array()?.get(n as usize)?.get("label")?.as_str().map(String::from));
            own.or(option).map(|answer| (i, title, answer))
        })
        .collect();
    if call_id.is_empty() || picked.is_empty() {
        return bad("request");
    }
    let entries: Vec<(usize, &str, &str)> = picked.iter().map(|(i, q, a)| (*i, q.as_str(), a.as_str())).collect();
    let text = fugue_agents::codex_ask::reply_text(call_id, &entries);
    let agent = agent_id(block);
    if !matches!(agent.as_str(), "codex" | "traex")
        || pending["picker_kind"].as_str() != Some(fugue_agents::codex_ask::picker_kind(&agent).as_str())
    {
        return NavOutcome::failure("answered", StatusCode::CONFLICT);
    }
    if input_text(&typed_screen(state, block)).is_some_and(|s| !s.is_empty()) {
        return NavOutcome::failure("busy", StatusCode::CONFLICT);
    }
    use crate::agent_input::{paste_and_submit, SubmitTiming};
    match paste_and_submit(state.bridge.as_ref(), &block.block_id, &text, true, &SubmitTiming::for_text(&text)) {
        Ok(_) => NavOutcome::with(json!({ "answered": true, "via": "typed" })),
        Err(err) => super::more::refusal(&err).unwrap_or_else(gone),
    }
}

// MARK: - Files

/// The `@` index of a folder: git's files (tracked and untracked, not ignored) and their folders,
/// else a walk skipping the usual build folders; kept 20 s.
fn mention_index(dir: &Path) -> std::sync::Arc<Vec<String>> {
    use std::collections::HashMap;
    use std::sync::{Arc, Mutex, OnceLock};
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, (Instant, Arc<Vec<String>>)>>> = OnceLock::new();
    let cache = CACHE.get_or_init(Default::default);
    if let Some((at, index)) = cache.lock().ok().and_then(|c| c.get(dir).cloned()) {
        if at.elapsed() < Duration::from_secs(20) {
            return index;
        }
    }
    let mut files: Vec<String> = match git(dir, &["ls-files", "--cached", "--others", "--exclude-standard"]) {
        Some(list) => list.lines().map(String::from).take(INDEX_MAX).collect(),
        None => walk(dir),
    };
    let mut dirs: std::collections::BTreeSet<String> = Default::default();
    for f in &files {
        let mut p = f.as_str();
        while let Some((parent, _)) = p.rsplit_once('/') {
            if !dirs.insert(format!("{parent}/")) {
                break;
            }
            p = parent;
        }
    }
    files.extend(dirs);
    let index = Arc::new(files);
    if let Ok(mut c) = cache.lock() {
        if c.len() > 32 {
            c.clear();
        }
        c.insert(dir.to_path_buf(), (Instant::now(), index.clone()));
    }
    index
}

fn walk(dir: &Path) -> Vec<String> {
    const SKIP: &[&str] = &[".git", "node_modules", "build", ".build", "target", "dist", ".next", "DerivedData", "Pods", ".venv", "__pycache__"];
    let mut out = Vec::new();
    let mut stack = vec![(dir.to_path_buf(), String::new(), 0)];
    while let Some((at, rel, depth)) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&at) else { continue };
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            let path = format!("{rel}{name}");
            if e.file_type().map(|t| t.is_dir()).unwrap_or(false) {
                if !SKIP.contains(&name.as_str()) && depth < 12 {
                    stack.push((e.path(), format!("{path}/"), depth + 1));
                }
            } else {
                out.push(path);
            }
            if out.len() >= INDEX_MAX {
                return out;
            }
        }
    }
    out
}

/// The fuzzy score of `path` for `query` (higher is better), or None: every query character in
/// order, the name counted above the folders, a run of them above scattered ones.
fn fuzzy(path: &str, query: &str) -> Option<i64> {
    if query.is_empty() {
        return Some(0);
    }
    let lower = path.to_lowercase();
    let q = query.to_lowercase();
    let name_at = lower.trim_end_matches('/').rfind('/').map(|i| i + 1).unwrap_or(0);
    if let Some(i) = lower[name_at..].find(&q) {
        return Some(1000 - i as i64 * 5 - lower.len() as i64 / 4 + if i == 0 { 200 } else { 0 });
    }
    if let Some(i) = lower.find(&q) {
        return Some(600 - i as i64 - lower.len() as i64 / 4);
    }
    let mut score = 300i64;
    let mut chars = lower.char_indices();
    let mut last: Option<usize> = None;
    for c in q.chars() {
        let (i, _) = chars.find(|&(_, x)| x == c)?;
        if let Some(l) = last {
            score -= (i - l - 1).min(10) as i64;
        }
        last = Some(i);
    }
    Some(score - lower.len() as i64 / 4)
}

fn mentions(state: &WebTerminalState, request: &Value) -> NavOutcome {
    let query: String = field(request, "query").chars().take(200).collect();
    at_folder(state, request, READ_WAIT, move |dir| mentions_in(dir, &query))
}

fn mentions_in(dir: &Path, query: &str) -> NavOutcome {
    let index = mention_index(dir);
    let changed: std::collections::HashSet<String> = porcelain(&git(dir, &["status", "--porcelain", "-uall"]).unwrap_or_default()).into_iter().map(|(_, p)| p).collect();
    let mut found: Vec<(i64, &String)> = if query.is_empty() {
        // Nothing typed: the changed files, then the top-level folders.
        let mut list: Vec<(i64, &String)> = index.iter().filter(|p| changed.contains(*p)).map(|p| (100, p)).collect();
        list.extend(index.iter().filter(|p| p.ends_with('/') && p.matches('/').count() == 1).map(|p| (0, p)));
        list
    } else {
        index.iter().filter_map(|p| fuzzy(p, query).map(|s| (s + if changed.contains(p) { 40 } else { 0 } - if p.ends_with('/') { 5 } else { 0 }, p))).collect()
    };
    found.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(b.1)));
    let items: Vec<Value> = found
        .into_iter()
        .take(MENTION_LIMIT)
        .map(|(_, p)| json!({ "path": p.trim_end_matches('/'), "dir": p.ends_with('/'), "changed": changed.contains(p) }))
        .collect();
    NavOutcome::with(json!({ "items": items }))
}

/// An attachment from the page, saved under the temporary folder (as Deck's pasted images are),
/// removed after an hour.
fn upload(request: &Value) -> NavOutcome {
    use base64::Engine;
    let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(field(request, "data")) else { return bad("request") };
    if bytes.is_empty() {
        return bad("request");
    }
    if bytes.len() > UPLOAD_MAX {
        return NavOutcome::failure("size", StatusCode::PAYLOAD_TOO_LARGE);
    }
    let dir = uploads_dir();
    if std::fs::create_dir_all(&dir).is_err() {
        return NavOutcome::failure("save", StatusCode::CONFLICT);
    }
    prune(&dir, UPLOADS_KEPT);
    let name = safe_name(field(request, "name"));
    let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis()).unwrap_or(0);
    let sub = dir.join(format!("{stamp:x}-{:04x}", rand_u16()));
    let path = sub.join(name);
    if std::fs::create_dir_all(&sub).is_err() || std::fs::write(&path, &bytes).is_err() {
        return NavOutcome::failure("save", StatusCode::CONFLICT);
    }
    NavOutcome::with(json!({ "path": path.to_string_lossy() }))
}

/// Where `deckUpload` saves the composer's attachments. Not Fugue Agents' FugueDeck-pasted, which
/// the Mac app empties at launch and where its own pasted images last five minutes: the agent may
/// read an `@path` again later in its turn, and the conversation shows the image from here.
pub(super) fn uploads_dir() -> std::path::PathBuf {
    std::env::temp_dir().join("FugueWeb-pasted")
}

/// How long an upload stays (removed by the next upload after that).
const UPLOADS_KEPT: Duration = Duration::from_secs(7 * 24 * 3600);

fn rand_u16() -> u16 {
    let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.subsec_nanos()).unwrap_or(0);
    (nanos ^ std::process::id()) as u16
}

/// A file name with no folders and nothing a shell or `@path` would trip on.
fn safe_name(name: &str) -> String {
    let base = name.rsplit(['/', '\\']).next().unwrap_or("");
    let clean: String = base.chars().map(|c| if c.is_alphanumeric() || "._-".contains(c) { c } else { '-' }).take(80).collect();
    let clean = clean.trim_start_matches('.').to_string();
    if clean.is_empty() { "pasted.png".into() } else { clean }
}

fn prune(dir: &Path, age: Duration) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for e in entries.flatten() {
        let old = e.metadata().and_then(|m| m.modified()).ok().and_then(|t| t.elapsed().ok()).is_some_and(|d| d > age);
        if old {
            let _ = std::fs::remove_dir_all(e.path());
        }
    }
}

/// A path inside `dir` (no `..`, not absolute), or None.
fn inside(dir: &Path, rel: &str) -> Option<PathBuf> {
    let rel = rel.trim().trim_start_matches("./");
    let p = Path::new(rel);
    if p.is_absolute() || p.components().any(|c| !matches!(c, std::path::Component::Normal(_))) {
        return None;
    }
    let full = dir.join(p);
    let real = full.canonicalize().ok()?;
    real.starts_with(dir.canonicalize().ok()?).then_some(real)
}

fn git_changes(dir: &Path) -> NavOutcome {
    let Some(status) = git(dir, &["status", "--porcelain", "-uall"]) else {
        return NavOutcome::with(json!({ "repo": false }));
    };
    let branch = git(dir, &["rev-parse", "--abbrev-ref", "HEAD"]).map(|b| b.trim().to_string()).unwrap_or_default();
    let numstat = git(dir, &["diff", "--numstat", "HEAD"]).unwrap_or_default();
    let files: Vec<Value> = porcelain(&status)
        .into_iter()
        .take(300)
        .map(|(code, path)| {
            let stat = numstat.lines().find(|l| l.rsplit('\t').next() == Some(path.as_str()));
            let (mut added, removed, binary) = match stat.map(|l| l.split('\t').collect::<Vec<_>>()) {
                Some(p) if p.len() >= 3 => (p[0].parse().unwrap_or(0u64), p[1].parse().unwrap_or(0u64), p[0] == "-"),
                _ => (0, 0, false),
            };
            let mut diff = if code == "U" {
                let text = std::fs::read(dir.join(&path)).ok().filter(|b| !b.contains(&0)).map(|b| String::from_utf8_lossy(&b).into_owned()).unwrap_or_default();
                added = text.lines().count() as u64;
                format!("@@ -0,0 +1,{added} @@\n{}", text.lines().map(|l| format!("+{l}")).collect::<Vec<_>>().join("\n"))
            } else {
                git(dir, &["diff", "HEAD", "--", &path]).unwrap_or_default()
            };
            if diff.len() > DIFF_MAX {
                let mut cut = DIFF_MAX;
                while !diff.is_char_boundary(cut) {
                    cut -= 1;
                }
                diff.truncate(cut);
            }
            json!({ "path": path, "status": code, "added": added, "removed": removed, "binary": binary, "diff": diff })
        })
        .collect();
    NavOutcome::with(json!({ "repo": true, "branch": branch, "files": files }))
}

fn files(dir: &Path, rel: &str) -> NavOutcome {
    let at = if rel.trim().is_empty() { dir.canonicalize().ok() } else { inside(dir, rel) };
    let Some(at) = at.filter(|p| p.is_dir()) else { return bad("path") };
    let Ok(entries) = std::fs::read_dir(&at) else { return bad("path") };
    let mut list: Vec<(bool, String)> = entries
        .flatten()
        .take(2000)
        .map(|e| (e.file_type().map(|t| t.is_dir()).unwrap_or(false), e.file_name().to_string_lossy().into_owned()))
        .filter(|(_, n)| n != ".git" && n != ".DS_Store")
        .collect();
    list.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.to_lowercase().cmp(&b.1.to_lowercase())));
    NavOutcome::with(json!({ "entries": list.into_iter().map(|(dir, name)| json!({ "name": name, "dir": dir })).collect::<Vec<_>>() }))
}

/// The file a side panel preview names, on this machine: inside the pane's folder for a relative
/// path; an absolute or `~/…` path anywhere (a Web Shell owner page can run commands anyway), for a
/// pane of this machine.
pub(super) fn file_target(state: &WebTerminalState, request: &Value, raw: &str) -> Result<PathBuf, NavOutcome> {
    let raw = raw.trim();
    let tilde = raw == "~" || raw.starts_with("~/");
    let path = if tilde || Path::new(raw).is_absolute() {
        local_block(state, request)?;
        let path = match raw.strip_prefix('~') {
            Some(rest) if tilde => home().ok_or_else(|| bad("path"))?.join(rest.trim_start_matches('/')),
            _ => PathBuf::from(raw),
        };
        within(&folder_of(&path), READ_WAIT, move || path.canonicalize().ok().filter(|p| p.is_file()))
    } else {
        let (dir, raw) = (local_dir(state, request)?, raw.to_string());
        within(&dir.clone(), READ_WAIT, move || inside(&dir, &raw).filter(|p| p.is_file()))
    };
    path.map_err(|_| held())?.ok_or_else(|| bad("path"))
}

fn file(path: &Path) -> NavOutcome {
    use base64::Engine;
    let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
    let mime = match ext.as_str() {
        "png" => Some("image/png"),
        "jpg" | "jpeg" => Some("image/jpeg"),
        "gif" => Some("image/gif"),
        "webp" => Some("image/webp"),
        _ => None,
    };
    let len = std::fs::metadata(path).map(|m| m.len() as usize).unwrap_or(0);
    if let Some(mime) = mime {
        if len > 8 * PREVIEW_MAX {
            return NavOutcome::failure("size", StatusCode::PAYLOAD_TOO_LARGE);
        }
        let bytes = std::fs::read(path).unwrap_or_default();
        return NavOutcome::with(json!({ "image": base64::engine::general_purpose::STANDARD.encode(bytes), "mime": mime }));
    }
    let bytes = read_tail_head(path, PREVIEW_MAX);
    if bytes.contains(&0) {
        return NavOutcome::failure("binary", StatusCode::CONFLICT);
    }
    NavOutcome::with(json!({ "text": String::from_utf8_lossy(&bytes), "truncated": len > PREVIEW_MAX }))
}

fn read_tail_head(path: &Path, max: usize) -> Vec<u8> {
    use std::io::Read;
    let mut buf = Vec::new();
    if let Ok(f) = std::fs::File::open(path) {
        let _ = f.take(max as u64).read_to_end(&mut buf);
    }
    buf
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn typed_settings_wait_only_for_the_agents_own_turn() {
        use fugue_protocol::{BlockActivity, BlockedDetail, BlockedKind, Phase, WorkingDetail, WorkingSub};
        let at = |phase: Phase, sub: Option<WorkingSub>| {
            let mut a = BlockActivity::idle(0);
            a.phase = phase;
            a.working = sub.map(|sub| WorkingDetail { sub, retry: None, message: String::new() });
            if phase == Phase::Blocked {
                a.blocked = Some(BlockedDetail { kind: BlockedKind::Question, detail: None, message: String::new() });
            }
            a
        };
        let takes = |a: Option<&BlockActivity>, agent: &str, model: &str, effort: &str, into: bool| {
            takes_typed_settings(a, agent, model, effort, into)
        };
        // At rest: idle, done, nothing known.
        assert!(takes(Some(&at(Phase::Idle, None)), "claude", "opus", "", false));
        assert!(takes(Some(&at(Phase::Done, None)), "codex", "gpt-5.5", "high", false));
        assert!(takes(None, "claude", "opus", "", false));
        // Its own turn over, only a background agent running: Claude Code takes input at once.
        let background = at(Phase::Working, Some(WorkingSub::BackgroundOnly));
        assert!(takes(Some(&background), "claude", "opus", "xhigh", false));
        assert!(takes(Some(&background), "claude", "opus", "", false));
        // Its own turn: a model waits; Claude Code's reasoning level alone goes into the turn when
        // the page holds a prompt for it, not otherwise, and not for another agent.
        let turn = at(Phase::Working, Some(WorkingSub::Turn));
        assert!(!takes(Some(&turn), "claude", "opus", "", true));
        assert!(!takes(Some(&turn), "claude", "opus", "xhigh", true));
        assert!(takes(Some(&turn), "claude", "", "xhigh", true));
        assert!(!takes(Some(&turn), "claude", "", "xhigh", false));
        assert!(!takes(Some(&turn), "codex", "", "high", true));
        assert!(!takes(Some(&at(Phase::Working, Some(WorkingSub::PendingPrompt))), "claude", "opus", "", false));
        // Asking something: never.
        assert!(!takes(Some(&at(Phase::Blocked, None)), "claude", "", "xhigh", true));
    }

    #[test]
    fn claude_usage_reads_the_newest_main_thread_record() {
        let log = [
            json!({ "type": "assistant", "message": { "model": "claude-sonnet-4-5", "usage": { "input_tokens": 10, "output_tokens": 5 } } }),
            json!({ "type": "assistant", "message": { "model": "claude-opus-5-5", "usage": { "input_tokens": 1000, "cache_read_input_tokens": 50_000, "cache_creation_input_tokens": 2000, "output_tokens": 300 } } }),
            json!({ "type": "assistant", "isSidechain": true, "message": { "model": "claude-haiku-4-5", "usage": { "input_tokens": 9 } } }),
            json!({ "type": "user", "message": { "content": "hi" } }),
        ]
        .iter()
        .map(Value::to_string)
        .collect::<Vec<_>>()
        .join("\n");
        let u = claude_usage(&log).unwrap();
        assert_eq!(u, Usage { model: Some("claude-opus-5-5".into()), effort: None, used: 53_300, window: 1_000_000 });
        let small = json!({ "type": "assistant", "message": { "model": "claude-sonnet-4-5", "usage": { "input_tokens": 10 } } }).to_string();
        assert_eq!(claude_usage(&small).unwrap().window, 200_000);
        assert!(crate::bridge::card_footer::claude_has_big_context("claude-sonnet-4-5[1m]"));
        assert!(!crate::bridge::card_footer::claude_has_big_context("claude-haiku-4-5"));
        assert!(claude_usage("").is_none());
    }

    #[test]
    fn codex_usage_reads_the_last_token_count_and_turn_context() {
        let log = [
            json!({ "type": "turn_context", "payload": { "model": "gpt-5.1-codex", "effort": "medium" } }),
            json!({ "type": "event_msg", "payload": { "type": "token_count", "info": { "last_token_usage": { "total_tokens": 42_000 }, "model_context_window": 272_000 } } }),
            json!({ "type": "event_msg", "payload": { "type": "token_count", "info": null } }),
        ]
        .iter()
        .map(Value::to_string)
        .collect::<Vec<_>>()
        .join("\n");
        assert_eq!(codex_usage(&log).unwrap(), Usage { model: Some("gpt-5.1-codex".into()), effort: Some("medium".into()), used: 42_000, window: 272_000 });
    }

    #[test]
    fn permission_mode_follows_claude_codes_status_line() {
        assert_eq!(permission_mode("> \n  ⏵⏵ bypass permissions on (shift+tab to cycle)"), Some("bypass"));
        assert_eq!(permission_mode("> \n  ⏸ plan mode on (shift+tab to cycle)"), Some("plan"));
        assert_eq!(permission_mode("> \n  ⏵⏵ accept edits on"), Some("acceptEdits"));
        assert_eq!(permission_mode("> \n  manual mode on"), Some("default"));
        assert_eq!(permission_mode("> \n  ? for shortcuts"), None);
    }

    #[test]
    fn claudes_box_is_read_between_its_rules() {
        let rule = "─".repeat(40);
        let on = |body: &str| claude_box_text(&format!("⏺ done\n{body}\n  ⏵⏵ auto mode on"));
        assert_eq!(on(&format!("{rule}\n❯ fix it\n  and test\n{rule}")).as_deref(), Some("fix it\n  and test"));
        assert_eq!(on(&format!("{rule}\n❯ \u{1b}[2mTry \"fix lint errors\"\u{1b}[22m\n{rule}")).as_deref(), Some(""), "a suggestion");
        assert_eq!(on(&format!("─── ↑ 45 more ──────\n  line 46\n  line 47\n{rule}")).as_deref(), Some("line 46\n  line 47"));
        // A dialog: one rule over it, the conversation above.
        assert_eq!(on(&format!("❯ fix it\n{rule}\n Trust this folder?\n ❯ No, exit")), None);
    }

    #[test]
    fn input_text_reads_the_agents_input_box() {
        let screen = "answer\n╭────────╮\n│ > fix the build │\n│   and test      │\n╰────────╯\n  ? for shortcuts";
        assert_eq!(input_text(screen).as_deref(), Some("fix the build\nand test"));
        assert_eq!(input_text("──────\n❯ \n──────\n  bypass permissions on").as_deref(), Some(""));
        assert_eq!(input_text("──────\n❯ first\n\n  second\n\n──────\n  status").as_deref(), Some("first\n\nsecond"), "a blank line in a closed box");
        assert_eq!(input_text("› first\n\n  status").as_deref(), Some("first"));
        assert_eq!(input_text("plain shell output"), None);
        assert!(queue_shown("❯ \n  Press up to edit queued messages"));
        assert!(queue_shown("❯ Press up to edit queued\n  messages"), "wrapped in a narrow window");
    }

    #[test]
    fn model_and_effort_are_typed_as_each_agent_takes_them() {
        assert_eq!(setting_lines("claude", "opus", "high"), ["/model opus", "/effort high"]);
        assert_eq!(setting_lines("claude", "", "low"), ["/effort low"]);
        assert_eq!(setting_lines("codex", "gpt-5.1-codex", "high"), ["/model gpt-5.1-codex --reasoning=high"]);
        assert_eq!(setting_lines("agy", "gemini-stub", "xhigh"), ["/model gemini-stub", "/effort xhigh"]);
        assert_eq!(setting_lines("agy", "", "low"), ["/effort low"]);
        assert_eq!(setting_lines("agy", "gemini-pro-orchestrator", ""), ["/model gemini-pro-orchestrator"]);
        assert!(setting_lines("agy", "default", "").is_empty());
    }

    #[test]
    fn launch_params_never_ask_for_a_permission_mode() {
        let p = launch_params("codex", json!("new_session"), "hello", "/work", &json!({ "model": "gpt-5", "effort": "high", "sessionLabel": "calm-river" }));
        assert_eq!(p, json!({ "agent": "codex", "target": "new_session", "focus": false, "prompt": "hello", "cwd": "/work",
            "model": "gpt-5", "effort": "high", "session_label": "calm-river", "skip_update_check": true, "trust_folder": true }));
        assert!(p.get("permission_mode").is_none());
        // The picker's speed (Codex's service tier) goes along.
        let fast = launch_params("codex", json!("new_session"), "hello", "", &json!({ "speed": "priority" }));
        assert_eq!(fast["speed"], json!("priority"));
    }

    #[test]
    fn the_catalog_hands_the_page_each_models_speeds() {
        let catalog = json!({ "agents": [{ "id": "codex", "installed": true, "display_name": "Codex", "models": [
            { "id": "gpt-6.1-sol", "label": "GPT-6.1-Sol", "efforts": ["low", "high"], "default_effort": "high", "is_default": true,
              "speeds": [{ "id": "priority", "name": "Fast", "description": "2x speed, increased usage" }], "default_speed": null },
            { "id": "gpt-5.4-mini", "label": "GPT-5.4-Mini", "efforts": [] }] }] });
        let agents = catalog_agents(&catalog);
        let models = agents[0]["models"].as_array().unwrap();
        assert_eq!(models[0]["speeds"], json!([{ "id": "priority", "name": "Fast", "description": "2x speed, increased usage" }]));
        assert_eq!(models[0]["default_speed"], Value::Null);
        assert_eq!((models[1]["speeds"].clone(), models[1]["default_speed"].clone()), (json!([]), Value::Null));
    }

    #[test]
    fn porcelain_and_numstat_are_read() {
        let st = porcelain(" M src/a.rs\n?? new.txt\nR  old.rs -> moved.rs\n D gone.rs\nA  added.rs\n");
        assert_eq!(st, [("M", "src/a.rs"), ("U", "new.txt"), ("R", "moved.rs"), ("D", "gone.rs"), ("A", "added.rs")].map(|(a, b)| (a.to_string(), b.to_string())));
        assert_eq!(numstat_totals("3\t1\ta\n-\t-\tbin\n10\t0\tb\n"), (13, 1));
    }

    #[test]
    fn fuzzy_ranks_names_over_folders_and_runs_over_scatter() {
        let name = fuzzy("Sources/FugueDeck/DeckStore.swift", "deckstore").unwrap();
        let folder = fuzzy("Sources/DeckStore/readme.md", "deckstore").unwrap();
        let scatter = fuzzy("Sources/d/e/c/k/store.swift", "deckstore").unwrap();
        assert!(name > folder && folder > scatter, "{name} {folder} {scatter}");
        assert!(fuzzy("a.rs", "zz").is_none());
    }

    #[test]
    fn commands_list_builtins_then_project_and_user_ones() {
        let tmp = std::env::temp_dir().join(format!("deckui-cmds-{}", std::process::id()));
        let project = tmp.join("p");
        let home = tmp.join("h");
        std::fs::create_dir_all(project.join(".claude/commands/git")).unwrap();
        std::fs::create_dir_all(home.join(".claude/skills/review")).unwrap();
        std::fs::write(project.join(".claude/commands/git/ship.md"), "---\ndescription: Ship it\nargument-hint: <branch>\n---\nbody").unwrap();
        std::fs::write(home.join(".claude/skills/review/SKILL.md"), "---\nname: review\ndescription: Review the diff\n---\n").unwrap();
        let list = commands("claude", &project, Some(&home));
        let names: Vec<&str> = list.iter().map(|c| c["name"].as_str().unwrap()).collect();
        assert_eq!(names, ["compact", "clear", "init", "add-dir", "btw", "git:ship", "review"]);
        assert_eq!(list[5]["source"], "project");
        assert_eq!(list[5]["hint"], "<branch>");
        assert_eq!(list[6]["source"], "user");
        assert_eq!(commands("grok", &project, Some(&home)).len(), 0);
        std::fs::remove_dir_all(&tmp).unwrap();
    }

    #[test]
    fn paths_stay_inside_the_folder_and_names_are_cleaned() {
        let tmp = std::env::temp_dir().join(format!("deckui-inside-{}", std::process::id()));
        std::fs::create_dir_all(tmp.join("a")).unwrap();
        std::fs::write(tmp.join("a/f.txt"), "x").unwrap();
        assert!(inside(&tmp, "a/f.txt").is_some());
        assert!(inside(&tmp, "../etc/passwd").is_none());
        assert!(inside(&tmp, "/etc/passwd").is_none());
        std::fs::remove_dir_all(&tmp).unwrap();
        assert_eq!(safe_name("../../x y.png"), "x-y.png");
        assert_eq!(safe_name(".."), "pasted.png");
    }
}
