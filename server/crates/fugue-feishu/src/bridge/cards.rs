//! The bridge's smaller cards as the Mac app builds them: session cleared, connection ready, web
//! terminal access, proactive (CLI or agent sent), share topic picker and group bind picker. A
//! port of the matching `FeishuStreamingCardBuilder` functions (Sources/Fugue/FeishuCard20Builder.swift).
//! `make_*` give the card; `build_*_object` its JSON object; `FeishuCard20::encoded()` the bytes
//! the Swift's `build*CardData` sends.

use crate::bridge::segment_card::{enforce_encoded_byte_budget, inline_code_span};
use crate::card20::{
    callback_value, clean_card_subtitle, escape_markdown_inline, make_button_element, make_card_shell,
    make_checker_element, make_form_element, make_markdown_element, make_open_url_button_element,
    make_select_static_element, markdown, sanitized_mention_open_id, Body, Config, Element, FeishuCard20,
    LauncherOption, MarkdownElement, MAX_ENCODED_CARD_BYTES, MAX_HEADER_TITLE_LENGTH, MENTION_FOOTER_ELEMENT_ID,
};
use crate::redact::redact_sensitive_audit_patterns;
use fugue_conversations::i18n::l;
use serde_json::Value;

// MARK: - Session cleared

/// Confirms `/clear` (or another clear command) reached the terminal (`makeSessionClearedCard`).
pub fn make_session_cleared_card(
    agent_name: &str,
    tab_title: &str,
    display_path: &str,
    command: &str,
    previous_session_name: Option<&str>,
    previous_session_id: Option<&str>,
    mention_open_id: Option<&str>,
) -> FeishuCard20 {
    let trimmed_command = command.trim();
    let clean = |raw: Option<&str>| {
        raw.map(|v| redact_sensitive_audit_patterns(v, false).trim().to_string())
            .filter(|v| !v.is_empty())
    };
    let clean_name = clean(previous_session_name);
    let clean_id = clean(previous_session_id);

    let mut lines: Vec<String> = Vec::new();
    if !trimmed_command.is_empty() {
        lines.push(format!(
            "**› {}**",
            escape_markdown_inline(&redact_sensitive_audit_patterns(trimmed_command, false))
        ));
    }
    lines.push(format!(
        "<font color='grey'>{}</font>",
        escape_markdown_inline(&l("Clear command sent to terminal. Subsequent messages start a new conversation."))
    ));
    if let Some(name) = clean_name {
        lines.push(format!(
            "<font color='grey'>{}</font>: **{}**",
            escape_markdown_inline(&l("Previous session")),
            escape_markdown_inline(&name)
        ));
    }
    if let Some(id) = clean_id {
        lines.push(format!(
            "<font color='grey'>{}</font>: {}",
            escape_markdown_inline(&l("Session ID")),
            inline_code_span(&escape_markdown_inline(&id))
        ));
    }

    let cleaned_tab = clean_card_subtitle(tab_title, agent_name);
    let resolved_subtitle = if cleaned_tab.is_empty() { display_path.to_string() } else { cleaned_tab };
    let summary = if trimmed_command.is_empty() {
        format!("{agent_name} · {}", l("Cleared"))
    } else {
        format!("{agent_name} · {trimmed_command}")
    };

    let card = make_card_shell(
        agent_name,
        &l("Cleared"),
        "neutral",
        &escape_markdown_inline(&resolved_subtitle),
        &summary,
        None,
        mention_open_id,
        MAX_HEADER_TITLE_LENGTH,
        vec![markdown(lines.join("\n"))],
    );
    enforce_encoded_byte_budget(card, MAX_ENCODED_CARD_BYTES)
}

pub fn build_session_cleared_card_object(
    agent_name: &str,
    tab_title: &str,
    display_path: &str,
    command: &str,
    previous_session_name: Option<&str>,
    previous_session_id: Option<&str>,
    mention_open_id: Option<&str>,
) -> Value {
    make_session_cleared_card(
        agent_name,
        tab_title,
        display_path,
        command,
        previous_session_name,
        previous_session_id,
        mention_open_id,
    )
    .to_json_value()
}

