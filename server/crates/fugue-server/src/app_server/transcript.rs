//! The CLI's thread, as the server's transcript consumers take it: `block.transcript`'s
//! structured snapshot and the Feishu cards' Track A. For a block whose CLI runs on the hosted
//! app-server these come from the app-server's events; every other block keeps the agents' own
//! files (`AgentFilesTrackA`) and the screen.

use super::AppServerHub;
use crate::state::ServerState;
use fugue_agents::app_server::{AppServerTracker, ItemKind, TurnRecord};
use fugue_agents::app_server::ItemRecord;
use fugue_agents::codex_ask;
use fugue_conversations::codex_lookup::{codex_data_dir, find_rollout};
use fugue_conversations::dual_track::{
    AgentActivityState, ApprovalChoice, ApprovalPrompt, StructuredTranscriptSnapshot, TimelineStep, TimelineStepKind,
    ToolSummary, TranscriptTurn, TranscriptTurnKind,
};
use fugue_conversations::track_a::{render_virtual_screen, AgentFilesTrackA, TrackAReading, TrackASource};
use fugue_conversations::usage::{hosted_thread_usage, read_usage};
use fugue_conversations::usage::UsageSnapshot;
use fugue_protocol::BlockSnapshot;
use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Weak};

/// Codex's async question in an agent message (`codex_ask`), when the item is one.
fn async_questions(item: &ItemRecord) -> Vec<codex_ask::Question> {
    if item.kind != ItemKind::AgentMessage {
        return Vec::new();
    }
    item.raw.as_ref().map(codex_ask::questions_of_item).unwrap_or_default()
}

/// A user message as it reads in a conversation: a reply to async questions as its answers.
fn user_text(text: &str) -> String {
    codex_ask::parse_reply(text).map(|answers| codex_ask::reply_summary(&answers)).unwrap_or_else(|| text.to_string())
}

/// The answers each async question got in the thread: call id → its answers joined.
fn async_answers(tracker: &AppServerTracker) -> HashMap<String, String> {
    let mut out: HashMap<String, Vec<String>> = HashMap::new();
    for item in tracker.turns().iter().flat_map(|t| t.items.iter()).filter(|i| i.kind == ItemKind::UserMessage) {
        for a in codex_ask::parse_reply(&item.text).unwrap_or_default() {
            out.entry(a.call_id).or_default().push(a.answer);
        }
    }
    out.into_iter().map(|(k, v)| (k, v.join("、"))).collect()
}

/// The source name of transcripts read from the hosted app-server.
pub const SOURCE: &str = "track_a_app_server";

fn agent_name(provider: &str) -> &'static str {
    if provider == "traex" {
        "TRAE"
    } else {
        "Codex"
    }
}

/// One app-server turn as transcript turns: the prompt, then what the agent did in order.
fn turns_of(turn: &TurnRecord, out: &mut Vec<TranscriptTurn>) {
    if let Some(prompt) = &turn.prompt {
        out.push(TranscriptTurn {
            id: format!("{}-u", turn.id),
            kind: TranscriptTurnKind::User,
            text: user_text(prompt),
            thinking: None,
            tools: Vec::new(),
            steps: Vec::new(),
            images: Vec::new(),
        });
    }
    let mut steps = Vec::new();
    let mut tools = Vec::new();
    let mut thinking = Vec::new();
    for (i, item) in turn.items.iter().enumerate() {
        let id = format!("{}-s-{i}", turn.id);
        match item.kind {
            ItemKind::UserMessage | ItemKind::Other => {}
            ItemKind::Reasoning => {
                if !item.text.trim().is_empty() {
                    thinking.push(item.text.clone());
                    steps.push(TimelineStep { id, kind: TimelineStepKind::Thinking, text: Some(item.text.clone()), tool: None });
                }
            }
            ItemKind::AgentMessage if !async_questions(item).is_empty() => {
                // An async question: the agent's message, its options listed.
                let text = async_questions(item)
                    .iter()
                    .map(|q| std::iter::once(q.title.clone()).chain(q.options.iter().map(|o| format!("- {o}"))).collect::<Vec<_>>().join("\n"))
                    .collect::<Vec<_>>()
                    .join("\n\n");
                steps.push(TimelineStep { id, kind: TimelineStepKind::Text, text: Some(text), tool: None });
            }
            ItemKind::AgentMessage => {
                if !item.text.trim().is_empty() {
                    let kind = if item.phase.as_deref() == Some("commentary") {
                        TimelineStepKind::Commentary
                    } else {
                        TimelineStepKind::Text
                    };
                    steps.push(TimelineStep { id, kind, text: Some(item.text.clone()), tool: None });
                }
            }
            ItemKind::Command | ItemKind::FileChange | ItemKind::Tool | ItemKind::Plan => {
                let tool = ToolSummary { name: item.tool.clone().unwrap_or_else(|| "Tool".into()), detail: item.text.clone() };
                tools.push(tool.clone());
                steps.push(TimelineStep { id, kind: TimelineStepKind::Tool, text: None, tool: Some(tool) });
            }
        }
    }
    if !steps.is_empty() {
        out.push(TranscriptTurn {
            id: format!("{}-a", turn.id),
            kind: TranscriptTurnKind::Assistant,
            text: turn.final_answer().unwrap_or_default().to_string(),
            thinking: (!thinking.is_empty()).then(|| thinking.join("\n\n")),
            tools,
            steps,
            images: Vec::new(),
        });
    }
    if let Some(err) = &turn.error {
        out.push(TranscriptTurn {
            id: format!("{}-error", turn.id),
            kind: TranscriptTurnKind::System,
            text: err.clone(),
            thinking: None,
            tools: Vec::new(),
            steps: Vec::new(),
            images: Vec::new(),
        });
    }
}

