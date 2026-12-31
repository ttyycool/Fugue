use fugue_conversations::dual_track::DualTrackSnapshot;
use fugue_protocol::{BlockSnapshot, FeishuConfigDto, TodoList};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct CardViewOptions {
    pub show_thinking: bool,
    pub show_tools: bool,
}

impl CardViewOptions {
    pub fn from_config(cfg: &FeishuConfigDto) -> Self {
        Self {
            show_thinking: cfg.show_thinking,
            show_tools: cfg.show_tools,
        }
    }
}

/// What a card says in place of a reply for an agent the server reads no record of.
pub const NO_RECORD_NOTICE: &str = "(This agent keeps no conversation record Fugue can read. Open the web terminal to see its replies.)";

/// `NO_RECORD_NOTICE` in the user's language, without its brackets.
fn no_record_notice() -> String {
    fugue_conversations::i18n::l(NO_RECORD_NOTICE).trim_matches(|c| matches!(c, '(' | ')' | '（' | '）')).to_string()
}

pub fn build_streaming_card(
    block: &BlockSnapshot,
    snapshot: &DualTrackSnapshot,
    cfg: &FeishuConfigDto,
    web_terminal_url: Option<&str>,
) -> Value {
    build_streaming_card_with_options(
        block,
        snapshot,
        CardViewOptions::from_config(cfg),
        web_terminal_url,
    )
}