// MARK: - Connection ready

/// Tells a chat the bridge is connected (`makeConnectionReadyCard`; the Swift's default
/// `bound_agent_count` is 0).
pub fn make_connection_ready_card(bound_agent_count: usize, mention_open_id: Option<&str>) -> FeishuCard20 {
    let body = l("Fugue is connected. Each active agent window creates a Feishu thread automatically and streams its terminal output in segments — reply inside that thread to send prompts.");
    let meta = if bound_agent_count > 0 {
        fugue_conversations::lf!("%d bound agent thread(s)", bound_agent_count)
    } else {
        String::new()
    };
    make_card_shell(
        "Fugue × Feishu",
        &l("Connected"),
        "green",
        &meta,
        &format!("Fugue × Feishu · {}", l("Connected")),
        None,
        mention_open_id,
        MAX_HEADER_TITLE_LENGTH,
        vec![markdown(body)],
    )
}

pub fn build_connection_ready_card_object(bound_agent_count: usize, mention_open_id: Option<&str>) -> Value {
    make_connection_ready_card(bound_agent_count, mention_open_id).to_json_value()
}

// MARK: - Web terminal access

/// A link to a session's live web terminal (`makeWebTerminalAccessCard`).
pub fn make_web_terminal_access_card(
    agent_name: &str,
    workspace_name: &str,
    display_path: &str,
    url: &str,
    writable: bool,
    mention_open_id: Option<&str>,
) -> FeishuCard20 {
    let mode_hint = if writable {
        l("Real-time xterm.js view + interactive keyboard/toolbar control.")
    } else {
        l("Real-time xterm.js read-only live view.")
    };
    let elements = vec![
        markdown(format!(
            "<font color='grey'>📂 {}\n{}</font>",
            escape_markdown_inline(display_path),
            escape_markdown_inline(&mode_hint)
        )),
        Element::Button(make_open_url_button_element(
            &format!("🖥 {}", l("Open Live Web Terminal")),
            "primary",
            url,
            "default",
            "small",
            "4px 16px 0px 16px",
        )),
    ];
    make_card_shell(
        &format!("🖥 {agent_name}"),
        &if writable { l("Interactive") } else { l("Read-only") },
        if writable { "blue" } else { "neutral" },
        &escape_markdown_inline(workspace_name),
        &format!("🖥 {agent_name} · {}", l("Live Web Terminal")),
        None,
        mention_open_id,
        MAX_HEADER_TITLE_LENGTH,
        elements,
    )
}

pub fn build_web_terminal_access_card_object(
    agent_name: &str,
    workspace_name: &str,
    display_path: &str,
    url: &str,
    writable: bool,
    mention_open_id: Option<&str>,
) -> Value {
    make_web_terminal_access_card(agent_name, workspace_name, display_path, url, writable, mention_open_id)
        .to_json_value()
}

// MARK: - Proactive card

fn mention_line(content: String) -> Element {
    let mut md = MarkdownElement::new(content, "2px 16px 0px 16px");
    md.element_id = Some(MENTION_FOOTER_ELEMENT_ID.into());
    md.text_size = "notation".into();
    Element::Markdown(md)
}