pub fn transcript_turns(tracker: &AppServerTracker) -> Vec<TranscriptTurn> {
    let mut out = Vec::new();
    for turn in tracker.turns() {
        turns_of(turn, &mut out);
    }
    out
}

/// Extra fields for `block.transcript {composer:true}`. Take them from the
/// same tracker revision as the messages. No second copy of tools or turns.
pub(crate) fn composer_snapshot(tracker: &AppServerTracker) -> serde_json::Value {
    serde_json::json!({
        "provider": tracker.provider(),
        "thread_id": tracker.thread_id(),
        "model": tracker.model(),
        "reasoning_effort": tracker.reasoning_effort(),
        "service_tier": tracker.service_tier(),
        "supports_access_mode": true,
        "permissions": tracker.permissions(),
        "plan": tracker.plan_steps(),
        "token_usage": tracker.token_usage(),
        "active_turn_id": tracker.active_turn(),
        "request": tracker.pending_requests().first().map(|r| serde_json::json!({
            "instance": r.instance, "pending": r,
        })),
    })
}

/// `block.transcript` for an attached block.
pub fn structured_snapshot(tracker: &AppServerTracker) -> StructuredTranscriptSnapshot {
    let approval = tracker.pending_requests().first().map(|p| ApprovalPrompt {
        message: p.message.clone(),
        // Answered through `app_server.respond`, not keystrokes: the choices carry the decision.
        choices: ["accept", "decline"]
            .iter()
            .map(|d| ApprovalChoice {
                label: if *d == "accept" { "Approve".into() } else { "Decline".into() },
                sequence: format!("app_server:{d}"),
                is_primary: *d == "accept",
                is_danger: *d != "accept",
            })
            .collect(),
    });
    StructuredTranscriptSnapshot {
        agent_name: agent_name(tracker.provider()).into(),
        activity: AgentActivityState::from(tracker.phase()),
        source: SOURCE.into(),
        source_path: None,
        conversation_id: tracker.thread_id().map(|id| id.to_string()),
        approval,
        turns: transcript_turns(tracker),
        viewport_tail: String::new(),
        // An async question nobody answered: the question card, answered with a reply message.
        pending_question: tracker.async_question().map(|q| fugue_conversations::dual_track::codex_async_pending_question(&q, tracker.provider())),
        goal_state: None,
    }
}