pub fn build_streaming_card_with_options(
    block: &BlockSnapshot,
    snapshot: &DualTrackSnapshot,
    opts: CardViewOptions,
    web_terminal_url: Option<&str>,
) -> Value {
    let title = block
        .label
        .as_deref()
        .filter(|s| !s.is_empty())
        .unwrap_or(&block.title);
    let header_title = format!("{} · {}", snapshot.agent_name, title);
    let subtitle = format!("{} · {}", snapshot.activity.label(), block.cwd);

    let mut elements: Vec<Value> = Vec::new();

    if opts.show_thinking {
        if let Some(ref thinking) = snapshot.thinking {
            if !thinking.is_empty() {
                elements.push(json!({
                    "tag": "collapsible_panel",
                    "expanded": false,
                    "header": {
                        "title": { "tag": "plain_text", "content": "Thinking" }
                    },
                    "elements": [{
                        "tag": "markdown",
                        "content": thinking
                    }]
                }));
            }
        }
    }

    if opts.show_tools && !snapshot.tools.is_empty() {
        let tool_list = snapshot
            .tools
            .iter()
            .map(|t| {
                if t.detail.is_empty() {
                    format!("- `{}`", t.name)
                } else {
                    format!("- `{}`: {}", t.name, t.detail)
                }
            })
            .collect::<Vec<_>>()
            .join("\n");
        elements.push(json!({
            "tag": "collapsible_panel",
            "expanded": false,
            "header": {
                "title": {
                    "tag": "plain_text",
                    "content": format!("Tools ({})", snapshot.tools.len())
                }
            },
            "elements": [{
                "tag": "markdown",
                "content": tool_list
            }]
        }));
    }

    // The reply comes from the agent's record alone: the screen is never copied to a card
    // (it carries banners, pickers and whatever else the terminal shows).
    let main_body = if !snapshot.response_markdown.trim().is_empty() {
        snapshot.response_markdown.clone()
    } else if snapshot.source.starts_with("track_a") {
        "_Waiting for terminal output…_".to_string()
    } else {
        format!("_{}_", no_record_notice())
    };

    if let Some(line) = block
        .activity
        .as_ref()
        .and_then(|a| a.todos.as_ref())
        .and_then(todo_progress_line)
    {
        elements.push(json!({ "tag": "markdown", "content": line }));
    }

    elements.push(json!({
        "tag": "markdown",
        "content": main_body
    }));

    // Interactive Q&A section when Cursor (`AskQuestion`) or Claude Code (`AskUserQuestion`) waits on the user.
    if let Some(ref pending) = snapshot.pending_question {
        if let Some(first_q) = pending.questions.first() {
            let is_cursor = pending.picker_kind.as_deref() == Some("cursor");
            let step = match (pending.current_question, pending.total_questions) {
                (Some(cur), Some(tot)) if tot > 1 => format!(" ({}/{})", cur + 1, tot),
                _ => String::new(),
            };
            let title_text = if !first_q.header.trim().is_empty() {
                first_q.header.trim()
            } else if is_cursor {
                "Cursor 提问"
            } else {
                "Claude 提问"
            };
            let multi_hint = if first_q.multi_select { "（可多选，可在话题里回复 `1,3` 或自定义内容）" } else { "" };
            let mut q_md = format!("**❓ {title_text}{step}**{multi_hint}\n{}", first_q.question);
            for (idx, opt) in first_q.options.iter().enumerate() {
                q_md.push_str(&format!("\n{}. {}", idx + 1, opt.label));
            }
            elements.push(json!({
                "tag": "markdown",
                "content": q_md
            }));

            let mut q_actions: Vec<Value> = Vec::new();
            for (idx, opt) in first_q.options.iter().take(6).enumerate() {
                let mut label = format!("{}. {}", idx + 1, opt.label);
                if label.chars().count() > 26 {
                    label = format!("{}…", label.chars().take(25).collect::<String>());
                }
                q_actions.push(json!({
                    "tag": "button",
                    "text": { "tag": "plain_text", "content": label },
                    "type": if idx == 0 { "primary" } else { "default" },
                    "value": {
                        "action": "answer_question",
                        "block_id": block.block_id,
                        "picker_kind": pending.picker_kind.as_deref().unwrap_or("claude"),
                        "option_index": idx.to_string(),
                        "highlighted_option": pending.highlighted_option.unwrap_or(0).to_string(),
                        "option_count": first_q.options.len().to_string(),
                        "multi_select": if first_q.multi_select { "1" } else { "0" },
                        "question_key": fugue_conversations::dual_track::claude_question_key(&first_q.question)
                    }
                }));
            }
            q_actions.push(json!({
                "tag": "button",
                "text": { "tag": "plain_text", "content": "跳过 (Esc)" },
                "type": "default",
                "value": {
                    "action": "answer_question",
                    "block_id": block.block_id,
                    "picker_kind": pending.picker_kind.as_deref().unwrap_or("claude"),
                    "option_index": "skip"
                }
            }));
            elements.push(json!({
                "tag": "action",
                "actions": q_actions
            }));
        }
    }

    // Action row: Web Terminal link + Refresh + Toggles + Stop (Ctrl+C)
    let mut actions: Vec<Value> = Vec::new();
    if let Some(url) = web_terminal_url {
        actions.push(json!({
            "tag": "button",
            "text": { "tag": "plain_text", "content": "网页终端" },
            "type": "primary",
            "multi_url": { "url": url, "pc_url": url, "android_url": url, "ios_url": url }
        }));
    }
    actions.push(json!({
        "tag": "button",
        "text": { "tag": "plain_text", "content": "刷新" },
        "type": "default",
        "value": { "action": "refresh", "block_id": block.block_id }
    }));
    actions.push(json!({
        "tag": "button",
        "text": {
            "tag": "plain_text",
            "content": if opts.show_thinking { "隐藏思考" } else { "显示思考" }
        },
        "type": "default",
        "value": { "action": "toggle_thinking", "block_id": block.block_id }
    }));
    actions.push(json!({
        "tag": "button",
        "text": {
            "tag": "plain_text",
            "content": if opts.show_tools { "隐藏工具" } else { "显示工具" }
        },
        "type": "default",
        "value": { "action": "toggle_tools", "block_id": block.block_id }
    }));
    actions.push(json!({
        "tag": "button",
        "text": { "tag": "plain_text", "content": "停止 (Ctrl+C)" },
        "type": "danger",
        "value": { "action": "stop", "block_id": block.block_id }
    }));

    elements.push(json!({
        "tag": "action",
        "actions": actions
    }));

    json!({
        "schema": "2.0",
        "config": {
            "wide_screen_mode": true,
            "update_multi": true
        },
        "header": {
            "template": snapshot.activity.header_template(),
            "title": { "tag": "plain_text", "content": header_title },
            "subtitle": { "tag": "plain_text", "content": subtitle }
        },
        "body": {
            "elements": elements
        }
    })
}