/// A card a CLI or agent sends on its own (`buildProactiveCardData`): with a title it gets the
/// usual header line and a single mention's "Sent to" footer; without one it is the markdown
/// alone. Two or more valid mentions become one `<at>` line under the markdown.
pub fn make_proactive_card(title: Option<&str>, markdown_text: &str, mention_open_ids: &[String]) -> FeishuCard20 {
    let clean_title = title.map(str::trim).unwrap_or_default();
    let clean_markdown = markdown_text.trim();
    let valid_mentions: Vec<String> =
        mention_open_ids.iter().filter_map(|id| sanitized_mention_open_id(Some(id))).collect();

    let mut elements: Vec<Element> = Vec::new();
    if !clean_markdown.is_empty() {
        elements.push(markdown(clean_markdown));
    }
    if valid_mentions.len() > 1 {
        let at_line = valid_mentions.iter().map(|id| format!("<at id={id}></at>")).collect::<Vec<_>>().join(" ");
        elements.push(mention_line(at_line));
    }
    if elements.is_empty() {
        elements.push(markdown(if clean_title.is_empty() { "…" } else { clean_title }));
    }

    let single_mention = (valid_mentions.len() == 1).then(|| valid_mentions[0].clone());
    if !clean_title.is_empty() {
        return make_card_shell(
            clean_title,
            "",
            "blue",
            "",
            clean_title,
            None,
            single_mention.as_deref(),
            MAX_HEADER_TITLE_LENGTH,
            elements,
        );
    }

    if let Some(mention) = single_mention {
        elements.push(mention_line(format!("<at id={mention}></at>")));
    }
    let summary: String = clean_markdown.split(is_newline).next().unwrap_or_default().chars().take(80).collect();
    FeishuCard20::new(Config::new(summary), Body::new("12px 0px 12px 0px", elements))
}

fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// `buildProactiveCardData`: the proactive card as sent.
pub fn build_proactive_card_data(title: Option<&str>, markdown_text: &str, mention_open_ids: &[String]) -> String {
    make_proactive_card(title, markdown_text, mention_open_ids).encoded()
}

// MARK: - Share topic picker

/// Picks the group a topic is shared to (`makeShareTopicPickerCard`).
pub fn make_share_topic_picker_card(
    agent_name: &str,
    workspace_name: &str,
    display_path: &str,
    block_id: &str,
    group_options: &[LauncherOption],
    selected_group_value: &str,
    mention_open_id: Option<&str>,
) -> FeishuCard20 {
    let mut elements = vec![markdown(format!(
        "<font color='grey'>📂 {}\n{}</font>",
        escape_markdown_inline(display_path),
        escape_markdown_inline(&l(
            "Publish a live topic card in the selected Feishu group and migrate real-time terminal streaming there."
        ))
    ))];
    let form_elements = vec![
        make_markdown_element(
            format!("<font color='grey'>{}</font>", escape_markdown_inline(&l("Target Feishu Group"))),
            "0px",
        ),
        make_select_static_element(
            "target_chat_id",
            &l("Select Feishu Group"),
            Some(selected_group_value),
            group_options,
            None,
            "0px",
        ),
        make_checker_element(
            "grant_group_talk",
            &l("Allow members in that group to send prompts in this thread (L1, no shell write)"),
            false,
            "0px",
        ),
        Element::Button(make_button_element(
            &format!("📤 {}", l("Share & Bind to Group")),
            "primary_filled",
            callback_value(&[("op", "share_topic_submit"), ("block", block_id)]),
            Some("share_submit_btn"),
            Some("submit"),
            "fill",
            "medium",
            "0px",
        )),
    ];
    elements.push(make_form_element("share_topic_form", form_elements, "4px 16px 0px 16px"));
    elements.push(Element::Button(make_button_element(
        &l("Cancel"),
        "default",
        callback_value(&[("op", "share_topic_cancel"), ("block", block_id)]),
        None,
        None,
        "fill",
        "medium",
        "2px 16px 0px 16px",
    )));

    let title = format!("📤 {}", l("Share Topic to Group"));
    make_card_shell(
        &title,
        agent_name,
        "blue",
        &escape_markdown_inline(workspace_name),
        &format!("{title} · {agent_name}"),
        None,
        mention_open_id,
        MAX_HEADER_TITLE_LENGTH,
        elements,
    )
}