/// Fugue Agents' view of the thread (`block.deck_transcript`): `structured_snapshot` with each tool
/// call's output, exit code and failure, and each step's item id, in Deck's wire shape
/// (`DeckTranscriptTurn`); no `viewport_tail`.
pub fn deck_snapshot(tracker: &AppServerTracker) -> serde_json::Value {
    use serde_json::{json, Value};
    let mut snap = serde_json::to_value(structured_snapshot(tracker)).unwrap_or(Value::Null);
    // As Deck's parseTurns: each prompt its own user turn (a prompt sent mid-turn included, with
    // its images), the steps between prompts one assistant turn, a text before the last thought
    // or tool a remark, the plan a checklist row, unknown items dropped, a failed turn's error.
    let mut turns: Vec<Value> = Vec::new();
    let answers = async_answers(tracker);
    for turn in tracker.turns() {
        let mut steps: Vec<Value> = Vec::new();
        let flush = |suffix: &str, steps: &mut Vec<Value>, turns: &mut Vec<Value>| {
            if steps.is_empty() {
                return;
            }
            if let Some(last) = steps.iter().rposition(|s| matches!(s["kind"].as_str(), Some("thinking" | "tool"))) {
                for s in steps[..last].iter_mut().filter(|s| s["kind"] == "text") {
                    s["kind"] = json!("commentary");
                }
            }
            let texts: Vec<&str> = steps.iter().filter(|s| s["kind"] == "text").filter_map(|s| s["text"].as_str()).collect();
            let id = format!("{}-{suffix}-{}", turn.id, turns.len());
            turns.push(json!({ "id": id, "kind": "assistant", "text": texts.join("\n\n"), "steps": std::mem::take(steps) }));
        };
        let has_prompt_item = turn.items.iter().any(|i| i.kind == ItemKind::UserMessage);
        if let (false, Some(prompt)) = (has_prompt_item, &turn.prompt) {
            turns.push(json!({ "id": format!("{}-u", turn.id), "kind": "user", "text": prompt, "tools": [], "steps": [] }));
        }
        for (i, item) in turn.items.iter().enumerate() {
            let id = format!("{}-s-{i}", turn.id);
            match item.kind {
                ItemKind::UserMessage => {
                    flush("pre", &mut steps, &mut turns);
                    let images = prompt_images(item);
                    if !item.text.is_empty() || !images.is_empty() {
                        let mut t = json!({ "id": format!("{}-u-{i}", turn.id), "kind": "user", "text": user_text(&item.text), "tools": [], "steps": [] });
                        if !images.is_empty() {
                            t["images"] = json!(images);
                        }
                        turns.push(t);
                    }
                }
                ItemKind::Other => {}
                // Codex's async question: Claude Code's AskUserQuestion row, its answer once replied.
                ItemKind::AgentMessage if !async_questions(item).is_empty() => {
                    let (detail, output) = codex_ask::tool_detail_and_output(&async_questions(item));
                    let mut tool = json!({ "name": codex_ask::QUESTION_TOOL_NAME, "detail": detail, "output": output });
                    if let Some(answer) = answers.get(&item.id) {
                        tool["resultSummary"] = json!(answer);
                    }
                    steps.push(json!({ "id": id, "kind": "tool", "tool": tool, "itemID": item.id }));
                }
                ItemKind::Reasoning | ItemKind::AgentMessage | ItemKind::Plan if item.text.trim().is_empty() => {}
                ItemKind::Reasoning => steps.push(json!({ "id": id, "kind": "thinking", "text": item.text, "itemID": item.id })),
                ItemKind::AgentMessage => {
                    let kind = if item.phase.as_deref() == Some("commentary") { "commentary" } else { "text" };
                    steps.push(json!({ "id": id, "kind": kind, "text": item.text, "itemID": item.id }));
                }
                ItemKind::Plan => {
                    // The plan the agent drew up: a checklist row, not part of the answer.
                    steps.push(json!({ "id": id, "kind": "tool", "tool": { "name": "Plan", "detail": "计划", "output": item.text }, "itemID": item.id }));
                }
                ItemKind::Command | ItemKind::FileChange | ItemKind::Tool => {
                    steps.push(json!({ "id": id, "kind": "tool", "tool": deck_tool(item), "itemID": item.id }));
                }
            }
        }
        flush("end", &mut steps, &mut turns);
        if let Some(err) = &turn.error {
            turns.push(json!({ "id": format!("{}-error", turn.id), "kind": "system", "text": err, "tools": [], "steps": [] }));
        }
    }
    snap["turns"] = Value::Array(turns);
    if let Some(o) = snap.as_object_mut() {
        o.remove("viewport_tail");
    }
    snap
}