/// The agent's to-do progress for the card: `**待办 4/7** · 正在：<item>` (`✅` once all are done).
/// None for a list with nothing to count.
pub fn todo_progress_line(todos: &TodoList) -> Option<String> {
    if todos.total == 0 {
        return None;
    }
    let mut line = format!("**待办 {}/{}**", todos.done, todos.total);
    if todos.done >= todos.total {
        line.push_str(" ✅");
    } else if let Some(current) = todos.current.as_deref().filter(|c| !c.is_empty()) {
        let current: String = current.chars().take(120).collect();
        line.push_str(&format!(" · 正在：{current}"));
    }
    Some(line)
}

/// What of the to-do list a card shows, for its change signature.
pub fn todo_signature(block: &BlockSnapshot) -> String {
    block
        .activity
        .as_ref()
        .and_then(|a| a.todos.as_ref())
        .map(|t| {
            format!(
                "{}/{}:{}",
                t.done,
                t.total,
                t.current.as_deref().unwrap_or("")
            )
        })
        .unwrap_or_default()
}

/// Interactive Agent Launcher Card sent in response to `/launch` or `/new`.
pub fn build_launcher_card(default_cwd: &str) -> Value {
    let agents = [
        ("Claude Code", "claude"),
        ("Codex", "codex"),
        ("TRAE", "traex"),
        ("Antigravity", "agy"),
        ("Cursor", "cursor"),
        ("Shell", "shell"),
    ];
    let buttons: Vec<Value> = agents
        .iter()
        .map(|(label, id)| {
            json!({
                "tag": "button",
                "text": { "tag": "plain_text", "content": label },
                "type": if *id == "claude" { "primary" } else { "default" },
                "value": {
                    "action": "launch_agent",
                    "agent": id,
                    "cwd": default_cwd
                }
            })
        })
        .collect();

    json!({
        "schema": "2.0",
        "config": { "wide_screen_mode": true, "update_multi": true },
        "header": {
            "template": "indigo",
            "title": { "tag": "plain_text", "content": "🚀 启动后台终端 / Coding Agent" },
            "subtitle": { "tag": "plain_text", "content": format!("工作目录：{default_cwd}") }
        },
        "body": {
            "elements": [
                {
                    "tag": "markdown",
                    "content": "点击下方按钮在 `fugue-server` 中启动独立常驻会话（关闭桌面端后仍继续运行）："
                },
                {
                    "tag": "action",
                    "actions": buttons
                }
            ]
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use fugue_conversations::dual_track::AgentActivityState;
    use std::collections::BTreeMap;

    #[test]
    fn builds_valid_feishu_v2_card() {
        let block = BlockSnapshot {
            block_id: "block:abc".into(),
            window_id: "window:1".into(),
            session_id: "session:1".into(),
            title: "demo".into(),
            label: Some("backend".into()),
            program_name: "claude".into(),
            cwd: "/Users/me/app".into(),
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 20,
            pid: 1,
            foreground_group: 1,
            starting: false,
            exited: None,
            output_seq: 10,
            statuses: BTreeMap::new(),
            activity: None,
            agent: None,
            agent_title: None,
            agent_command: None,
            own_account: false,
        };
        let snap = DualTrackSnapshot {
            agent_name: "Claude Code".into(),
            activity: AgentActivityState::Done,
            thinking: Some("checked files".into()),
            tools: vec![],
            response_markdown: "All tests passed!".into(),
            viewport_tail: String::new(),
            source: "track_a_claude".into(),
            pending_question: None,
        };
        let card = build_streaming_card(
            &block,
            &snap,
            &FeishuConfigDto::default(),
            Some("http://127.0.0.1:8080/s/block:abc?ticket=t1"),
        );
        assert_eq!(card["schema"], "2.0");
        assert_eq!(card["header"]["template"], "green");

        // No reply read from a record: the card never shows the screen in its place.
        let screen = "grok v1.2\n> fix the bug\nSelect model  1. big  2. small";
        let no_record = DualTrackSnapshot {
            response_markdown: String::new(),
            viewport_tail: screen.into(),
            source: "track_b_viewport".into(),
            ..snap.clone()
        };
        let text = build_streaming_card(&block, &no_record, &FeishuConfigDto::default(), None).to_string();
        assert!(!text.contains("grok v1.2") && !text.contains("Select model"), "{text}");
        assert!(text.contains(&no_record_notice()), "{text}");
        let unwritten = DualTrackSnapshot { response_markdown: String::new(), viewport_tail: screen.into(), ..snap.clone() };
        let text = build_streaming_card(&block, &unwritten, &FeishuConfigDto::default(), None).to_string();
        assert!(!text.contains("grok v1.2") && text.contains("Waiting for terminal output"), "{text}");

        // Cursor AskQuestion renders option buttons + skip button on the server-hosted Feishu card.
        let mut cursor_snap = snap.clone();
        cursor_snap.agent_name = "Cursor".into();
        cursor_snap.activity = AgentActivityState::WaitingForUser;
        cursor_snap.pending_question = Some(fugue_conversations::dual_track::PendingQuestion {
            tool_use_id: "cursor-screen:1:2:q".into(),
            questions: vec![fugue_conversations::dual_track::PendingQuestionItem {
                question: "要修改哪一块？".into(),
                header: "确认范围".into(),
                options: vec![
                    fugue_conversations::dual_track::PendingQuestionOption { label: "Deck".into(), description: String::new() },
                    fugue_conversations::dual_track::PendingQuestionOption { label: "Feishu".into(), description: String::new() },
                ],
                multi_select: false,
            }],
            picker_kind: Some("cursor".into()),
            current_question: Some(0),
            total_questions: Some(2),
            highlighted_option: Some(0),
        });
        let q_card = build_streaming_card(&block, &cursor_snap, &FeishuConfigDto::default(), None);
        let q_json = serde_json::to_string(&q_card).unwrap();
        assert!(q_json.contains("\"answer_question\""));
        assert!(q_json.contains("确认范围 (1/2)"));
        assert!(q_json.contains("跳过 (Esc)"));

        assert!(!card.to_string().contains("待办"), "no list, no line");

        let mut activity = fugue_protocol::BlockActivity::idle(0);
        activity.todos = Some(TodoList {
            items: Vec::new(),
            done: 4,
            total: 7,
            current: Some("Running the tests".into()),
            explanation: None,
            updated_ms: 0,
            source: fugue_protocol::TodoSource::ClaudeTodowrite,
            turn: 1,
            rev: 1,
        });
        let block = BlockSnapshot {
            activity: Some(activity),
            ..block
        };
        let card = build_streaming_card(&block, &snap, &FeishuConfigDto::default(), None);
        let elements = card["body"]["elements"].as_array().unwrap();
        assert!(elements
            .iter()
            .any(|e| e["content"] == "**待办 4/7** · 正在：Running the tests"));
        assert_eq!(todo_signature(&block), "4/7:Running the tests");

        let launcher = build_launcher_card("/Users/me/repo");
        assert_eq!(launcher["schema"], "2.0");
        assert_eq!(launcher["header"]["template"], "indigo");
    }
}