pub fn build_share_topic_picker_card_object(
    agent_name: &str,
    workspace_name: &str,
    display_path: &str,
    block_id: &str,
    group_options: &[LauncherOption],
    selected_group_value: &str,
    mention_open_id: Option<&str>,
) -> Value {
    make_share_topic_picker_card(
        agent_name,
        workspace_name,
        display_path,
        block_id,
        group_options,
        selected_group_value,
        mention_open_id,
    )
    .to_json_value()
}

// MARK: - Group bind picker

/// `/bind` in a flat group: picks the terminal tab the group sends its messages to
/// (`makeGroupBindPickerCard`).
pub fn make_group_bind_picker_card(
    group_name: &str,
    chat_id: &str,
    pane_options: &[LauncherOption],
    selected_pane_value: &str,
    mention_open_id: Option<&str>,
) -> FeishuCard20 {
    let mut elements = vec![markdown(format!(
        "<font color='grey'>{}</font>",
        escape_markdown_inline(&l(
            "Messages to the bot in this group will go to the selected terminal tab, and its output will appear here."
        ))
    ))];
    let form_elements = vec![
        make_markdown_element(format!("<font color='grey'>{}</font>", escape_markdown_inline(&l("Terminal Tab"))), "0px"),
        make_select_static_element(
            "target_pane",
            &l("Select Terminal Tab"),
            Some(selected_pane_value),
            pane_options,
            None,
            "0px",
        ),
        Element::Button(make_button_element(
            &format!("📌 {}", l("Bind This Group")),
            "primary_filled",
            callback_value(&[("op", "group_bind_submit"), ("chat", chat_id)]),
            Some("group_bind_submit_btn"),
            Some("submit"),
            "fill",
            "medium",
            "0px",
        )),
    ];
    elements.push(make_form_element("group_bind_form", form_elements, "4px 16px 0px 16px"));
    elements.push(Element::Button(make_button_element(
        &l("Cancel"),
        "default",
        callback_value(&[("op", "group_bind_cancel"), ("chat", chat_id)]),
        None,
        None,
        "fill",
        "medium",
        "2px 16px 0px 16px",
    )));
    let title = format!("📌 {}", l("Bind Group to Terminal Tab"));
    make_card_shell(
        &title,
        &l("Flat chat"),
        "blue",
        &escape_markdown_inline(group_name),
        &title,
        None,
        mention_open_id,
        MAX_HEADER_TITLE_LENGTH,
        elements,
    )
}