/// A tool item as Fugue Agents' row shows it (`DeckAppServerItems.tool`): its name and detail, the
/// command's output and exit code, an edit's diffs, an MCP call's result, a web search's action, a
/// subagent call, and how long it took.
fn deck_tool(item: &fugue_agents::app_server::ItemRecord) -> serde_json::Value {
    use serde_json::{json, Map, Value};
    let raw = item.raw.as_ref().and_then(Value::as_object).cloned().unwrap_or_default();
    let s = |k: &str| raw.get(k).and_then(Value::as_str).map(str::to_string);
    let clip = |t: &str, n: usize| -> String { t.chars().take(n).collect() };
    let status = item.status.as_deref().unwrap_or("");
    let mut tool = Map::new();
    let mut put = |k: &str, v: Value| {
        tool.insert(k.into(), v);
    };
    let name = item.tool.clone().unwrap_or_else(|| "Tool".into());
    match item.item_type.as_str() {
        "commandExecution" => {
            put("name", json!("Bash"));
            put("detail", json!(s("command").unwrap_or_else(|| item.text.clone())));
            if let Some(out) = item.output.as_deref().filter(|o| !o.trim().is_empty()) {
                put("output", json!(out));
            }
            if let Some(code) = item.exit_code {
                put("exitCode", json!(code));
            }
            if status == "declined" {
                put("resultSummary", json!("已拒绝"));
            }
        }
        "fileChange" => {
            let changes = fugue_conversations::deck_log::FileChange::codex_changes(raw.get("changes"));
            let paths: Vec<&str> = changes.iter().map(|c| c.path.as_str()).collect();
            put("name", json!("Edit"));
            put("detail", json!(if paths.is_empty() { "修改文件".to_string() } else { paths.join(", ") }));
            if !paths.is_empty() {
                put("filePaths", json!(paths));
                put("fileChanges", serde_json::to_value(&changes).unwrap_or(Value::Null));
            }
        }
        "mcpToolCall" | "dynamicToolCall" => {
            put("name", json!(name));
            put("detail", json!(arguments_summary(raw.get("arguments"))));
            let content = raw
                .get("result")
                .and_then(|r| r.get("content"))
                .and_then(Value::as_array)
                .or_else(|| raw.get("contentItems").and_then(Value::as_array));
            let text: Vec<&str> = content.into_iter().flatten().filter_map(|c| c.get("text").and_then(Value::as_str)).collect();
            let error = raw.get("error").and_then(|e| e.get("message")).and_then(Value::as_str);
            if let Some(out) = error.map(str::to_string).or_else(|| (!text.is_empty()).then(|| text.join("\n"))) {
                put("output", json!(clip(&out, 8000)));
            }
            if error.is_some() || raw.get("success").and_then(Value::as_bool) == Some(false) {
                put("isError", json!(true));
            }
        }
        "webSearch" => {
            let action = raw.get("action");
            let field = |k: &str| action.and_then(|a| a.get(k)).and_then(Value::as_str).map(str::to_string);
            let query = s("query").unwrap_or_default();
            match field("type").as_deref() {
                Some("openPage") => {
                    put("name", json!("WebFetch"));
                    put("detail", json!(field("url").unwrap_or(query)));
                }
                Some("findInPage") => {
                    put("name", json!("WebFetch"));
                    let parts: Vec<String> = [field("pattern").map(|p| format!("“{p}”")), field("url")].into_iter().flatten().collect();
                    put("detail", json!(parts.join(" · ")));
                }
                _ => {
                    let queries: Vec<&str> = action
                        .and_then(|a| a.get("queries"))
                        .and_then(Value::as_array)
                        .into_iter()
                        .flatten()
                        .filter_map(Value::as_str)
                        .collect();
                    put("name", json!("WebSearch"));
                    put("detail", json!(if query.is_empty() { queries.join(" · ") } else { query }));
                }
            }
        }
        "collabAgentToolCall" => {
            let prompt = s("prompt").map(|p| p.trim().to_string());
            let receivers: Vec<String> = raw
                .get("receiverThreadIds")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .map(|id| id.chars().rev().take(8).collect::<Vec<_>>().into_iter().rev().collect())
                .collect();
            let list = receivers.join(", ");
            let first = prompt.as_deref().and_then(|p| p.lines().next()).map(|l| clip(l, 140));
            let (n, d) = match s("tool").as_deref().unwrap_or("") {
                "spawnAgent" => {
                    let summary: Vec<String> = [s("model"), s("reasoningEffort")].into_iter().flatten().filter(|x| !x.is_empty()).collect();
                    if !summary.is_empty() {
                        put("resultSummary", json!(summary.join(" · ")));
                    }
                    ("Agent", first.unwrap_or_else(|| "子代理".into()))
                }
                "sendInput" | "sendMessage" | "followupTask" => ("SendMessage", if list.is_empty() { String::new() } else { format!("→ {list}") }),
                "wait" => ("Poll", format!("等待子代理{}", if list.is_empty() { String::new() } else { format!(" {list}") })),
                "closeAgent" => ("TaskStop", format!("关闭子代理 {list}")),
                "interruptAgent" => ("TaskStop", format!("中断子代理 {list}")),
                "resumeAgent" => ("Agent", format!("恢复子代理 {list}")),
                _ => ("Agent", "列出子代理".to_string()),
            };
            put("name", json!(n));
            put("detail", json!(d));
            if let Some(p) = prompt {
                put("hint", json!(clip(&p, 600)));
            }
            let mut states: Vec<(&String, &Value)> = raw.get("agentsStates").and_then(Value::as_object).into_iter().flatten().collect();
            states.sort_by(|a, b| a.0.cmp(b.0));
            let reports: Vec<String> = states
                .into_iter()
                .filter_map(|(id, st)| {
                    let message = st.get("message").and_then(Value::as_str).unwrap_or("");
                    let status = st.get("status").and_then(Value::as_str).unwrap_or("");
                    let short: String = id.chars().rev().take(8).collect::<Vec<_>>().into_iter().rev().collect();
                    (!message.is_empty()).then(|| format!("[{short} · {status}]\n{message}"))
                })
                .collect();
            if !reports.is_empty() {
                put("output", json!(clip(&reports.join("\n\n"), 8000)));
            }
        }
        "sleep" => {
            put("name", json!("Sleep"));
            put("detail", json!(format!("{}s", raw.get("durationMs").and_then(Value::as_i64).unwrap_or(0) / 1000)));
        }
        "imageGeneration" => {
            put("name", json!("ImageGen"));
            put("detail", json!(s("savedPath").or_else(|| s("revisedPrompt")).unwrap_or_default()));
        }
        "enteredReviewMode" => {
            put("name", json!("Review"));
            put("detail", json!(s("review").unwrap_or_else(|| "代码审查".into())));
        }
        _ => {
            put("name", json!(name));
            put("detail", json!(item.text));
            if let Some(out) = item.output.as_deref().filter(|o| !o.trim().is_empty()) {
                put("output", json!(out));
            }
        }
    }
    if matches!(status, "failed" | "declined") {
        put("isError", json!(true));
    }
    if let Some(ms) = raw.get("durationMs").and_then(Value::as_i64).filter(|ms| *ms > 0) {
        if item.item_type != "sleep" {
            put("durationMs", json!(ms));
        }
    }
    Value::Object(tool)
}

/// A prompt's images as the conversation reports them (`userMessageImages`): data URLs kept in
/// memory, local files read from where they are; each fetched by hash (`block.turn_image`).
fn prompt_images(item: &fugue_agents::app_server::ItemRecord) -> Vec<fugue_conversations::turn_images::TurnImage> {
    use serde_json::Value;
    let parts = item.raw.as_ref().and_then(|r| r.get("content")).and_then(Value::as_array);
    parts
        .into_iter()
        .flatten()
        .filter_map(|p| match p.get("type").and_then(Value::as_str) {
            Some("image") => p
                .get("url")
                .or_else(|| p.get("image_url"))
                .and_then(Value::as_str)
                .and_then(fugue_conversations::turn_images::image_in_memory),
            Some("localImage" | "local_image") => p
                .get("path")
                .and_then(Value::as_str)
                .and_then(|path| fugue_conversations::turn_images::image_in_file(std::path::Path::new(path))),
            _ => None,
        })
        .collect()
}

/// An MCP call's arguments in a few words (`argumentsSummary`).
fn arguments_summary(raw: Option<&serde_json::Value>) -> String {
    let Some(args) = raw.and_then(serde_json::Value::as_object).filter(|a| !a.is_empty()) else { return String::new() };
    for key in ["command", "path", "file_path", "query", "url", "intention", "action", "prompt", "name"] {
        if let Some(v) = args.get(key).and_then(serde_json::Value::as_str).filter(|v| !v.is_empty()) {
            return v.chars().take(140).collect();
        }
    }
    let sorted: std::collections::BTreeMap<_, _> = args.iter().collect();
    serde_json::to_string(&sorted).unwrap_or_default().chars().take(140).collect()
}

/// Track A for the Feishu cards: the app-server's events for attached blocks, the agents' files
/// for the rest.
pub struct AppServerTrackA {
    state: Weak<ServerState>,
    fallback: AgentFilesTrackA,
}

impl AppServerTrackA {
    pub fn new(state: &Arc<ServerState>) -> Self {
        Self { state: Arc::downgrade(state), fallback: AgentFilesTrackA }
    }

    fn tracker(&self, block_id: &str) -> Option<AppServerTracker> {
        let state = self.state.upgrade()?;
        let hub: &Arc<AppServerHub> = state.app_server_if_started()?;
        hub.tracker(block_id).filter(|t| t.thread_id().is_some())
    }
}

/// The thread's model and context for the card footer, from the app-server as Deck shows them,
/// with the plan limits its own rollout records. The rollout is looked for by the thread's id,
/// once the thread has a turn: Codex writes it with the first one.
fn usage(tracker: &AppServerTracker) -> Option<UsageSnapshot> {
    usage_in(tracker, codex_data_dir(tracker.provider(), |name| std::env::var_os(name)).as_deref())
}

/// `usage`, with the provider's data folder (`~/.codex`, `~/.trae/cli`) given.
fn usage_in(tracker: &AppServerTracker, data_dir: Option<&Path>) -> Option<UsageSnapshot> {
    let record = tracker.thread_id().filter(|_| tracker.token_usage().is_some() || !tracker.turns().is_empty()).and_then(|id| {
        let rollout = find_rollout(&data_dir?.join("sessions"), &id.to_lowercase())?;
        read_usage("track_a_codex", &rollout)
    });
    hosted_thread_usage(tracker.model(), tracker.token_usage(), record)
}

impl TrackASource for AppServerTrackA {
    fn read(&self, block: &BlockSnapshot, include_thinking: bool) -> Option<TrackAReading> {
        let Some(tracker) = self.tracker(&block.block_id) else { return self.fallback.read(block, include_thinking) };
        // Which turns are history is fixed on the first reading: earlier turns that came after it
        // would go out as new ones.
        if tracker.history_pending() {
            return None;
        }
        let turns = transcript_turns(&tracker);
        let mut lines = render_virtual_screen(&turns, include_thinking);
        // A request waiting for the user, as the CLI shows it.
        let trailer: Vec<String> = tracker
            .pending_requests()
            .first()
            .map(|p| vec![String::new(), format!("  ⚠ {}", p.message.lines().next().unwrap_or(""))])
            .unwrap_or_default();
        lines.extend(trailer.iter().cloned());
        Some(TrackAReading {
            lines,
            session_key: tracker.thread_id().map(|t| format!("{}:{t}", tracker.provider())),
            modified_at: None,
            usage: usage(&tracker),
            turns: Some(turns),
            trailer,
        })
    }