pub fn build_group_bind_picker_card_object(
    group_name: &str,
    chat_id: &str,
    pane_options: &[LauncherOption],
    selected_pane_value: &str,
    mention_open_id: Option<&str>,
) -> Value {
    make_group_bind_picker_card(group_name, chat_id, pane_options, selected_pane_value, mention_open_id)
        .to_json_value()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn contains_tag(tag: &str, value: &Value) -> bool {
        match value {
            Value::Object(map) => {
                map.get("tag").and_then(Value::as_str) == Some(tag) || map.values().any(|v| contains_tag(tag, v))
            }
            Value::Array(items) => items.iter().any(|v| contains_tag(tag, v)),
            _ => false,
        }
    }

    fn elements(card: &Value) -> Vec<Value> {
        card["body"]["elements"].as_array().cloned().unwrap_or_default()
    }

    fn content(value: &Value) -> String {
        value["content"].as_str().unwrap_or_default().to_string()
    }

    fn options() -> Vec<LauncherOption> {
        vec![
            LauncherOption { label: "Team A".into(), value: "oc_a".into() },
            LauncherOption { label: "Team B".into(), value: "oc_b".into() },
        ]
    }

    /// FeishuBridgeTests.testAllFeishuCard20BuildersConformStrictlyToSchemaAndZeroFormPolicy (the
    /// connection ready card).
    #[test]
    fn connection_ready_card_has_no_controls_and_counts_bound_threads() {
        let card = build_connection_ready_card_object(2, None);
        assert_eq!(card["schema"], "2.0");
        assert_eq!(card["config"]["width_mode"], "fill");
        for tag in ["form", "input", "button", "select_static", "checker", "collapsible_panel"] {
            assert!(!contains_tag(tag, &card), "{tag}");
        }
        let header = content(&elements(&card)[0]);
        assert_eq!(
            header,
            "<font color='mm_ink'>**Fugue × Feishu**</font>  <text_tag color='green'>已连接</text_tag>  <font color='grey'>已绑定 2 个智能体话题</font>"
        );
        assert_eq!(card["config"]["summary"]["content"], "Fugue × Feishu · 已连接");
        let none = build_connection_ready_card_object(0, None);
        assert!(!content(&elements(&none)[0]).contains("font color='grey'"));
    }

    /// FeishuScheduleReviewFixesTests.testF7RegularCardsTruncateAt80WhileCustomAndScheduledTitlesPreserve120
    /// (the proactive card).
    #[test]
    fn proactive_card_titles_are_cut_to_80_characters() {
        let data = build_proactive_card_data(Some(&"X".repeat(100)), "body", &[]);
        let card: Value = serde_json::from_str(&data).unwrap();
        let header = content(&elements(&card)[0]);
        assert!(header.contains(&format!("**{}**", "X".repeat(80))), "{header}");
        assert!(!header.contains(&"X".repeat(81)), "{header}");
    }

    #[test]
    fn proactive_cards_without_a_title_are_bare_markdown_with_mentions() {
        let card = make_proactive_card(None, "  line one\nline two  ", &["ou_a".into(), "bad".into()]).to_json_value();
        assert_eq!(card["config"]["summary"]["content"], "line one");
        assert_eq!(card["body"]["padding"], "12px 0px 12px 0px");
        let items = elements(&card);
        assert_eq!(content(&items[0]), "line one\nline two");
        assert_eq!(items[1]["element_id"], MENTION_FOOTER_ELEMENT_ID);
        assert_eq!(content(&items[1]), "<at id=ou_a></at>");
        assert_eq!(items[1]["text_size"], "notation");

        let many = make_proactive_card(Some("T"), "", &["ou_a".into(), "ou_b".into()]).to_json_value();
        let items = elements(&many);
        assert_eq!(content(&items[1]), "<at id=ou_a></at> <at id=ou_b></at>");
        assert!(!items.iter().any(|e| content(e).contains("发送给")), "several mentions get no Sent to footer");

        let one = make_proactive_card(Some("T"), "body", &["ou_a".into()]).to_json_value();
        assert!(elements(&one).iter().any(|e| content(e).contains("发送给：<at id=ou_a></at>")));

        let empty = make_proactive_card(Some("  "), "  ", &[]).to_json_value();
        assert_eq!(content(&elements(&empty)[0]), "…");
        assert_eq!(empty["config"]["summary"]["content"], "");
    }

    #[test]
    fn session_cleared_card_shows_the_command_and_the_previous_session() {
        let card = build_session_cleared_card_object(
            "Claude Code",
            "Claude Code | Fugue",
            "~/repos/Fugue",
            " /clear ",
            Some(" old chat "),
            Some("abc`123"),
            None,
        );
        let items = elements(&card);
        assert_eq!(
            content(&items[0]),
            "<font color='mm_ink'>**Claude Code**</font>  <text_tag color='neutral'>已清空</text_tag>  <font color='grey'>Fugue</font>"
        );
        assert_eq!(
            content(&items[1]),
            "**› /clear**\n<font color='grey'>已向终端发送清空命令；后续消息将开启新的对话。</font>\n<font color='grey'>上一个会话</font>: **old chat**\n<font color='grey'>会话 ID</font>: ``abc`123``"
        );
        assert_eq!(card["config"]["summary"]["content"], "Claude Code · /clear");
        let bare = build_session_cleared_card_object("Codex", "", "~/w", "", None, Some("  "), None);
        assert_eq!(bare["config"]["summary"]["content"], "Codex · 已清空");
        assert_eq!(elements(&bare).len(), 2);
        assert!(content(&elements(&bare)[0]).ends_with("<font color='grey'>~/w</font>"));
    }

    #[test]
    fn web_terminal_access_card_links_to_the_terminal() {
        let card = build_web_terminal_access_card_object("Codex", "Fugue", "~/repos/Fugue", "https://x.test/t", true, None);
        let items = elements(&card);
        assert!(content(&items[0]).contains("<text_tag color='blue'>可实时操作</text_tag>"));
        assert!(content(&items[1]).starts_with("<font color='grey'>📂 ~/repos/Fugue\n实时 xterm.js"));
        assert_eq!(items[2]["tag"], "button");
        assert_eq!(items[2]["type"], "primary");
        assert_eq!(items[2]["width"], "default");
        assert_eq!(items[2]["margin"], "4px 16px 0px 16px");
        assert_eq!(items[2]["text"]["content"], "🖥 打开实时网页终端");
        assert_eq!(items[2]["behaviors"][0]["type"], "open_url");
        assert_eq!(items[2]["behaviors"][0]["default_url"], "https://x.test/t");
        assert_eq!(card["config"]["summary"]["content"], "🖥 Codex · 网页终端");
        let read_only = build_web_terminal_access_card_object("Codex", "Fugue", "~", "https://x.test/t", false, None);
        assert!(content(&elements(&read_only)[0]).contains("<text_tag color='neutral'>实时只读</text_tag>"));
    }

    #[test]
    fn share_topic_picker_card_submits_the_group_and_the_grant() {
        let card = build_share_topic_picker_card_object("Codex", "Fugue", "~/repos/Fugue", "block:1", &options(), "oc_b", None);
        let items = elements(&card);
        assert!(content(&items[0]).starts_with("<font color='mm_ink'>**📤 分享话题到群**</font>  <text_tag color='blue'>Codex</text_tag>"));
        let form = &items[2];
        assert_eq!(form["tag"], "form");
        assert_eq!(form["name"], "share_topic_form");
        assert_eq!(form["elements"][1]["tag"], "select_static");
        assert_eq!(form["elements"][1]["name"], "target_chat_id");
        assert_eq!(form["elements"][1]["initial_option"], "oc_b");
        assert_eq!(form["elements"][2]["name"], "grant_group_talk");
        assert_eq!(form["elements"][2]["checked"], false);
        assert_eq!(form["elements"][3]["form_action_type"], "submit");
        assert_eq!(form["elements"][3]["behaviors"][0]["value"]["op"], "share_topic_submit");
        assert_eq!(form["elements"][3]["behaviors"][0]["value"]["block"], "block:1");
        assert_eq!(items[3]["behaviors"][0]["value"]["op"], "share_topic_cancel");
        assert_eq!(items[3]["text"]["content"], "取消");
        let unknown = build_share_topic_picker_card_object("Codex", "Fugue", "~", "block:1", &options(), "oc_missing", None);
        assert!(elements(&unknown)[2]["elements"][1].get("initial_option").is_none());
    }

    #[test]
    fn group_bind_picker_card_submits_the_pane() {
        let card = build_group_bind_picker_card_object("Team", "oc_team", &options(), "oc_a", Some("ou_x"));
        let items = elements(&card);
        assert!(content(&items[0]).contains("<text_tag color='blue'>平铺</text_tag>  <font color='grey'>Team</font>"));
        assert_eq!(items[2]["name"], "group_bind_form");
        assert_eq!(items[2]["elements"][1]["name"], "target_pane");
        assert_eq!(items[2]["elements"][2]["behaviors"][0]["value"]["op"], "group_bind_submit");
        assert_eq!(items[2]["elements"][2]["behaviors"][0]["value"]["chat"], "oc_team");
        assert_eq!(items[3]["behaviors"][0]["value"]["op"], "group_bind_cancel");
        assert_eq!(items.last().unwrap()["element_id"], MENTION_FOOTER_ELEMENT_ID);
        assert_eq!(card["config"]["summary"]["content"], "📌 绑定群聊到终端 tab");
    }
}