    /// The hosted thread's id (the app-server names it), else what the agent's own processes
    /// tell (never a guessed log).
    fn resumed_session_key(&self, block: &BlockSnapshot) -> Option<String> {
        match self.tracker(&block.block_id) {
            Some(tracker) => tracker.thread_id().map(|t| format!("{}:{t}", tracker.provider())),
            None => self.fallback.resumed_session_key(block),
        }
    }
}

#[cfg(test)]
mod deck_tests {
    use super::*;
    use fugue_agents::app_server::Direction;
    use serde_json::json;

    #[test]
    fn composer_exposes_only_the_current_request_and_distinguishes_reused_ids() {
        let mut t = AppServerTracker::new("codex");
        t.observe(Direction::ClientToServer, &json!({"id":1,"method":"thread/start","params":{}}));
        t.observe(Direction::ServerToClient, &json!({"id":1,"result":{"thread":{"id":"current"}}}));
        let ask = json!({"id":"4","method":"item/fileChange/requestApproval","params":{"threadId":"current","grantRoot":"workspace","reason":"edit sources"}});
        t.observe(Direction::ServerToClient, &ask);
        let first = composer_snapshot(&t);
        let instance = &first["request"]["instance"];
        assert!(instance.is_string());
        assert_eq!(first["request"]["pending"]["grant_root"], "workspace");
        assert_eq!(first["request"]["pending"]["kind"], "file_change");
        assert_eq!(&composer_snapshot(&t)["request"]["instance"], instance);
        t.observe(Direction::ClientToServer, &json!({"id":"4","result":{"decision":"decline"}}));
        assert!(composer_snapshot(&t)["request"].is_null());
        t.observe(Direction::ServerToClient, &ask);
        assert_ne!(&composer_snapshot(&t)["request"]["instance"], instance);
    }

    #[test]
    fn composer_snapshot_matches_the_thread_without_copying_the_log() {
        let mut t = AppServerTracker::new("codex");
        t.observe(Direction::ClientToServer, &json!({"id":1,"method":"thread/start","params":{}}));
        t.observe(Direction::ServerToClient, &json!({"id":1,"result":{"thread":{"id":"current"},"model":"meridian","reasoningEffort":"high","serviceTier":"priority"}}));
        t.observe(Direction::ServerToClient, &json!({"method":"turn/plan/updated","params":{"threadId":"current","turnId":"t","plan":[{"step":"Check layout","status":"inProgress"}]}}));
        t.observe(Direction::ServerToClient, &json!({"method":"thread/tokenUsage/updated","params":{"threadId":"current","tokenUsage":{"last":{"totalTokens":45000},"modelContextWindow":100000}}}));
        let state = composer_snapshot(&t);
        assert_eq!(state["thread_id"], "current");
        assert_eq!(state["model"], "meridian");
        assert_eq!(state["reasoning_effort"], "high");
        assert_eq!(state["service_tier"], "priority");
        assert_eq!(state["supports_access_mode"], true);
        assert!(state["permissions"].is_null());
        t.observe(Direction::ServerToClient, &json!({"method":"thread/settings/updated","params":{
            "threadId":"current","threadSettings":{"approvalPolicy":"on-request","sandbox":"read-only"}
        }}));
        assert_eq!(composer_snapshot(&t)["permissions"], json!({"approval_policy":"on-request","sandbox":"readOnly"}));
        assert_eq!(state["plan"][0]["status"], "in_progress");
        assert_eq!(state["token_usage"]["last"]["totalTokens"], 45000);
        assert!(state.get("turns").is_none() && state.get("pending_requests").is_none());
    }

    fn item(tracker: &mut AppServerTracker, item: serde_json::Value) {
        tracker.observe(Direction::ServerToClient, &json!({ "method": "item/completed", "params": { "threadId": "t1", "turnId": "turn1", "item": item } }));
    }

    /// The footer of a hosted thread's cards: the model the app-server names (as Deck shows), its
    /// latest call's context, and the plan limits of the thread's own rollout. It used to have
    /// none, so the cards kept whatever an earlier conversation in the tab had left.
    #[test]
    fn a_hosted_threads_usage_is_the_app_servers_with_its_rollouts_plan_limits() {
        let thread = "01a289c4-e4fb-7ffb-a5d9-8fe98949b5d6";
        let mut t = AppServerTracker::new("codex");
        t.observe(Direction::ClientToServer, &json!({ "id": 1, "method": "thread/start", "params": {} }));
        t.observe(Direction::ServerToClient, &json!({ "id": 1, "result": { "thread": { "id": thread }, "model": "gpt-6.3-astra", "reasoningEffort": "high" } }));
        let dir = std::env::temp_dir().join(format!("fugue-hosted-usage-{}", uuid::Uuid::new_v4().simple()));
        let day = dir.join("sessions/2026/12/18");
        std::fs::create_dir_all(&day).unwrap();
        // A thread with no turn yet: the model alone, and its rollout is not looked for.
        let fresh = usage_in(&t, Some(&dir)).unwrap();
        assert_eq!((fresh.model.as_deref(), fresh.context_percent()), (Some("gpt-6.3-astra"), None));

        // `/model`, then a turn: the model now set, over the one the rollout's last turn names.
        t.observe(Direction::ServerToClient, &json!({ "method": "thread/settings/updated", "params": { "threadId": thread, "threadSettings": { "model": "gemini-4-neon" } } }));
        t.observe(Direction::ServerToClient, &json!({ "method": "thread/tokenUsage/updated", "params": { "threadId": thread, "turnId": "turn1",
            "tokenUsage": { "last": { "totalTokens": 100_000, "inputTokens": 98_000, "cachedInputTokens": 90_000, "outputTokens": 2_000 }, "modelContextWindow": 400_000 } } }));
        let lines = [
            json!({"type": "turn_context", "payload": {"model": "gpt-6.3-astra"}}).to_string(),
            json!({"type": "event_msg", "payload": {"type": "token_count", "info": {"last_token_usage": {"input_tokens": 1000, "output_tokens": 10, "total_tokens": 1010}, "model_context_window": 10000},
                "rate_limits": {"primary": {"used_percent": 25.0, "window_minutes": 300}}}}).to_string(),
        ];
        std::fs::write(day.join(format!("rollout-2026-12-18T23-28-32-{thread}.jsonl")), lines.join("\n")).unwrap();
        // Another thread's rollout in the same folder is never read for this one.
        std::fs::write(day.join("rollout-2026-12-17T16-45-00-01a2832d-169d-7900-8000-000000000000.jsonl"), json!({"type": "turn_context", "payload": {"model": "other"}}).to_string()).unwrap();
        let usage = usage_in(&t, Some(&dir)).unwrap();
        assert_eq!(usage.model.as_deref(), Some("gemini-4-neon"));
        assert_eq!(usage.context_percent(), Some(25));
        assert_eq!(usage.quota_windows.iter().map(|w| (w.window_minutes, w.used_percent)).collect::<Vec<_>>(), [(300, 25)]);
        // Without the provider's folder the app-server's numbers still show.
        let live = usage_in(&t, None).unwrap();
        assert_eq!((live.model.as_deref(), live.context_percent(), live.quota_windows.len()), (Some("gemini-4-neon"), Some(25), 0));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn deck_snapshot_carries_diffs_durations_and_results_as_deck_shows_them() {
        let mut t = AppServerTracker::new("codex");
        t.observe(Direction::ClientToServer, &json!({ "id": 1, "method": "thread/start", "params": {} }));
        t.observe(Direction::ServerToClient, &json!({ "method": "thread/started", "params": { "thread": { "id": "t1" } } }));
        item(&mut t, json!({ "id": "u", "type": "userMessage", "content": [{ "type": "text", "text": "Fix it" }] }));
        t.observe(Direction::ServerToClient, &json!({ "method": "item/started", "params": { "threadId": "t1", "turnId": "turn1",
            "item": { "id": "c", "type": "commandExecution", "command": "cargo test", "status": "inProgress" } } }));
        t.observe(Direction::ServerToClient, &json!({ "method": "item/commandExecution/outputDelta", "params": { "threadId": "t1", "turnId": "turn1", "itemId": "c", "delta": "running 3 tests" } }));
        assert_eq!(deck_snapshot(&t)["turns"][1]["steps"][0]["tool"]["output"], json!("running 3 tests"));
        item(&mut t, json!({ "id": "c", "type": "commandExecution", "command": "cargo test", "aggregatedOutput": "ok", "exitCode": 0, "durationMs": 4200, "status": "completed" }));
        item(&mut t, json!({ "id": "f", "type": "fileChange", "status": "completed", "changes": [
            { "path": "/w/a.rs", "kind": { "type": "update" }, "diff": "@@ -1,2 +1,2 @@\n-let a = 1;\n+let a = 2;\n ok();\n" }] }));
        item(&mut t, json!({ "id": "m", "type": "mcpToolCall", "server": "docs", "tool": "search", "arguments": { "query": "deck" },
            "result": { "content": [{ "type": "text", "text": "3 hits" }] }, "durationMs": 900, "status": "completed" }));
        item(&mut t, json!({ "id": "w", "type": "webSearch", "query": "", "action": { "type": "openPage", "url": "https://example.com" } }));
        item(&mut t, json!({ "id": "a", "type": "agentMessage", "text": "Done", "phase": "final_answer" }));
        let png = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAEUlEQVR4nGP4z8AARAwMDAwAOfgF+yzb3+MAAAAASUVORK5CYII=";
        item(&mut t, json!({ "id": "u2", "type": "userMessage", "content": [{ "type": "text", "text": "And this one" }, { "type": "image", "url": png }] }));
        item(&mut t, json!({ "id": "p", "type": "plan", "text": "1. Read\n2. Fix" }));
        item(&mut t, json!({ "id": "x", "type": "somethingNew" }));
        let snap = deck_snapshot(&t);
        let kinds: Vec<(&str, &str)> = snap["turns"].as_array().unwrap().iter().map(|t| (t["kind"].as_str().unwrap(), t["text"].as_str().unwrap())).collect();
        assert_eq!(kinds, [("user", "Fix it"), ("assistant", "Done"), ("user", "And this one"), ("assistant", "")], "{snap:#}");
        let image = &snap["turns"][2]["images"][0];
        assert_eq!((image["width"].as_u64(), image["height"].as_u64()), (Some(3), Some(2)));
        assert!(fugue_conversations::turn_images::fetch(image["hash"].as_str().unwrap()).is_some());
        assert_eq!(snap["turns"][3]["steps"][0]["tool"], json!({ "name": "Plan", "detail": "计划", "output": "1. Read\n2. Fix" }));
        let tools: Vec<serde_json::Value> = snap["turns"].as_array().unwrap().iter()
            .flat_map(|turn| turn["steps"].as_array().cloned().unwrap_or_default())
            .filter_map(|s| s.get("tool").cloned())
            .collect();
        assert_eq!(tools.len(), 5, "{snap:#}");
        assert_eq!(tools[0]["durationMs"], json!(4200));
        assert_eq!((tools[0]["output"].as_str(), tools[0]["exitCode"].as_i64()), (Some("ok"), Some(0)));
        assert_eq!(tools[1]["name"], json!("Edit"));
        assert_eq!(tools[1]["fileChanges"][0]["path"], json!("/w/a.rs"));
        assert_eq!((tools[1]["fileChanges"][0]["additions"].as_u64(), tools[1]["fileChanges"][0]["deletions"].as_u64()), (Some(1), Some(1)));
        assert_eq!((tools[2]["name"].as_str(), tools[2]["detail"].as_str(), tools[2]["output"].as_str()), (Some("docs.search"), Some("deck"), Some("3 hits")));
        assert_eq!(tools[2]["durationMs"], json!(900));
        assert_eq!((tools[3]["name"].as_str(), tools[3]["detail"].as_str()), (Some("WebFetch"), Some("https://example.com")));
    }

    /// Codex's async question on a hosted thread: an AskUserQuestion row and the question card
    /// (`pending_question`, answered with a reply message) until the reply, which then shows as
    /// its answer, on the row and as the user's turn. A message to the user is the agent's text.
    #[test]
    fn an_async_question_is_a_question_card_until_its_reply() {
        let mut t = AppServerTracker::new("codex");
        t.observe(Direction::ClientToServer, &json!({ "id": 1, "method": "thread/start", "params": {} }));
        t.observe(Direction::ServerToClient, &json!({ "id": 1, "result": { "thread": { "id": "t1" } } }));
        t.observe(Direction::ServerToClient, &json!({ "method": "turn/started", "params": { "threadId": "t1", "turn": { "id": "turn1", "status": "inProgress" } } }));
        item(&mut t, json!({ "type": "agentMessage", "id": "call_ask", "text": "", "delivery": "async",
            "questions": [{ "title": "Which database?", "options": ["Postgres", "SQLite"] }] }));
        item(&mut t, json!({ "type": "agentMessage", "id": "call_msg", "text": "Heads up: tests take 10 minutes", "delivery": "async" }));
        let snap = deck_snapshot(&t);
        let steps = snap["turns"][0]["steps"].as_array().unwrap().clone();
        assert_eq!(steps[0]["tool"]["name"], "AskUserQuestion");
        assert_eq!(steps[0]["tool"]["detail"], "Which database?");
        assert_eq!(steps[0]["tool"]["output"], "Which database?\n  · Postgres\n  · SQLite");
        assert!(steps[0]["tool"].get("resultSummary").is_none());
        assert_eq!((steps[1]["kind"].as_str(), steps[1]["text"].as_str()), (Some("text"), Some("Heads up: tests take 10 minutes")));
        assert_eq!(snap["pending_question"]["tool_use_id"], "call_ask");
        assert_eq!(snap["pending_question"]["picker_kind"], "codex_async");
        assert_eq!(snap["pending_question"]["questions"][0]["options"][1]["label"], "SQLite");
        assert_eq!(structured_snapshot(&t).pending_question.map(|q| q.tool_use_id), Some("call_ask".to_string()));
        assert!(transcript_turns(&t)[0].steps[0].text.as_deref().unwrap().contains("- SQLite"), "Feishu reads the question and its options");

        let reply = codex_ask::reply_text("call_ask", &[(0, "Which database?", "SQLite")]);
        item(&mut t, json!({ "type": "userMessage", "id": "u2", "content": [{ "type": "text", "text": reply }] }));
        let snap = deck_snapshot(&t);
        assert!(snap["pending_question"].is_null(), "{}", snap["pending_question"]);
        let turns = snap["turns"].as_array().unwrap();
        assert_eq!(turns[0]["steps"][0]["tool"]["resultSummary"], "SQLite");
        assert_eq!((turns[1]["kind"].as_str(), turns[1]["text"].as_str()), (Some("user"), Some("SQLite")));
    }
}
