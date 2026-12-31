//! The terminal segment card: one card of an agent's streamed terminal output, as the Mac app
//! builds it. Classified output renders straight on the card canvas (prompts in bold, replies as
//! markdown, startup banners in grey, consecutive tool calls folded into a collapsed panel), with
//! a header line (agent, state tag, tab), a preview summary, Cursor's AskQuestion form when one is
//! open, and a guard that keeps the encoded card under Feishu's 30 KB limit. A port of
//! `FeishuStreamingCardBuilder.makeTerminalSegmentCard` and its "Direct Card Canvas Formatting"
//! helpers (Sources/Fugue/FeishuCard20Builder.swift).
//!
//! Text is handled per Unicode scalar where Swift works on grapheme clusters (`count`,
//! `hasPrefix`, `dropFirst`); they differ only for combining sequences such as `⚠️` or flags.

use crate::bridge::classifier::{
    normalize_prompt_first_line, substantive_thinking_lines, ClassifiedBlock,
    ClassifiedToolSummary, CoalescedItem, OutputCategory, OutputDisplayOptions,
};
use crate::bridge::segmenter::{is_tool_header_body, tree_subline_regex};
use crate::card20::{
    callback_value, clean_card_subtitle, escape_markdown_inline, make_button_element, make_card_shell,
    make_checker_element, make_form_element, make_input_element, make_markdown_element, markdown,
    Border, CollapsibleHeader, CollapsiblePanelElement, Element, FeishuCard20, MarkdownElement,
    MarkdownTitle, StandardIcon, MAX_ENCODED_CARD_BYTES, MAX_HEADER_TITLE_LENGTH, MENTION_FOOTER_ELEMENT_ID,
};
use crate::redact::redact_sensitive_audit_patterns;
use fugue_conversations::i18n::l;
use fugue_conversations::text::truncate_inline;
use fugue_schedules::model::AgentActivityState;
use regex::Regex;
use serde_json::Value;
use std::sync::OnceLock;

// MARK: - Inputs

/// One option of Cursor's AskQuestion picker (`CursorPendingQuestion.Option`).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct CursorQuestionOption {
    pub label: String,
    pub is_selected: bool,
    pub is_highlighted: bool,
}

/// Cursor CLI's live AskQuestion form as the card shows it (`CursorPendingQuestion`, without
/// `pickerKind`, which the card does not use). The crate's `PendingQuestion` (Claude's
/// AskUserQuestion shape) has no per-option selection or typed custom answer, so the sync engine
/// fills this from its Cursor screen parser.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct CursorPendingQuestion {
    /// Stable identifier of the question across refreshes.
    pub id: String,
    pub title: String,
    /// 0-based active question (`Question 1 of 2` → 0).
    pub question_index: usize,
    pub total_questions: usize,
    pub prompt: String,
    pub allow_multiple: bool,
    /// Non-freeform options in display order.
    pub options: Vec<CursorQuestionOption>,
    /// Row highlighted, or `options.len()` on the custom row.
    pub highlighted_index: usize,
    pub other_selected: bool,
    pub other_text: String,
}

/// What a terminal segment card shows (`makeTerminalSegmentCard`'s parameters; `Default` is the
/// Swift's defaults: segment 1, unsealed, inbound control on, default display options).
#[derive(Debug, Clone)]
pub struct TerminalSegmentCardInput {
    pub agent_name: String,
    pub tab_title: String,
    pub display_path: String,
    pub activity_state: AgentActivityState,
    /// The segment's terminal text; classified here unless `preclassified_visible_items` is set.
    pub terminal_text: String,
    /// 1-based; segments after the first say `Segment N` in their tag.
    pub segment_index: usize,
    /// A finished card: neutral tag, no Cursor form.
    pub is_sealed: bool,
    /// The prompt just sent, shown while the agent has printed nothing yet.
    pub pending_prompt: Option<String>,
    /// The session's block id, carried in the Cursor form's callbacks.
    pub block_id: String,
    pub allow_inbound_control: bool,
    pub mention_open_id: Option<String>,
    /// The segment's visible items from `segment_classified_for_feishu_cards` (redacted here),
    /// so the text is not classified again.
    pub preclassified_visible_items: Option<Vec<CoalescedItem>>,
    pub display_options: OutputDisplayOptions,
    /// The grey context band at the bottom (model, context, quota, timing).
    pub footer: Option<String>,
    pub cursor_question: Option<CursorPendingQuestion>,
}

impl Default for TerminalSegmentCardInput {
    fn default() -> Self {
        Self {
            agent_name: String::new(),
            tab_title: String::new(),
            display_path: String::new(),
            activity_state: AgentActivityState::Idle,
            terminal_text: String::new(),
            segment_index: 1,
            is_sealed: false,
            pending_prompt: None,
            block_id: String::new(),
            allow_inbound_control: true,
            mention_open_id: None,
            preclassified_visible_items: None,
            display_options: OutputDisplayOptions::default(),
            footer: None,
            cursor_question: None,
        }
    }
}

// MARK: - Terminal segment card

/// A card of streamed terminal output (`makeTerminalSegmentCard`), within the 30 KB budget.
pub fn make_terminal_segment_card(input: &TerminalSegmentCardInput) -> FeishuCard20 {
    let agent_name = input.agent_name.as_str();
    let state = input.activity_state;
    let trimmed_terminal = trim_newlines(&input.terminal_text);

    let (tag_color, tag_text) = if input.is_sealed {
        let text = if input.segment_index > 1 {
            fugue_conversations::lf!("Segment %d", input.segment_index)
        } else {
            l("Completed")
        };
        ("neutral", text)
    } else {
        let text = if input.segment_index > 1 {
            format!("{} · {}", state.label(), fugue_conversations::lf!("Segment %d", input.segment_index))
        } else {
            state.label()
        };
        (state.text_tag_color(), text)
    };

    let empty_placeholder = if state == AgentActivityState::Exited {
        l("(Agent session exited)")
    } else if input.display_options.recordless {
        l(crate::cards::NO_RECORD_NOTICE)
    } else {
        l("(Waiting for agent terminal output…)")
    };

    let visible_items = match &input.preclassified_visible_items {
        Some(preclassified) => normalize_visible_items_for_display(redact_visible_items(preclassified)),
        None => {
            let sanitized = redact_sensitive_audit_patterns(trimmed_terminal, false);
            let raw_items = if sanitized.is_empty() {
                Vec::new()
            } else {
                let lines: Vec<String> = sanitized.split('\n').map(String::from).collect();
                input.display_options.classify(&lines).coalesced_items_hiding(&input.display_options.hidden_categories())
            };
            normalize_visible_items_for_display(raw_items)
        }
    };
    let has_terminal_content = !visible_items.is_empty();

    let summary = build_card_preview_summary(
        agent_name,
        &visible_items,
        input.pending_prompt.as_deref(),
        &empty_placeholder,
    );

    let pending_prompt = input.pending_prompt.as_deref().map(str::trim).filter(|p| !p.is_empty());
    let mut elements = if has_terminal_content {
        make_direct_terminal_body_card_elements(&visible_items, &empty_placeholder)
    } else if let Some(prompt) = pending_prompt {
        let clean_prompt = escape_markdown_inline(&redact_sensitive_audit_patterns(prompt, false));
        vec![markdown(format!("**› {clean_prompt}**\n<font color='grey'>{empty_placeholder}</font>"))]
    } else if input.cursor_question.is_some() {
        Vec::new()
    } else {
        vec![markdown(format!("<font color='grey'>{empty_placeholder}</font>"))]
    };

    if let Some(question) = &input.cursor_question {
        if !input.is_sealed && input.allow_inbound_control && !input.block_id.is_empty() {
            elements.extend(make_cursor_question_elements(question, &input.block_id));
        }
    }

    let cleaned_tab = clean_card_subtitle(&input.tab_title, agent_name);
    let resolved_subtitle = if cleaned_tab.is_empty() { input.display_path.clone() } else { cleaned_tab };

    let card = make_card_shell(
        agent_name,
        &tag_text,
        tag_color,
        &escape_markdown_inline(&resolved_subtitle),
        &summary,
        input.footer.as_deref(),
        input.mention_open_id.as_deref(),
        MAX_HEADER_TITLE_LENGTH,
        elements,
    );
    enforce_encoded_byte_budget(card, MAX_ENCODED_CARD_BYTES)
}

/// `buildTerminalSegmentCardObject`.
pub fn build_terminal_segment_card_object(input: &TerminalSegmentCardInput) -> Value {
    make_terminal_segment_card(input).to_json_value()
}

/// `buildTerminalSegmentCardData`: the card as sent to Feishu.
pub fn build_terminal_segment_card_data(input: &TerminalSegmentCardInput) -> String {
    make_terminal_segment_card(input).encoded()
}

// MARK: - 30 KB guard

const TRIM_NOTE: &str = "<font color='grey'>… (trimmed to fit Feishu 30 KB card limit)</font>";

/// Keeps the encoded card within `max_bytes` (`enforceEncodedByteBudget`): untouched when it
/// already fits; otherwise tool panel bodies are cut first (titles and prose kept), then the
/// largest body markdown on line boundaries with balanced code fences, and as a last resort
/// trailing elements other than the mention and context footers are dropped. Budgets under
/// 2,048 bytes leave the card as it is.
pub fn enforce_encoded_byte_budget(card: FeishuCard20, max_bytes: usize) -> FeishuCard20 {
    if max_bytes < 2_048 {
        return card;
    }
    let mut working = card;
    if working.encoded().len() <= max_bytes {
        return working;
    }

    let panel_ellipsis = format!("\n{TRIM_NOTE}");
    let body_ellipsis = format!("\n\n{TRIM_NOTE}");
    let min_kept = 64usize;
    let min_panel_target_bytes = min_kept + panel_ellipsis.len() + 32;
    let min_body_target_bytes = min_kept + body_ellipsis.len() + 32;

    // Pass 1: compact collapsible tool panel bodies so narrative replies stay intact.
    for _ in 0..24 {
        let current_size = working.encoded().len();
        if current_size <= max_bytes {
            return working;
        }
        let overflow = current_size - max_bytes;
        let mut target: Option<(usize, usize, usize)> = None;
        for (elem_idx, element) in working.body.elements.iter().enumerate() {
            let Element::CollapsiblePanel(panel) = element else { continue };
            for (sub_idx, sub) in panel.elements.iter().enumerate() {
                let Element::Markdown(md) = sub else { continue };
                let len = md.content.len();
                if len <= min_panel_target_bytes {
                    continue;
                }
                if target.is_none_or(|(_, _, best)| len > best) {
                    target = Some((elem_idx, sub_idx, len));
                }
            }
        }
        let Some((elem_idx, sub_idx, _)) = target else { break };
        let Element::CollapsiblePanel(panel) = &mut working.body.elements[elem_idx] else { break };
        let Element::Markdown(md) = &mut panel.elements[sub_idx] else { break };
        let len = md.content.len();
        let trim_bytes = (overflow + panel_ellipsis.len() + 64).max(len / 3);
        let desired = min_kept.max(len.saturating_sub(trim_bytes));
        let trimmed = trim_markdown_utf8_prefix(&md.content, desired) + &panel_ellipsis;
        if trimmed == md.content {
            break;
        }
        md.content = trimmed;
    }

    // Pass 2: still too large (e.g. an unsegmented 40 KB prose blob): trim the largest body markdown.
    for _ in 0..24 {
        let current_size = working.encoded().len();
        if current_size <= max_bytes {
            return working;
        }
        let overflow = current_size - max_bytes;
        let mut target: Option<(usize, usize)> = None;
        for (elem_idx, element) in working.body.elements.iter().enumerate().skip(1) {
            let Element::Markdown(md) = element else { continue };
            if md.element_id.as_deref() == Some(MENTION_FOOTER_ELEMENT_ID) {
                continue;
            }
            let len = md.content.len();
            if len <= min_body_target_bytes {
                continue;
            }
            if target.is_none_or(|(_, best)| len > best) {
                target = Some((elem_idx, len));
            }
        }
        let Some((elem_idx, _)) = target else { break };
        let Element::Markdown(md) = &mut working.body.elements[elem_idx] else { break };
        let len = md.content.len();
        let trim_bytes = (overflow + body_ellipsis.len() + 128).max(len / 4);
        let desired = min_kept.max(len.saturating_sub(trim_bytes));
        let trimmed = trim_markdown_utf8_prefix(&md.content, desired) + &body_ellipsis;
        if trimmed == md.content {
            break;
        }
        md.content = trimmed;
    }

    // Pass 3: drop trailing elements other than the header and the footers.
    while working.encoded().len() > max_bytes {
        let drop_idx = (1..working.body.elements.len()).rev().find(|&idx| match &working.body.elements[idx] {
            Element::Markdown(md) => md.element_id.as_deref() != Some(MENTION_FOOTER_ELEMENT_ID),
            Element::ColumnSet(cs) => cs.background_style.as_deref() != Some("grey-50"),
            _ => true,
        });
        let Some(idx) = drop_idx else { break };
        working.body.elements.remove(idx);
    }
    working
}

/// The start of `text` within `max_bytes` UTF-8 bytes, cut at a newline when that keeps at least
/// 60% of the budget, trimmed, with an open code fence closed (`trimMarkdownUTF8Prefix`).
pub fn trim_markdown_utf8_prefix(text: &str, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return close_unbalanced_code_fence(text);
    }
    let mut cut = 0usize;
    let mut last_newline: Option<usize> = None;
    for (idx, ch) in text.char_indices() {
        if idx + ch.len_utf8() > max_bytes {
            break;
        }
        if ch == '\n' {
            last_newline = Some(idx);
        }
        cut = idx + ch.len_utf8();
    }
    let chosen = match last_newline {
        Some(nl) if nl >= (max_bytes * 3) / 5 => nl,
        _ => cut,
    };
    close_unbalanced_code_fence(text[..chosen].trim())
}

// MARK: - Card body

/// Thinking blocks reduced to their substantive lines; thinking with none is dropped
/// (`normalizeVisibleItemsForDisplay`).
pub fn normalize_visible_items_for_display(items: Vec<CoalescedItem>) -> Vec<CoalescedItem> {
    items
        .into_iter()
        .filter_map(|item| match item {
            CoalescedItem::Block(mut block) if block.category == OutputCategory::Thinking => {
                let substantive = substantive_thinking_lines(&block);
                if substantive.is_empty() {
                    None
                } else {
                    block.lines = substantive;
                    Some(CoalescedItem::Block(block))
                }
            }
            other => Some(other),
        })
        .collect()
}

/// The card's notification preview (`buildCardPreviewSummary`): `<agent>: <line>` from the last
/// reply line, else the last tool batch title, thinking summary, prompt, code line, the pending
/// prompt, or the placeholder, at most 160 characters.
pub fn build_card_preview_summary(
    agent_name: &str,
    visible_items: &[CoalescedItem],
    fallback_prompt: Option<&str>,
    empty_placeholder: &str,
) -> String {
    let mut last_narrative: Option<String> = None;
    let mut last_fenced_code_line: Option<String> = None;
    let mut last_tool_summary: Option<String> = None;
    let mut last_thinking_summary: Option<String> = None;
    let mut last_user_prompt: Option<String> = None;

    for item in visible_items {
        match item {
            CoalescedItem::Block(block) => match block.category {
                OutputCategory::Narrative | OutputCategory::InteractivePrompt => {
                    let mut in_code_fence = false;
                    for raw in &block.lines {
                        let stripped = strip_outer_vertical_box_bars(raw);
                        let candidate = trim_ws(&stripped);
                        if candidate.starts_with("```") || candidate.starts_with("~~~") {
                            in_code_fence = !in_code_fence;
                            continue;
                        }
                        if candidate.is_empty() || is_card_divider_line(candidate) || is_box_frame_border_line(candidate) {
                            continue;
                        }
                        if in_code_fence {
                            last_fenced_code_line = Some(candidate.to_string());
                        } else {
                            last_narrative = Some(candidate.to_string());
                        }
                    }
                }
                OutputCategory::Thinking => {
                    for raw in substantive_thinking_lines(block) {
                        let candidate = trim_ws(&raw);
                        if !candidate.is_empty() {
                            last_thinking_summary = Some(candidate.to_string());
                        }
                    }
                }
                OutputCategory::UserPrompt => {
                    if let Some(first) = block.lines.first() {
                        let normalized = normalize_prompt_first_line(first);
                        let body = normalized.strip_prefix("› ").unwrap_or(&normalized);
                        if !body.is_empty() {
                            last_user_prompt = Some(body.to_string());
                        }
                    }
                }
                OutputCategory::StartupBanner
                | OutputCategory::TimingMeta
                | OutputCategory::ChromeNoise
                | OutputCategory::ToolCall => {}
            },
            CoalescedItem::ToolBatch { folded_title, .. } => {
                let clean = folded_title.trim();
                if !clean.is_empty() {
                    last_tool_summary = Some(clean.to_string());
                }
            }
        }
    }

    let preview = last_narrative
        .or(last_tool_summary)
        .or(last_thinking_summary)
        .or(last_user_prompt)
        .or(last_fenced_code_line)
        .unwrap_or_else(|| match fallback_prompt.map(str::trim).filter(|p| !p.is_empty()) {
            Some(prompt) => redact_sensitive_audit_patterns(prompt, false),
            None => empty_placeholder.to_string(),
        });
    format!("{agent_name}: {}", truncate_inline(&preview, 160))
}

/// The body elements for terminal text, classified with `display_options`
/// (`makeDirectTerminalBodyElements(_:displayOptions:)`).
pub fn make_direct_terminal_body_elements(terminal_text: &str, display_options: &OutputDisplayOptions) -> Vec<Value> {
    let raw_lines: Vec<String> = terminal_text.split('\n').map(String::from).collect();
    let classified = display_options.classify(&raw_lines);
    let visible = normalize_visible_items_for_display(classified.coalesced_items_hiding(&display_options.hidden_categories()));
    make_direct_terminal_body_elements_from_items(&visible, &l("(Waiting for agent terminal output…)"))
}

/// The body elements for visible items (`makeDirectTerminalBodyElements(from:emptyPlaceholder:)`).
pub fn make_direct_terminal_body_elements_from_items(visible_items: &[CoalescedItem], empty_placeholder: &str) -> Vec<Value> {
    make_direct_terminal_body_card_elements(visible_items, empty_placeholder)
        .iter()
        .map(Element::to_json_value)
        .collect()
}

/// Visible items as native Card 2.0 elements in order: markdown for banners, prompts, replies and
/// thinking, one collapsed panel per tool batch (`makeDirectTerminalBodyCardElements`).
pub fn make_direct_terminal_body_card_elements(visible_items: &[CoalescedItem], empty_placeholder: &str) -> Vec<Element> {
    let placeholder = || vec![markdown(format!("<font color='grey'>{empty_placeholder}</font>"))];
    if visible_items.is_empty() {
        return placeholder();
    }

    let mut elements: Vec<Element> = Vec::new();
    let mut pending_markdown: Vec<String> = Vec::new();
    let mut banner_buffer: Vec<String> = Vec::new();

    fn flush_banner(banner_buffer: &mut Vec<String>, pending_markdown: &mut Vec<String>) {
        if banner_buffer.is_empty() {
            return;
        }
        let sanitized: Vec<String> = banner_buffer
            .iter()
            .take(4)
            .filter_map(|line| {
                let unboxed = strip_outer_vertical_box_bars(line);
                (!unboxed.is_empty()).then(|| sanitize_banner_item(&unboxed))
            })
            .collect();
        banner_buffer.clear();
        if !sanitized.is_empty() {
            pending_markdown.push(format!("<font color='grey'>{}</font>", sanitized.join(" · ")));
        }
    }

    fn flush_markdown(banner_buffer: &mut Vec<String>, pending_markdown: &mut Vec<String>, elements: &mut Vec<Element>) {
        flush_banner(banner_buffer, pending_markdown);
        if pending_markdown.is_empty() {
            return;
        }
        let joined = close_unbalanced_code_fence(&pending_markdown.join("\n\n"));
        pending_markdown.clear();
        if !joined.trim().is_empty() {
            elements.push(markdown(joined));
        }
    }

    for item in visible_items {
        match item {
            CoalescedItem::Block(block) => match block.category {
                OutputCategory::StartupBanner => banner_buffer.extend(block.lines.iter().cloned()),
                OutputCategory::UserPrompt => {
                    flush_banner(&mut banner_buffer, &mut pending_markdown);
                    if let Some(raw_first) = block.lines.first() {
                        let normalized = normalize_prompt_first_line(raw_first);
                        if !normalized.is_empty() {
                            let body = if let Some(rest) = normalized.strip_prefix("› ") {
                                rest
                            } else if normalized == "›" {
                                ""
                            } else {
                                normalized.as_str()
                            };
                            if body.is_empty() {
                                pending_markdown.push("›".into());
                            } else {
                                pending_markdown.push(format!("**› {}**", escape_markdown_inline(body)));
                            }
                        }
                    }
                }
                OutputCategory::Narrative | OutputCategory::InteractivePrompt => {
                    flush_banner(&mut banner_buffer, &mut pending_markdown);
                    let formatted = format_direct_block_lines(&block.lines);
                    if !formatted.is_empty() {
                        pending_markdown.push(formatted);
                    }
                }
                OutputCategory::Thinking => {
                    flush_banner(&mut banner_buffer, &mut pending_markdown);
                    let formatted = format_direct_block_lines(&substantive_thinking_lines(block));
                    if !formatted.is_empty() {
                        pending_markdown.push(formatted);
                    }
                }
                OutputCategory::TimingMeta | OutputCategory::ChromeNoise | OutputCategory::ToolCall => {}
            },
            CoalescedItem::ToolBatch { blocks, folded_title, .. } => {
                flush_markdown(&mut banner_buffer, &mut pending_markdown, &mut elements);
                let panel_content = format_tool_batch_markdown(blocks);
                if panel_content.is_empty() {
                    continue;
                }
                elements.push(make_collapsible_tool_panel_element(folded_title, &panel_content, "2px 16px 4px 16px"));
            }
        }
    }
    flush_markdown(&mut banner_buffer, &mut pending_markdown, &mut elements);

    if elements.is_empty() {
        placeholder()
    } else {
        elements
    }
}

/// A collapsed grey panel titled `title` with `content_markdown` inside
/// (`makeCollapsibleToolPanelElement`; the Swift's default margin is `2px 16px 4px 16px`).
pub fn make_collapsible_tool_panel_element(title: &str, content_markdown: &str, margin: &str) -> Element {
    let mut inner = MarkdownElement::new(content_markdown, "0px");
    inner.text_size = "notation".into();
    Element::CollapsiblePanel(CollapsiblePanelElement {
        tag: "collapsible_panel".into(),
        expanded: false,
        vertical_spacing: "4px".into(),
        padding: "6px 10px 6px 10px".into(),
        margin: margin.into(),
        header: CollapsibleHeader {
            title: MarkdownTitle {
                tag: "markdown".into(),
                content: format!("<font color='grey'>{}</font>", escape_markdown_inline(title)),
            },
            vertical_align: "center".into(),
            padding: "2px 4px 2px 4px".into(),
            icon: StandardIcon {
                tag: "standard_icon".into(),
                token: "down-small-ccm_outlined".into(),
                color: "grey".into(),
                size: "14px 14px".into(),
            },
            icon_position: "right".into(),
            icon_expanded_angle: -180,
        },
        border: Border { color: "grey".into(), corner_radius: "6px".into() },
        elements: vec![Element::Markdown(inner)],
    })
}

/// A fence marker (```` ``` ```` or `~~~`, at least three) opening `trimmed`.
fn fence_marker(trimmed: &str) -> String {
    let marker_char = if trimmed.starts_with("```") { '`' } else { '~' };
    let run = trimmed.chars().take_while(|&c| c == marker_char).count();
    marker_char.to_string().repeat(run.max(3))
}

fn leading_spaces(line: &str) -> usize {
    line.chars().take_while(|&c| c == ' ').count()
}

/// A tool batch's panel body: each call's header as `▸ \`call\``, result lines in grey `↳`, code
/// fences unindented and closed (`formatToolBatchMarkdown`).
pub fn format_tool_batch_markdown(tool_blocks: &[ClassifiedBlock]) -> String {
    const EXPLICIT_MARKERS: [&str; 9] = ["⏺", "●", "• ", "✓ ", "✗ ", "▸ ", "⚙ ", "🔧 ", "→ "];
    let mut out: Vec<String> = Vec::new();

    for block in tool_blocks {
        let mut in_code_fence = false;
        let mut active_fence = "```".to_string();
        let mut fence_indent = 0usize;

        for (idx, line) in block.lines.iter().enumerate() {
            let trimmed = trim_ws(line);
            if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
                let marker = fence_marker(trimmed);
                if !in_code_fence {
                    in_code_fence = true;
                    active_fence = marker;
                    fence_indent = leading_spaces(line);
                    out.push(trimmed.to_string());
                } else if trimmed.starts_with(active_fence.as_str()) {
                    in_code_fence = false;
                    fence_indent = 0;
                    out.push(trimmed.to_string());
                } else {
                    out.push(unindent_code_fence_line(line, fence_indent));
                }
                continue;
            }
            if in_code_fence {
                out.push(unindent_code_fence_line(line, fence_indent));
                continue;
            }
            if is_box_frame_border_line(trimmed) || is_card_divider_line(trimmed) {
                continue;
            }

            if idx == 0 {
                let direct = format_direct_card_line(line);
                if direct.starts_with("▸ ") {
                    out.push(direct);
                    continue;
                }
                let mut matched_prefix = false;
                if let Some(prefix) = EXPLICIT_MARKERS.iter().find(|p| trimmed.starts_with(*p)) {
                    let body = trim_ws(&trimmed[prefix.len()..]);
                    if !body.is_empty() {
                        out.push(format!("▸ {}", inline_code_span(body)));
                        matched_prefix = true;
                    }
                }
                if !matched_prefix && !trimmed.is_empty() {
                    out.push(format!("▸ {}", inline_code_span(trimmed)));
                }
            } else {
                let formatted = format_direct_card_line(line);
                if !formatted.is_empty() {
                    out.push(formatted);
                }
            }
        }
        if in_code_fence {
            out.push(active_fence);
        }
    }
    close_unbalanced_code_fence(&out.join("\n"))
}

/// A reply or thinking block as card markdown: each line through `format_direct_card_line`,
/// blank lines around code fences, frame borders and dividers dropped (`formatDirectBlockLines`).
pub fn format_direct_block_lines(raw_lines: &[String]) -> String {
    let mut section: Vec<String> = Vec::new();
    let mut in_code_fence = false;
    let mut active_fence = "```".to_string();
    let mut fence_indent = 0usize;
    let mut need_blank_after_fence = false;

    for line in raw_lines {
        let trimmed = trim_ws(line);
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            let marker = fence_marker(trimmed);
            if !in_code_fence {
                if section.last().is_some_and(|last| !trim_ws(last).is_empty()) {
                    section.push(String::new());
                }
                in_code_fence = true;
                active_fence = marker;
                fence_indent = leading_spaces(line);
                need_blank_after_fence = false;
                section.push(trimmed.to_string());
            } else if trimmed.starts_with(active_fence.as_str()) {
                in_code_fence = false;
                fence_indent = 0;
                section.push(trimmed.to_string());
                need_blank_after_fence = true;
            } else {
                section.push(unindent_code_fence_line(line, fence_indent));
            }
            continue;
        }
        if in_code_fence {
            section.push(unindent_code_fence_line(line, fence_indent));
            continue;
        }
        if is_box_frame_border_line(trimmed) || is_card_divider_line(trimmed) {
            continue;
        }
        if need_blank_after_fence {
            if !trimmed.is_empty() {
                section.push(String::new());
            }
            need_blank_after_fence = false;
        }
        let formatted = format_direct_card_line(line);
        if formatted.is_empty() {
            if section.last().is_some_and(|last| !last.is_empty()) {
                section.push(String::new());
            }
        } else {
            section.push(formatted);
        }
    }
    if in_code_fence {
        section.push(active_fence);
    }

    let mut start = 0;
    let mut end = section.len();
    while start < end && trim_ws(&section[start]).is_empty() {
        start += 1;
    }
    while end > start && trim_ws(&section[end - 1]).is_empty() {
        end -= 1;
    }
    if start >= end {
        return String::new();
    }
    close_unbalanced_code_fence(&section[start..end].join("\n"))
}

/// A startup banner row for the grey banner line, with a leading `>` shown as `›`
/// (`sanitizeBannerItem`).
pub fn sanitize_banner_item(raw: &str) -> String {
    let text = trim_ws(raw);
    match text.strip_prefix('>') {
        Some(rest) => escape_markdown_inline(&format!("›{rest}")),
        None => escape_markdown_inline(text),
    }
}

/// `raw` trimmed, without a leading and a trailing `│`/`┃` (`stripOuterVerticalBoxBars`).
pub fn strip_outer_vertical_box_bars(raw: &str) -> String {
    let mut inner = trim_ws(raw);
    if let Some(rest) = inner.strip_prefix(['│', '┃']) {
        inner = trim_ws(rest);
    }
    if let Some(rest) = inner.strip_suffix(['│', '┃']) {
        inner = trim_ws(rest);
    }
    inner.to_string()
}

/// `line` with at most `max_spaces` leading spaces removed (`unindentCodeFenceLine`).
pub fn unindent_code_fence_line(line: &str, max_spaces: usize) -> String {
    let removed = line.bytes().take(max_spaces).take_while(|&b| b == b' ').count();
    line[removed..].to_string()
}

/// `text` as an inline code span whose backtick fence is longer than any run inside it
/// (`inlineCodeSpan`).
pub fn inline_code_span(text: &str) -> String {
    let mut max_run = 0;
    let mut current = 0;
    for ch in text.chars() {
        if ch == '`' {
            current += 1;
            max_run = max_run.max(current);
        } else {
            current = 0;
        }
    }
    let ticks = "`".repeat(max_run + 1);
    let pad = if text.starts_with('`') || text.ends_with('`') { " " } else { "" };
    format!("{ticks}{pad}{text}{pad}{ticks}")
}

fn worked_duration_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"(?i)^[✻✳·•\s]*(?:Worked|Cooked|Baked|Churned|Brewed|Crunched|Sautéed|Thought)\s+for\s+\d+")
            .expect("static regex")
    })
}

fn indented_menu_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^(?:[❯>▶*\-]\s*)?[0-9]+[\.\)]\s").expect("static regex"))
}

/// One terminal line as card markdown (`formatDirectCardLine`): prompts as bold `›` (never a
/// blockquote), `⏺`/`●` replies as `•` or tool calls as `▸ \`call\``, tree sub-lines as grey `↳`,
/// boxed callouts with a grey bar, thinking summaries and turn timings in grey, indentation as
/// non-breaking spaces.
pub fn format_direct_card_line(line: &str) -> String {
    let trimmed = trim_ws(line);
    if trimmed.is_empty() {
        return String::new();
    }
    let indented = line.starts_with(' ') || line.starts_with('\t');

    // 1. Prompt lines and `>_` logos: never a CommonMark `>` blockquote.
    if !indented {
        for marker in ['>', '❯', '›'] {
            if let Some(rest) = line.strip_prefix(marker) {
                if rest.starts_with(' ') {
                    let rest = trim_ws(rest);
                    return if rest.is_empty() { "›".into() } else { format!("**› {rest}**") };
                }
            }
        }
        if trimmed == ">" || trimmed == "❯" || trimmed == "›" {
            return "›".into();
        }
        if let Some(rest) = line.strip_prefix('>') {
            return format!("›{rest}");
        }
    } else if let Some(after) = trimmed.strip_prefix('>') {
        let leading = line.chars().take_while(|&c| c == ' ' || c == '\t').count();
        let nbsp = "\u{00A0}".repeat(leading.min(8));
        if let Some(rest) = trimmed.strip_prefix("> ") {
            return format!("{nbsp}› {}", trim_ws(rest));
        }
        return format!("{nbsp}›{after}");
    }

    // 2. Top-level Claude Code / Antigravity `⏺` or `●` markers.
    if !indented {
        if let Some(rest) = line.strip_prefix('⏺').or_else(|| line.strip_prefix('●')) {
            let rest = trim_ws(rest);
            if rest.is_empty() {
                return String::new();
            }
            if is_tool_header_body(rest) {
                return format!("▸ {}", inline_code_span(rest));
            }
            return format!("• {rest}");
        }
    }

    // 3. Tool result tree sub-lines (`⎿  Read 120 lines`) as muted `↳ …`.
    if trimmed.starts_with('⎿') || trimmed.starts_with('└') || trimmed.starts_with('├') {
        if let Some(m) = tree_subline_regex().find(trimmed) {
            let sub = trim_ws(&trimmed[m.end()..]);
            return if sub.is_empty() {
                String::new()
            } else {
                format!("<font color='grey'>↳ {}</font>", escape_markdown_inline(sub))
            };
        }
    }

    // 4. Boxed / left-bordered TUI callouts (`│ … │`, `┃ …`).
    if trimmed.starts_with('│') || trimmed.starts_with('┃') {
        let inner = strip_outer_vertical_box_bars(trimmed);
        if inner.is_empty() {
            return String::new();
        }
        let safe_inner = match inner.strip_prefix('>') {
            Some(rest) => format!("›{rest}"),
            None => inner,
        };
        return format!("<font color='grey'>▎</font> {safe_inner}");
    }

    // 5. Track A thinking summaries (`  💭 <summary>`) as grey prose.
    if line.starts_with("  ") || line.starts_with('\t') {
        if let Some(rest) = trimmed.strip_prefix("💭 ") {
            let summary = trim_ws(rest);
            if summary.is_empty() {
                return String::new();
            }
            return format!("<font color='grey'>💭 {}</font>", escape_markdown_inline(summary));
        }
    }

    // 6. Turn duration / completion stamps.
    if worked_duration_regex().is_match(trimmed) {
        return format!("<font color='grey'>{}</font>", escape_markdown_inline(trimmed));
    }

    // 7. Indentation.
    let mut space_equivalent = 0usize;
    let mut content_start = 0usize;
    for (idx, ch) in line.char_indices() {
        match ch {
            ' ' => space_equivalent += 1,
            '\t' => space_equivalent += 4,
            _ => {
                content_start = idx;
                break;
            }
        }
        content_start = idx + ch.len_utf8();
    }
    if space_equivalent >= 4 {
        return "\u{00A0}".repeat(space_equivalent.min(16)) + &line[content_start..];
    }
    if space_equivalent > 0 {
        if indented_menu_regex().is_match(trimmed)
            || trimmed.starts_with("- ")
            || trimmed.starts_with("* ")
            || trimmed.starts_with("+ ")
        {
            return "\u{00A0}".repeat(space_equivalent) + trimmed;
        }
        return trimmed.to_string();
    }
    line.to_string()
}

const BOX_CORNER_CHARS: &str = "╭╮╰╯┌┐└┘├┤┬┴┼";
const BOX_FRAME_CHARS: &str = "─━═┄┈╴╶╭╮╰╯┌┐└┘├┤┬┴┼-";
const CARD_DIVIDER_RULE_CHARS: &str = "─━═┄┈╴╶-";

/// A box frame row (`╭──╮`, `└──┘`) of at least six characters (`isBoxFrameBorderLine`).
pub fn is_box_frame_border_line(trimmed: &str) -> bool {
    trimmed.chars().count() >= 6
        && trimmed.chars().any(|c| BOX_CORNER_CHARS.contains(c))
        && trimmed.chars().all(|c| BOX_FRAME_CHARS.contains(c))
}

/// A horizontal rule of at least twelve characters (`isCardDividerLine`).
pub fn is_card_divider_line(trimmed: &str) -> bool {
    trimmed.chars().count() >= 12 && trimmed.chars().all(|c| CARD_DIVIDER_RULE_CHARS.contains(c))
}

// MARK: - Redaction, fences

/// Visible items with secrets and e-mail addresses masked, block lines joined first so a
/// multi-line PEM key is caught whole (`redactVisibleItems`).
pub fn redact_visible_items(items: &[CoalescedItem]) -> Vec<CoalescedItem> {
    fn redact_tool(tool: &ClassifiedToolSummary) -> ClassifiedToolSummary {
        ClassifiedToolSummary {
            name: tool.name.clone(),
            detail: redact_sensitive_audit_patterns(&tool.detail, false),
            source_line: redact_sensitive_audit_patterns(&tool.source_line, false),
        }
    }
    fn redact_block(input: &ClassifiedBlock) -> ClassifiedBlock {
        let mut block = input.clone();
        if !block.lines.is_empty() {
            let redacted = redact_sensitive_audit_patterns(&block.lines.join("\n"), false);
            block.lines = redacted.split('\n').map(String::from).collect();
        }
        block.tool_summary = block.tool_summary.as_ref().map(redact_tool);
        block
    }
    items
        .iter()
        .map(|item| match item {
            CoalescedItem::Block(block) => CoalescedItem::Block(redact_block(block)),
            CoalescedItem::ToolBatch { tools, blocks, folded_title } => CoalescedItem::ToolBatch {
                tools: tools.iter().map(redact_tool).collect(),
                blocks: blocks.iter().map(redact_block).collect(),
                folded_title: redact_sensitive_audit_patterns(folded_title, false),
            },
        })
        .collect()
}

/// `terminal_text` in a code block whose backtick fence is longer than any run inside it
/// (`wrapTerminalCodeBlock`; the Swift's default language is `text`).
pub fn wrap_terminal_code_block(terminal_text: &str, language: &str) -> String {
    let mut max_run = 0;
    let mut current = 0;
    for ch in terminal_text.chars() {
        if ch == '`' {
            current += 1;
            max_run = max_run.max(current);
        } else {
            current = 0;
        }
    }
    let fence = "`".repeat((max_run + 1).max(3));
    format!("{fence}{language}\n{terminal_text}\n{fence}")
}

/// `markdown` with a closing ```` ``` ```` added when it has an odd number of fences
/// (`closeUnbalancedCodeFence`).
pub fn close_unbalanced_code_fence(markdown: &str) -> String {
    let fences = markdown.split(is_newline).filter(|line| trim_ws(line).starts_with("```")).count();
    if fences % 2 != 0 {
        format!("{markdown}\n```")
    } else {
        markdown.to_string()
    }
}

// MARK: - Cursor AskQuestion form

/// Cursor's AskQuestion as card controls (`makeCursorQuestionElements`): a button per option and
/// a custom-answer form for single choice, or checkboxes with a custom answer in one form for
/// multiple choice, plus Skip (`Esc`).
pub fn make_cursor_question_elements(question: &CursorPendingQuestion, block_id: &str) -> Vec<Element> {
    let mut out: Vec<Element> = Vec::new();
    let clean_title = escape_markdown_inline(&redact_sensitive_audit_patterns(&question.title, false));
    let clean_prompt = escape_markdown_inline(&redact_sensitive_audit_patterns(&question.prompt, false));
    let step_badge = if question.total_questions > 1 {
        format!(" ({}/{})", question.question_index + 1, question.total_questions)
    } else {
        String::new()
    };
    let multi_badge = if question.allow_multiple { " · 可多选" } else { "" };
    out.push(make_markdown_element(
        format!("**❓ {clean_title}{step_badge}**<font color='grey'>{multi_badge}</font>\n{clean_prompt}"),
        "8px 16px 4px 16px",
    ));

    let option_count = question.options.len().to_string();
    let base_value = callback_value(&[
        ("block_id", block_id),
        ("question_id", &question.id),
        ("multi_select", if question.allow_multiple { "1" } else { "0" }),
        ("option_count", &option_count),
    ]);
    let has_next = question.question_index + 1 < question.total_questions;
    let placeholder = l("Or type a custom answer / alternative instruction…");

    if question.allow_multiple {
        let mut form_elements: Vec<Element> = question
            .options
            .iter()
            .enumerate()
            .map(|(idx, opt)| {
                make_checker_element(
                    &format!("opt_{idx}"),
                    &format!("{}. {}", idx + 1, redact_sensitive_audit_patterns(&opt.label, false)),
                    opt.is_selected,
                    "2px 0px 2px 0px",
                )
            })
            .collect();
        form_elements.push(make_input_element(
            "custom_answer",
            &placeholder,
            false,
            Some(&question.other_text),
            "6px 0px 4px 0px",
        ));
        let mut submit = base_value.clone();
        submit.insert("op".into(), "cursor_question_submit".into());
        form_elements.push(Element::Button(make_button_element(
            if has_next { "下一题" } else { "提交回答" },
            "primary",
            submit,
            Some("cursor_q_submit_btn"),
            Some("submit"),
            "fill",
            "medium",
            "6px 0px 0px 0px",
        )));
        out.push(make_form_element("cursor_q_multi_form", form_elements, "4px 16px 0px 16px"));
    } else {
        for (idx, opt) in question.options.iter().enumerate() {
            let mut pick = base_value.clone();
            pick.insert("op".into(), "cursor_question_pick".into());
            pick.insert("option_index".into(), idx.to_string());
            let label = truncate_inline(
                &format!("{}. {}", idx + 1, redact_sensitive_audit_patterns(&opt.label, false)),
                72,
            );
            out.push(Element::Button(make_button_element(
                &label,
                if idx == 0 { "primary" } else { "default" },
                pick,
                None,
                None,
                "fill",
                "medium",
                "4px 16px 0px 16px",
            )));
        }
        let mut custom_submit = base_value.clone();
        custom_submit.insert("op".into(), "cursor_question_submit".into());
        let custom_form = vec![
            make_input_element("custom_answer", &placeholder, false, Some(&question.other_text), "2px 0px 4px 0px"),
            Element::Button(make_button_element(
                if has_next { "发送自定义回答（下一题）" } else { "发送自定义回答" },
                "default",
                custom_submit,
                Some("cursor_q_custom_submit_btn"),
                Some("submit"),
                "fill",
                "small",
                "2px 0px 0px 0px",
            )),
        ];
        out.push(make_form_element("cursor_q_custom_form", custom_form, "6px 16px 0px 16px"));
    }

    let mut skip = base_value;
    skip.insert("op".into(), "cursor_question_pick".into());
    skip.insert("option_index".into(), "skip".into());
    out.push(Element::Button(make_button_element(
        "跳过 (Esc)",
        "default",
        skip,
        None,
        None,
        "fill",
        "small",
        "4px 16px 4px 16px",
    )));
    out
}

// MARK: - Text helpers

fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// `trimmingCharacters(in: .whitespaces)`: spaces and tabs, not line breaks.
pub(crate) fn trim_ws(s: &str) -> &str {
    s.trim_matches(|c: char| c.is_whitespace() && !is_newline(c))
}

/// `trimmingCharacters(in: .newlines)`.
fn trim_newlines(s: &str) -> &str {
    s.trim_matches(is_newline)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::classifier::{
        segment_classified_for_feishu_cards, segment_for_feishu_cards, SegmentOptions,
    };
    use crate::bridge::segmenter::DEFAULT_MAX_SEGMENT_BYTES;
    use crate::card20::make_markdown_element;

    const BLOCK_ID: &str = "block:11111111-2222-3333-4444-555555555555";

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

    fn tags(items: &[Value]) -> Vec<String> {
        items.iter().map(|e| e["tag"].as_str().unwrap_or_default().to_string()).collect()
    }

    fn content(value: &Value) -> String {
        value["content"].as_str().unwrap_or_default().to_string()
    }

    fn lines(raw: &[&str]) -> Vec<String> {
        raw.iter().map(|s| s.to_string()).collect()
    }

    fn segment(agent: &str, tab: &str, state: AgentActivityState, text: &str) -> TerminalSegmentCardInput {
        TerminalSegmentCardInput {
            agent_name: agent.into(),
            tab_title: tab.into(),
            display_path: "~/repos/Fugue".into(),
            activity_state: state,
            terminal_text: text.into(),
            ..Default::default()
        }
    }

    /// The parts of `assertValidFeishuCard20Root` that apply to cards built here.
    fn assert_valid_card20_root(card: &Value, name: &str, forbidden: &[&str]) {
        let root = card.as_object().expect("object");
        assert!(root.keys().all(|k| ["schema", "config", "body"].contains(&k.as_str())), "{name}");
        assert_eq!(card["schema"], "2.0", "{name}");
        assert_eq!(card["config"]["width_mode"], "fill", "{name}");
        assert_eq!(card["config"]["update_multi"], true, "{name}");
        let body = card["body"].as_object().expect("body");
        assert!(body
            .keys()
            .all(|k| ["direction", "horizontal_spacing", "vertical_spacing", "padding", "elements"].contains(&k.as_str())));
        assert!(!elements(card).is_empty(), "{name}");
        for tag in forbidden {
            assert!(!contains_tag(tag, card), "{name} must not contain {tag}");
        }
    }

    // MARK: Ported from FeishuBridgeTests

    /// FeishuBridgeTests.testAllFeishuCard20BuildersConformStrictlyToSchemaAndZeroFormPolicy (the
    /// code block fence).
    #[test]
    fn wrapped_terminal_text_gets_a_fence_longer_than_its_own_backticks() {
        let fenced = "⏺ Updated `FeishuBridgeCoordinator.swift`:\n```swift\nlet clean = 1\n```";
        let wrapped = wrap_terminal_code_block(fenced, "text");
        assert!(wrapped.starts_with("````text\n"));
        assert!(wrapped.ends_with("\n````"));
        assert_eq!(wrap_terminal_code_block("plain", "text"), "```text\nplain\n```");
    }

    /// FeishuBridgeTests.testAllFeishuCard20BuildersConformStrictlyToSchemaAndZeroFormPolicy (the
    /// segment cards).
    #[test]
    fn segment_cards_are_valid_card_2_0_without_forms_or_buttons_and_fold_tool_calls() {
        let fenced = "⏺ Updated `FeishuBridgeCoordinator.swift`:\n```swift\nlet clean = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: raw)\n```";
        let idle = build_terminal_segment_card_object(&TerminalSegmentCardInput {
            block_id: BLOCK_ID.into(),
            ..segment("Claude Code", "Fugue", AgentActivityState::Idle, "")
        });
        let blocked = build_terminal_segment_card_object(&TerminalSegmentCardInput {
            segment_index: 2,
            block_id: BLOCK_ID.into(),
            ..segment("Claude Code", "Fugue", AgentActivityState::Blocked, "Do you want to proceed? [Y/n]")
        });
        let working = build_terminal_segment_card_object(&TerminalSegmentCardInput {
            segment_index: 2,
            block_id: BLOCK_ID.into(),
            ..segment("Claude Code", "Fugue", AgentActivityState::Working, fenced)
        });
        let sealed = build_terminal_segment_card_object(&TerminalSegmentCardInput {
            is_sealed: true,
            block_id: BLOCK_ID.into(),
            ..segment("Codex", "Fugue", AgentActivityState::Done, "• Ran swift test --filter FeishuBridgeTests")
        });
        let with_mention = build_terminal_segment_card_object(&TerminalSegmentCardInput {
            block_id: BLOCK_ID.into(),
            mention_open_id: Some("ou_target_person".into()),
            ..segment("Claude Code", "Fugue", AgentActivityState::Done, "All tests passed.")
        });
        let forbidden = ["form", "input", "button", "select_static", "checker"];
        for (name, card) in [
            ("idle", &idle),
            ("blocked", &blocked),
            ("working", &working),
            ("sealed", &sealed),
            ("with_mention", &with_mention),
        ] {
            assert_valid_card20_root(card, name, &forbidden);
        }
        assert!(contains_tag("collapsible_panel", &working), "tool calls fold inside a collapsible panel");
        assert!(contains_tag("collapsible_panel", &sealed), "tool calls fold inside a collapsible panel when sealed");
    }

    /// FeishuBridgeTests.testAllFeishuCard20BuildersConformStrictlyToSchemaAndZeroFormPolicy (the
    /// Antigravity banner card). The cleaned lines are the ones the Swift test asserts.
    #[test]
    fn banner_card_masks_email_addresses_and_shows_prompts_bold_without_blockquotes() {
        let cleaned = "Antigravity CLI 1.5.5\ndemo.account@example.com (Google AI Ultra)\nGemini 4 Carbon (High)";
        let data = build_terminal_segment_card_data(&TerminalSegmentCardInput {
            agent_name: "Antigravity".into(),
            tab_title: "Antigravity".into(),
            display_path: "~/repos/Fugue".into(),
            terminal_text: format!(
                "{cleaned}\n────────────────────────────────────────\n> 你好\n\n  我是直接显示在卡片内的正文，不再包裹整卡灰底引用框。"
            ),
            ..Default::default()
        });
        assert!(!data.contains("demo.account@example.com"), "unmasked e-mail trips Feishu DLP 230028");
        assert!(data.contains("de***@example.com"));
        assert!(!data.contains("```text"), "the segment renders on the canvas, not in a text fence");
        assert!(!data.contains("\\n> "), "prompts must not become blockquotes");
        assert!(data.contains("**› 你好**"));
    }

    /// FeishuBridgeTests.testAllFeishuCard20BuildersConformStrictlyToSchemaAndZeroFormPolicy (the
    /// Codex and TRAE cards). The cleaned captures are written out here instead of going
    /// through the segmenter's cleaner.
    #[test]
    fn codex_and_trae_banners_never_become_blockquotes_and_timing_is_hidden() {
        let codex_clean = [
            "  >_ OpenAI Codex (v0.167.1)",
            "     ~/repos/Fugue",
            "  permissions: YOLO mode",
            "",
            "› test",
            "",
            "• 收到，工作正常。",
            "",
            "  Worked for 5s • 3:38 PM",
        ]
        .join("\n");
        let codex = build_terminal_segment_card_object(&segment("Codex", "Test | Fugue", AgentActivityState::Done, &codex_clean));
        let body = content(elements(&codex).last().unwrap());
        assert!(!body.contains(">_ OpenAI Codex"), "{body}");
        assert!(body.contains("›_ OpenAI Codex (v0.167.1)"), "{body}");
        assert!(body.contains("**› test**"), "{body}");
        assert!(body.contains("• 收到，工作正常。"), "{body}");
        assert!(!body.contains("Worked for 5s"), "{body}");

        let traex_clean = ["  >_ TRAE CLI (v0.214.1)", "     ~/repos/Fugue", "", "› 你好", "", "• 收到，TRAE CLI 正常。"].join("\n");
        let traex = build_terminal_segment_card_object(&segment("TRAE", "TRAE | Fugue", AgentActivityState::Done, &traex_clean));
        let body = content(elements(&traex).last().unwrap());
        assert!(body.contains("›_ TRAE CLI (v0.214.1)"), "{body}");
        assert!(body.contains("**› 你好**"), "{body}");
    }

    /// FeishuBridgeTests.testCardDisplaySanitizesNerdFontPUABlockArtMascotsDismissableToastsAndTypography
    /// (the card parts; the cleaned lines are the ones the Swift test asserts).
    #[test]
    fn splash_card_cleans_its_subtitle_and_shows_the_banner_on_one_grey_line() {
        let cleaned = "Antigravity CLI 1.5.6\ndemo.account@example.com (Google AI Ultra)\nGemini 4 Carbon (High)";
        let card = build_terminal_segment_card_object(&TerminalSegmentCardInput {
            agent_name: "Antigravity".into(),
            tab_title: "Test | Fugue | 01a1c98b-24ad-7ef3-979c-cb7e6...".into(),
            display_path: "~".into(),
            terminal_text: cleaned.into(),
            ..Default::default()
        });
        let items = elements(&card);
        let header = content(&items[0]);
        assert!(header.contains("Test · Fugue"), "{header}");
        assert!(!header.contains("01a1c98b"), "{header}");
        assert_eq!(
            content(items.last().unwrap()),
            "<font color='grey'>Antigravity CLI 1.5.6 · de***@example.com (Google AI Ultra) · Gemini 4 Carbon (High)</font>"
        );

        let rich_turn = [
            "⏺ Read(Sources/Fugue/FeishuDualTrackExtractor.swift)",
            "  ⎿  Read 120 lines",
            "╭────────────────────────────╮",
            "│ Plan: Clean card rendering │",
            "╰────────────────────────────╯",
            "⏺ Updated formatter:",
            "  ```swift",
            "  let ok = true",
            "  ```",
        ]
        .join("\n");
        let rich = make_direct_terminal_body_elements(&rich_turn, &OutputDisplayOptions::default());
        assert!(!rich.iter().any(|e| e["tag"] == "hr"), "box corners must not become dividers");
        assert_eq!(tags(&rich), ["collapsible_panel", "markdown"]);
        assert_eq!(rich[0]["expanded"], false);
        let title = rich[0]["header"]["title"]["content"].as_str().unwrap();
        assert!(title.contains("工具调用 ×1（Read）"), "{title}");
        let panel = content(&rich[0]["elements"][0]);
        assert!(panel.contains("▸ `Read(Sources/Fugue/FeishuDualTrackExtractor.swift)`"), "{panel}");
        assert!(panel.contains("<font color='grey'>↳ Read 120 lines</font>"), "{panel}");
        let reply = content(&rich[1]);
        assert!(reply.contains("<font color='grey'>▎</font> Plan: Clean card rendering"), "{reply}");
        assert!(reply.contains("• Updated formatter:\n\n```swift\nlet ok = true\n```"), "{reply}");
    }

    /// FeishuBridgeTests (the Claude Code turn in the clean-and-segment test): one turn renders
    /// as prompt and narration, the folded tool calls, then the answer with its code block.
    #[test]
    fn one_claude_turn_renders_markdown_then_a_collapsed_tool_panel_then_markdown() {
        let turn = [
            "> Analyze FocusTests.swift",
            "",
            "⏺ Let me inspect FocusTests.swift and WorkspaceWindow.swift first.",
            "",
            "⏺ Read(Tests/FugueTests/FocusTests.swift)",
            "  ⎿  Read 85 lines",
            "⏺ Grep(makeFirstResponder)",
            "  ⎿  Found 4 matches across 2 files",
            "",
            "⏺ Here is the root cause:",
            "  ```swift",
            "  // Inside fenced code block:",
            "  // ⏺ Bash(echo should not split inside code fence)",
            "  window.makeFirstResponder(surfaceView)",
            "  ```",
        ]
        .join("\n");
        let rendered = make_direct_terminal_body_elements(&turn, &OutputDisplayOptions::default());
        assert_eq!(tags(&rendered), ["markdown", "collapsible_panel", "markdown"]);
        assert_eq!(rendered[1]["expanded"], false);
    }

    // MARK: Ported from FeishuBridgeSyncTests

    /// FeishuBridgeSyncTests.testBotmuxStyleCompactMentionFooterTargetsSpecificRecipientAndStripsOnForward
    /// (the card parts).
    #[test]
    fn a_valid_mention_adds_a_compact_sent_to_footer_and_others_add_none() {
        let card = build_terminal_segment_card_object(&TerminalSegmentCardInput {
            mention_open_id: Some("ou_target_person".into()),
            ..segment("Claude Code", "Fugue", AgentActivityState::Done, "All tests passed.")
        });
        assert_valid_card20_root(&card, "TerminalSegmentCardWithMention", &[]);
        assert_eq!(card["body"]["padding"], "0px 0px 8px 0px");
        let items = elements(&card);
        let footer = items.last().unwrap();
        assert_eq!(footer["tag"], "markdown");
        assert_eq!(footer["element_id"], MENTION_FOOTER_ELEMENT_ID);
        assert_eq!(footer["text_size"], "notation");
        assert_eq!(content(footer), "<font color='grey'>发送给：<at id=ou_target_person></at></font>");

        let no_mention = build_terminal_segment_card_object(&TerminalSegmentCardInput {
            mention_open_id: Some("oc_group_not_a_user".into()),
            ..segment("Claude Code", "Fugue", AgentActivityState::Done, "Output")
        });
        assert!(!elements(&no_mention).iter().any(|e| e["element_id"] == MENTION_FOOTER_ELEMENT_ID));

        let data = build_terminal_segment_card_data(&TerminalSegmentCardInput {
            mention_open_id: Some("ou_target_person".into()),
            ..segment("Claude Code", "Fugue", AgentActivityState::Done, "All tests passed.")
        });
        assert!(data.contains("<at id=ou_target_person></at>"), "closing </at> must not escape its slash");
    }

    /// FeishuBridgeSyncTests.testCardSummaryExcludesThinkingFencesAndUsesSubstantiveNarrative.
    #[test]
    fn card_summary_skips_thinking_and_fences_and_keeps_the_narrative() {
        let text = "▸ Thought for 6s, 772 tokens\n● Read(Package.swift)\nThe working tree reflects an older commit (2043d8adbf) than the current HEAD and remote tracking branch. The deletion of several diagnostic scripts happened earlier.\n```swift\nlet x = 1\n```";
        let card = build_terminal_segment_card_object(&TerminalSegmentCardInput {
            block_id: BLOCK_ID.into(),
            ..segment("Antigravity CLI", "Fugue", AgentActivityState::Idle, text)
        });
        let summary = card["config"]["summary"]["content"].as_str().unwrap();
        assert!(!summary.contains("Thought for"), "{summary}");
        assert!(!summary.contains("772 tokens"), "{summary}");
        assert!(!summary.contains("```"), "{summary}");
        assert!(summary.contains("The deletion of several"), "{summary}");
        let items = elements(&card);
        assert!(items.len() >= 3);
        assert_eq!(items[1]["tag"], "collapsible_panel");
        assert_eq!(items[1]["expanded"], false);
        assert!(!card.to_string().contains("Thought for 6s"));

        let thinking_only = build_terminal_segment_card_object(&TerminalSegmentCardInput {
            pending_prompt: Some("检查为什么通知里有 Thought".into()),
            block_id: BLOCK_ID.into(),
            ..segment("Antigravity CLI", "Fugue", AgentActivityState::Working, "Thought for 6s, 772 tokens")
        });
        let summary = thinking_only["config"]["summary"]["content"].as_str().unwrap();
        assert!(!summary.contains("Thought for 6s"), "{summary}");
        assert!(summary.contains("检查为什么通知里有 Thought"), "{summary}");
    }

    // MARK: Ported from FeishuCardFooterTests

    /// FeishuCardFooterTests.testTerminalSegmentCardIncludesGrey50FooterAndPreservesItUnderBudget.
    #[test]
    fn a_footer_adds_a_grey_context_band_with_model_quota_and_timing() {
        let footer = "gpt-5.4 · ctx 12% (31.5k/272k) · 5h 35% (3h25m) · ⏱ 18s";
        let data = build_terminal_segment_card_data(&TerminalSegmentCardInput {
            agent_name: "Codex".into(),
            tab_title: "Fugue".into(),
            display_path: "~/Fugue".into(),
            terminal_text: "All checks green.".into(),
            footer: Some(footer.into()),
            ..Default::default()
        });
        assert!(data.contains("grey-50"));
        assert!(data.contains("gpt-5.4"));
        assert!(data.contains("5h 35% (3h25m)"));
        assert!(data.contains("⏱ 18s"));
    }

    // MARK: Ported from CursorAskQuestionFeishuTests

    fn cursor_question(allow_multiple: bool, labels: &[&str]) -> CursorPendingQuestion {
        CursorPendingQuestion {
            id: "q1".into(),
            title: "选择分支策略".into(),
            question_index: 0,
            total_questions: 2,
            prompt: "要怎么处理改动？".into(),
            allow_multiple,
            options: labels.iter().map(|l| CursorQuestionOption { label: l.to_string(), ..Default::default() }).collect(),
            ..Default::default()
        }
    }

    /// CursorAskQuestionFeishuTests.testFeishuCardBuilderRendersSingleSelectButtonsAndMultiSelectForm
    /// (questions written out as the Swift parser reads its screens).
    #[test]
    fn cursor_questions_render_buttons_for_single_choice_and_a_form_for_multiple_choice() {
        let single = build_terminal_segment_card_object(&TerminalSegmentCardInput {
            agent_name: "Cursor".into(),
            tab_title: "Fugue".into(),
            display_path: "~/repos/Fugue".into(),
            activity_state: AgentActivityState::Blocked,
            terminal_text: "请先确认策略".into(),
            block_id: "block:11111111-1111-1111-1111-111111111111".into(),
            cursor_question: Some(cursor_question(false, &["直接在现有工作树中修改", "新建独立 worktree"])),
            ..Default::default()
        })
        .to_string();
        assert!(single.contains("cursor_question_pick"));
        assert!(single.contains("cursor_question_submit"));
        assert!(single.contains("直接在现有工作树中修改"));
        assert!(single.contains("跳过 (Esc)"));

        let multi = build_terminal_segment_card_object(&TerminalSegmentCardInput {
            agent_name: "Cursor".into(),
            tab_title: "Fugue".into(),
            display_path: "~/repos/Fugue".into(),
            activity_state: AgentActivityState::Blocked,
            block_id: "block:11111111-1111-1111-1111-111111111111".into(),
            cursor_question: Some(cursor_question(true, &["FugueDeck", "fugue-server", "build.sh"])),
            ..Default::default()
        })
        .to_string();
        assert!(multi.contains("cursor_q_multi_form"));
        assert!(multi.contains("opt_0"));
        assert!(multi.contains("opt_2"));
        assert!(multi.contains("custom_answer"));
        assert!(multi.contains("cursor_question_submit"));
    }

    // MARK: Ported from FeishuOutputClassifierTests (the card parts)

    /// FeishuOutputClassifierTests.testFeishuCardDisplayAppliesAllFiveRulesChronologicallyWithZeroCharacterLoss
    /// (the card; the capture is written out as the segmenter's cleaner leaves it).
    #[test]
    fn a_turn_card_keeps_banner_prompt_panels_and_replies_in_order_and_hides_thinking() {
        let cleaned = [
            "Antigravity CLI 1.5.6",
            "dev@example.com (Google AI Ultra)",
            "Gemini 4 Carbon (High)",
            "",
            "› 分析重构方案并检查构建状态",
            "  这是第二行粘贴的多行上下文说明",
            "  这是第三行详细背景信息",
            "",
            "∴ Thought for 6s  (Gemini 4 Carbon)",
            "  Internal reasoning step should be completely hidden.",
            "(ctrl+o to expand)",
            "",
            "● Read(Sources/Fugue/FeishuOutputClassifier.swift)",
            "  ⎿  Read 120 lines",
            "● Search(segmentForFeishuCards)",
            "  ⎿  Found 3 matches",
            "",
            "● 第一阶段排查完成：已经定位到分段逻辑。",
            "",
            "  ```swift",
            "  func step1() {",
            "      let x = 1",
            "",
            "      return",
            "  }",
            "  ```",
            "",
            "● Bash(swift test --filter FeishuOutputClassifierTests)",
            "  ⎿  Executed 3 tests, with 0 failures",
            "",
            "● 最终结论：测试全部通过，可以继续。",
            "",
            "Worked for 9s • 8:30 PM",
        ]
        .join("\n");
        let card = build_terminal_segment_card_object(&segment("Antigravity", "Fugue", AgentActivityState::Done, &cleaned));
        let body: Vec<Value> = elements(&card).into_iter().skip(1).collect();
        assert_eq!(tags(&body), ["markdown", "collapsible_panel", "markdown", "collapsible_panel", "markdown"]);
        let json = card.to_string();
        for hidden in ["Thought for 6s", "Internal reasoning step", "ctrl+o to expand", "Worked for 9s"] {
            assert!(!json.contains(hidden), "{hidden}");
        }
        let header = content(&body[0]);
        assert!(header.contains("Antigravity CLI 1.5.6 · de***@example.com (Google AI Ultra) · Gemini 4 Carbon (High)"), "{header}");
        assert!(header.contains("**› 分析重构方案并检查构建状态**"), "{header}");
        assert!(!header.contains("这是第二行粘贴的多行上下文说明"));
        assert!(!header.contains("这是第三行详细背景信息"));
        assert_eq!(body[1]["expanded"], false);
        assert!(body[1]["header"]["title"]["content"].as_str().unwrap().contains("工具调用 ×2（Read, Search）"));
        let reply1 = content(&body[2]);
        assert!(reply1.contains("第一阶段排查完成"));
        assert!(reply1.contains("let x = 1\n\n    return"), "{reply1}");
        assert!(body[3]["header"]["title"]["content"].as_str().unwrap().contains("工具调用 ×1（Bash）"));
        assert!(content(&body[4]).contains("最终结论：测试全部通过"));
    }

    /// FeishuOutputClassifierTests.testToolHeavyTurnsSplitByByteSizeAndKeepCardsUnderFeishuLimit
    /// (each slice's card stays under 30 KB).
    #[test]
    fn tool_heavy_slices_build_cards_under_the_feishu_limit() {
        let mut raw = vec!["› 跑一遍全部检查".to_string()];
        for idx in 0..300 {
            raw.push(format!("● Bash(swift test --filter Case{idx})"));
            raw.push(format!("  ⎿  TOKEN_{idx}_KEEP {}", "输出".repeat(30)));
        }
        raw.push("全部检查通过。".into());
        let slices = segment_for_feishu_cards(&raw, &SegmentOptions::default());
        assert!(slices.len() > 1);
        for (idx, slice) in slices.iter().enumerate() {
            assert!(slice.text.len() <= DEFAULT_MAX_SEGMENT_BYTES);
            let data = build_terminal_segment_card_data(&TerminalSegmentCardInput {
                agent_name: "Claude Code".into(),
                tab_title: "checks".into(),
                display_path: "~/repo".into(),
                activity_state: AgentActivityState::Working,
                terminal_text: slice.text.clone(),
                segment_index: idx + 1,
                ..Default::default()
            });
            assert!(data.len() < 30_000, "card {} is {} bytes", idx + 1, data.len());
        }
    }

    /// FeishuOutputClassifierTests.testExpandedSingleCardCapacityHoldsLargeRepliesAndEnforces30KBEncodedGuard
    /// (the cards; the 45 KB code block needs no classification to overflow).
    #[test]
    fn large_replies_fit_one_card_and_an_oversized_block_is_trimmed_under_30_kb() {
        let mut reply = vec!["› 生成完整架构分析".to_string()];
        for idx in 1..=60 {
            reply.push(format!(
                "Section {idx}: Detailed architecture notes explaining cache invalidation, concurrency, and fallback semantics."
            ));
        }
        let slices = segment_for_feishu_cards(&reply, &SegmentOptions::default());
        assert_eq!(slices.len(), 1);
        let data = build_terminal_segment_card_data(&TerminalSegmentCardInput {
            terminal_text: slices[0].text.clone(),
            ..segment("Codex", "garden", AgentActivityState::Done, "")
        });
        assert!(data.len() < 30_000);
        let parsed: Value = serde_json::from_str(&data).unwrap();
        assert_eq!(parsed["config"]["width_mode"], "fill");

        let mut interleaved = vec!["› 依次排查 12 个模块".to_string()];
        for idx in 1..=12 {
            interleaved.push(format!("● Read(Sources/Module{idx}.swift)"));
            interleaved.push("  ⎿  Read 30 lines".into());
            interleaved.push(format!("模块 {idx} 检查完成。"));
        }
        let panel_slices = segment_for_feishu_cards(&interleaved, &SegmentOptions::default());
        assert_eq!(panel_slices.len(), 1);
        let panel_data = build_terminal_segment_card_data(&TerminalSegmentCardInput {
            terminal_text: panel_slices[0].text.clone(),
            ..segment("Codex", "garden", AgentActivityState::Done, "")
        });
        assert!(panel_data.len() < 30_000);

        let mut adversarial = vec!["› 极端体积兜底测试".to_string(), "```swift".to_string()];
        for idx in 1..=650 {
            adversarial.push(format!(r#"let entry_{idx} = "escaped \\ quote \" payload with unicode 中文内容_{idx}""#));
        }
        adversarial.push("```".into());
        let oversized = build_terminal_segment_card_data(&segment(
            "Codex",
            "garden",
            AgentActivityState::Done,
            &adversarial.join("\n"),
        ));
        assert!(oversized.len() <= MAX_ENCODED_CARD_BYTES, "{}", oversized.len());
        assert!(oversized.contains("trimmed to fit Feishu 30 KB card limit"));
        let parsed: Value = serde_json::from_str(&oversized).unwrap();
        assert_eq!(parsed["config"]["width_mode"], "fill");
    }

    /// FeishuOutputClassifierTests.testStreamingReadToolCallNeverFlashesAsNarrativeBeforeFolding
    /// (the rendering).
    #[test]
    fn a_streaming_tool_call_line_folds_into_a_panel_at_once() {
        for line in [
            "● Read(~/repos/Fugue/Sources/Fugue/FeishuOutputClassifier.swift)",
            "● Bash(swift test --filter \"FeishuOutputClassifierTests|FeishuBridgeTests\") (ctrl+o to expand)",
            "○ Schedule(90s: Frame recording should be done) (ctrl+o to expand)",
            "● ManageTask(list)",
            "▾ Read Package.swift",
            "✔ Read Package.swift",
            "│ Read(Package.swift)",
            "    ● Read(Package.swift)",
        ] {
            let rendered = make_direct_terminal_body_elements(line, &OutputDisplayOptions::default());
            assert_eq!(rendered.len(), 1, "{line}");
            assert_eq!(rendered[0]["tag"], "collapsible_panel", "{line}");
            assert_eq!(rendered[0]["expanded"], false, "{line}");
        }
    }

    /// FeishuOutputClassifierTests.testAgyLiveSpinnerRowAndBackgroundTaskListNeverReachCards
    /// (the rendering).
    #[test]
    fn agy_spinner_rows_tips_and_background_tasks_never_render() {
        let frame_tail = [
            "▸ Thought for 3s",
            "",
            "  While that records, I'll read the start of the earlier capture to see agy's banner and turn format.",
            "",
            "● Bash(sed -n '1,80p' agy_capture.txt) (ctrl+o to expand)",
            "⢿  The agy process already maps to its conversation id and data directory through the presence lock",
            "└ Tip: Use /skills to browse and manage agent skills.",
            "────────────────────────────────────────────────────────────",
            ">",
            "────────────────────────────────────────────────────────────",
            "  ● [00:23:45] 1m 30s timer running",
            "  ● [00:22:28] sh scratch/record_frames.sh 150 running",
            "esc to cancel                                   auto · Claude Opus 5.5 · high",
        ]
        .join("\n");
        let rendered = serde_json::to_string(&make_direct_terminal_body_elements(&frame_tail, &OutputDisplayOptions::default())).unwrap();
        assert!(rendered.contains("While that records"));
        assert!(!rendered.contains("The agy process already maps"));
        assert!(!rendered.contains("Use /skills"));
        assert!(!rendered.contains("timer running"));
    }

    /// FeishuOutputClassifierTests.testHidesRunningCommandAndShellTipSublinesFromCardAndToolPanels
    /// (the rendering).
    #[test]
    fn running_command_status_and_shell_tips_never_render() {
        let text = [
            "● Read(Package.swift)",
            "  ⎿  Read 40 lines",
            "Running command",
            "⠋ Running command...",
            "└ Tip: Start your message with ! to run a shell command.",
            "Tip: Start your message with ! to run a shell command.",
            "Completed analysis.",
        ]
        .join("\n");
        let rendered = serde_json::to_string(&make_direct_terminal_body_elements(&text, &OutputDisplayOptions::default())).unwrap();
        assert!(!rendered.contains("Running command"));
        assert!(!rendered.contains("Start your message with !"));
        assert!(rendered.contains("Completed analysis."));
    }

    /// FeishuOutputClassifierTests.testHidesBorderedBottomDraftPromptWhilePreservingSubmittedPrompt
    /// (the rendering).
    #[test]
    fn a_draft_in_the_bottom_composer_never_renders_but_approvals_do() {
        let text = [
            "❯ 检查构建失败的原因",
            "• 构建失败是因为缺少依赖。",
            "────────────────────────────────────────",
            "❯ 我正在输入下一个问题还没有回车",
            "  第二行草稿内容",
            "────────────────────────────────────────",
            "? for shortcuts",
        ]
        .join("\n");
        let rendered = serde_json::to_string(&make_direct_terminal_body_elements(&text, &OutputDisplayOptions::default())).unwrap();
        assert!(rendered.contains("检查构建失败的原因"));
        assert!(rendered.contains("构建失败是因为缺少依赖。"));
        assert!(!rendered.contains("我正在输入下一个问题还没有回车"));
        assert!(!rendered.contains("第二行草稿内容"));

        let approval = [
            "────────────────────────────────────────",
            "> Apply this patch? [Y/n]",
            "────────────────────────────────────────",
        ]
        .join("\n");
        let rendered = serde_json::to_string(&make_direct_terminal_body_elements(&approval, &OutputDisplayOptions::default())).unwrap();
        assert!(rendered.contains("Apply this patch? [Y/n]"));
    }

    /// FeishuOutputClassifierTests.testOutputDisplayOptionsToggleToolCallsAndThinkingAcrossTrackAAndPTY
    /// (the PTY part, rendered from preclassified segments).
    #[test]
    fn display_options_toggle_tool_panels_and_thinking_on_preclassified_cards() {
        let pty = lines(&[
            "› 检查 Feishu 输出开关",
            "",
            "∴ Thought for 6s  (Gemini 4 Carbon)",
            "  Inspecting FeishuOutputClassifier visibility options.",
            "▸ Thought for 3s, 420 tokens",
            "✽ Working…",
            "",
            "● Read(Sources/Fugue/FeishuBridgePreferences.swift)",
            "  ⎿  Read 80 lines",
            "● Bash(swift test --filter FeishuOutputClassifierTests)",
            "  ⎿  Passed",
            "",
            "● 两个子设置已经接入完成。",
        ]);
        let render = |options: OutputDisplayOptions| {
            let segments = segment_classified_for_feishu_cards(&pty, &SegmentOptions { display_options: options, ..Default::default() });
            assert_eq!(segments.len(), 1);
            build_terminal_segment_card_object(&TerminalSegmentCardInput {
                terminal_text: segments[0].text().to_string(),
                preclassified_visible_items: Some(segments[0].visible_items.clone()),
                display_options: options,
                ..segment("Antigravity", "Fugue", AgentActivityState::Done, "")
            })
            .to_string()
        };
        let default = render(OutputDisplayOptions { show_tool_calls: true, show_thinking_process: false, ..Default::default() });
        assert!(default.contains("collapsible_panel"));
        assert!(default.contains("工具调用 ×2"));
        assert!(!default.contains("Inspecting FeishuOutputClassifier"));
        assert!(!default.contains("Thought for 3s"));
        assert!(default.contains("两个子设置已经接入完成。"));

        let clean = render(OutputDisplayOptions { show_tool_calls: false, show_thinking_process: false, ..Default::default() });
        assert!(!clean.contains("collapsible_panel"));
        assert!(!clean.contains("FeishuBridgePreferences.swift"));
        assert!(!clean.contains("Inspecting FeishuOutputClassifier"));
        assert!(clean.contains("检查 Feishu 输出开关"));
        assert!(clean.contains("两个子设置已经接入完成。"));

        let both = render(OutputDisplayOptions { show_tool_calls: true, show_thinking_process: true, ..Default::default() });
        assert!(both.contains("collapsible_panel"));
        assert!(both.contains("<font color='grey'>💭 Inspecting FeishuOutputClassifier visibility options.</font>"));
        assert!(!both.contains("Thought for 3s"));
        assert!(!both.contains("420 tokens"));
        assert!(!both.contains("Working…"));
        assert!(both.contains("两个子设置已经接入完成。"));
    }

    // MARK: Added here (no classifier needed)

    fn tool_block(lines_: &[&str], name: &str) -> ClassifiedBlock {
        ClassifiedBlock {
            tool_summary: Some(ClassifiedToolSummary { name: name.into(), detail: String::new(), source_line: lines_[0].into() }),
            ..ClassifiedBlock::new(OutputCategory::ToolCall, lines(lines_), 0..lines_.len())
        }
    }

    #[test]
    fn preclassified_items_render_banner_prompt_reply_and_panel_without_classifying() {
        let items = vec![
            CoalescedItem::Block(ClassifiedBlock::new(
                OutputCategory::StartupBanner,
                lines(&["│ Codex CLI │", "> model: gpt", "", "a", "b"]),
                0..5,
            )),
            CoalescedItem::Block(ClassifiedBlock::new(OutputCategory::UserPrompt, lines(&["> fix it"]), 5..6)),
            CoalescedItem::Block(ClassifiedBlock::new(OutputCategory::Narrative, lines(&["⏺ Done", "    deep"]), 6..8)),
            CoalescedItem::ToolBatch {
                tools: vec![],
                blocks: vec![tool_block(&["⏺ Read(a.swift)", "  ⎿  Read 3 lines"], "Read")],
                folded_title: "🔧 工具调用 ×1（Read）".into(),
            },
        ];
        let rendered = make_direct_terminal_body_elements_from_items(&items, "(empty)");
        assert_eq!(tags(&rendered), ["markdown", "collapsible_panel"]);
        assert_eq!(
            content(&rendered[0]),
            "<font color='grey'>Codex CLI · › model: gpt · a</font>\n\n**› fix it**\n\n• Done\n\u{a0}\u{a0}\u{a0}\u{a0}deep"
        );
        assert_eq!(rendered[1]["header"]["title"]["content"], "<font color='grey'>🔧 工具调用 ×1（Read）</font>");
        assert_eq!(rendered[1]["header"]["icon"]["token"], "down-small-ccm_outlined");
        assert_eq!(rendered[1]["header"]["icon_expanded_angle"], -180);
        assert_eq!(rendered[1]["padding"], "6px 10px 6px 10px");
        assert_eq!(rendered[1]["border"]["corner_radius"], "6px");
        assert_eq!(rendered[1]["elements"][0]["text_size"], "notation");
        assert_eq!(content(&rendered[1]["elements"][0]), "▸ `Read(a.swift)`\n<font color='grey'>↳ Read 3 lines</font>");

        assert_eq!(make_direct_terminal_body_elements_from_items(&[], "(empty)")[0]["content"], "<font color='grey'>(empty)</font>");
    }

    #[test]
    fn segment_card_tags_say_the_state_segment_and_sealed_status() {
        let tag_of = |input: TerminalSegmentCardInput| content(&elements(&build_terminal_segment_card_object(&input))[0]);
        let empty = || TerminalSegmentCardInput {
            agent_name: "Codex".into(),
            display_path: "~/w".into(),
            preclassified_visible_items: Some(vec![]),
            ..Default::default()
        };
        assert!(tag_of(TerminalSegmentCardInput { activity_state: AgentActivityState::Working, ..empty() })
            .contains("<text_tag color='blue'>运行中</text_tag>  <font color='grey'>~/w</font>"));
        assert!(tag_of(TerminalSegmentCardInput { activity_state: AgentActivityState::Working, segment_index: 3, ..empty() })
            .contains("<text_tag color='blue'>运行中 · 第 3 段</text_tag>"));
        assert!(tag_of(TerminalSegmentCardInput { is_sealed: true, ..empty() }).contains("<text_tag color='neutral'>已完成</text_tag>"));
        assert!(tag_of(TerminalSegmentCardInput { is_sealed: true, segment_index: 2, ..empty() })
            .contains("<text_tag color='neutral'>第 2 段</text_tag>"));

        let waiting = build_terminal_segment_card_object(&TerminalSegmentCardInput {
            pending_prompt: Some("  run tests  ".into()),
            ..empty()
        });
        assert_eq!(content(&elements(&waiting)[1]), "**› run tests**\n<font color='grey'>（等待智能体窗口输出…）</font>");
        assert_eq!(waiting["config"]["summary"]["content"], "Codex: run tests");
        let exited = build_terminal_segment_card_object(&TerminalSegmentCardInput { activity_state: AgentActivityState::Exited, ..empty() });
        assert_eq!(content(&elements(&exited)[1]), "<font color='grey'>（Agent 会话已退出）</font>");
        let question_only = build_terminal_segment_card_object(&TerminalSegmentCardInput {
            block_id: BLOCK_ID.into(),
            cursor_question: Some(cursor_question(false, &["a"])),
            ..empty()
        });
        assert!(content(&elements(&question_only)[1]).starts_with("**❓ 选择分支策略 (1/2)**"));
        let sealed_question = build_terminal_segment_card_object(&TerminalSegmentCardInput {
            is_sealed: true,
            block_id: BLOCK_ID.into(),
            cursor_question: Some(cursor_question(false, &["a"])),
            ..empty()
        });
        assert!(!contains_tag("button", &sealed_question), "sealed cards carry no question form");
    }

    #[test]
    fn card_lines_format_like_the_app() {
        assert_eq!(format_direct_card_line("> hi"), "**› hi**");
        assert_eq!(format_direct_card_line("❯ "), "›");
        assert_eq!(format_direct_card_line(">_ Codex"), "›_ Codex");
        assert_eq!(format_direct_card_line("  > quoted"), "\u{a0}\u{a0}› quoted");
        assert_eq!(format_direct_card_line("  >x"), "\u{a0}\u{a0}›x");
        assert_eq!(format_direct_card_line("⏺ Bash(ls)"), "▸ `Bash(ls)`");
        assert_eq!(format_direct_card_line("● Hello"), "• Hello");
        assert_eq!(format_direct_card_line("  ⎿  Read 3 lines"), "<font color='grey'>↳ Read 3 lines</font>");
        assert_eq!(format_direct_card_line("┃ > note"), "<font color='grey'>▎</font> › note");
        assert_eq!(format_direct_card_line("  💭 idea"), "<font color='grey'>💭 idea</font>");
        assert_eq!(format_direct_card_line("✻ Worked for 5s"), "<font color='grey'>✻ Worked for 5s</font>");
        assert_eq!(format_direct_card_line("\tcode"), "\u{a0}\u{a0}\u{a0}\u{a0}code");
        assert_eq!(format_direct_card_line("  1. item"), "\u{a0}\u{a0}1. item");
        assert_eq!(format_direct_card_line("  - item"), "\u{a0}\u{a0}- item");
        assert_eq!(format_direct_card_line("  plain"), "plain");
        assert_eq!(inline_code_span("a `b` c"), "``a `b` c``");
        assert_eq!(inline_code_span("`x"), "`` `x ``");
        assert!(is_box_frame_border_line("╭────╮"));
        assert!(!is_box_frame_border_line("──────"));
        assert!(is_card_divider_line(&"─".repeat(12)));
        assert!(!is_card_divider_line(&"─".repeat(11)));
        assert_eq!(close_unbalanced_code_fence("```swift\nx"), "```swift\nx\n```");
        assert_eq!(sanitize_banner_item("  > model\nx "), "› model x");
        assert_eq!(unindent_code_fence_line("      code", 4), "  code");
    }

    #[test]
    fn block_lines_get_blank_lines_around_fences_and_drop_frames() {
        let block = lines(&["intro", "  ````swift", "  let a = 1", "  ```", "  ````", "after", "╭──────╮", "", "", "end", "```"]);
        assert_eq!(
            format_direct_block_lines(&block),
            "intro\n\n````swift\nlet a = 1\n```\n````\n\nafter\n\nend\n\n```\n```\n```"
        );
    }

    #[test]
    fn the_byte_budget_trims_tool_panels_before_prose_and_keeps_the_footers() {
        let big_panel = (0..400).map(|i| format!("panel line {i} with some padding text")).collect::<Vec<_>>().join("\n");
        let prose = "Keep this reply intact.";
        let card = make_card_shell(
            "Agent",
            "tag",
            "blue",
            "",
            "summary",
            Some("model · ctx"),
            Some("ou_abc"),
            MAX_HEADER_TITLE_LENGTH,
            vec![markdown(prose), make_collapsible_tool_panel_element("tools", &big_panel, "2px 16px 4px 16px")],
        );
        assert!(card.encoded().len() > 8_000);
        let trimmed = enforce_encoded_byte_budget(card.clone(), 8_000);
        assert!(trimmed.encoded().len() <= 8_000, "{}", trimmed.encoded().len());
        let json = trimmed.to_json_value();
        let items = elements(&json);
        assert_eq!(content(&items[1]), prose);
        let panel = content(&items[2]["elements"][0]);
        assert!(panel.ends_with("\n<font color='grey'>… (trimmed to fit Feishu 30 KB card limit)</font>"), "{panel}");
        // "Sent to" and the context share the grey band's one line, kept under the budget.
        let band = items.iter().find(|e| e["background_style"] == "grey-50").expect("the band is kept");
        assert_eq!(band["columns"][0]["elements"][0]["element_id"], MENTION_FOOTER_ELEMENT_ID);
        assert!(content(&band["columns"][0]["elements"][0]).contains("<at id=ou_abc></at> · model · ctx"));

        // Under 2,048 bytes of budget, or already within it, the card is left alone.
        assert_eq!(enforce_encoded_byte_budget(card.clone(), 1_000).encoded(), card.encoded());
        assert_eq!(enforce_encoded_byte_budget(card.clone(), 1_000_000).encoded(), card.encoded());

        // Prose alone is cut on a line boundary with its code fence closed.
        let long_prose = format!("```\n{}", (0..2_000).map(|i| format!("row {i}")).collect::<Vec<_>>().join("\n"));
        let prose_card = make_card_shell("A", "t", "blue", "", "s", None, None, MAX_HEADER_TITLE_LENGTH, vec![
            make_markdown_element(long_prose, "2px 16px 0px 16px"),
        ]);
        let fitted = enforce_encoded_byte_budget(prose_card, 4_000);
        assert!(fitted.encoded().len() <= 4_000);
        let body = content(&elements(&fitted.to_json_value())[1]);
        assert!(body.ends_with("\n```\n\n<font color='grey'>… (trimmed to fit Feishu 30 KB card limit)</font>"), "{body}");
    }

    #[test]
    fn utf8_prefix_trimming_prefers_a_newline_and_never_splits_a_character() {
        assert_eq!(trim_markdown_utf8_prefix("short", 100), "short");
        assert_eq!(trim_markdown_utf8_prefix("abcdef\nghij", 9), "abcdef");
        assert_eq!(trim_markdown_utf8_prefix("ab\ncdefghijkl", 9), "ab\ncdefgh");
        assert_eq!(trim_markdown_utf8_prefix("中文中文", 7), "中文");
    }

    #[test]
    fn redaction_of_visible_items_masks_tool_details_and_titles() {
        let items = vec![CoalescedItem::ToolBatch {
            tools: vec![ClassifiedToolSummary {
                name: "Bash".into(),
                detail: "mail dev@example.com".into(),
                source_line: "x".into(),
            }],
            blocks: vec![tool_block(&["● Bash(mail dev@example.com)"], "Bash")],
            folded_title: "dev@example.com".into(),
        }];
        let redacted = redact_visible_items(&items);
        let CoalescedItem::ToolBatch { tools, blocks, folded_title } = &redacted[0] else { panic!() };
        assert_eq!(tools[0].detail, "mail de***@example.com");
        assert_eq!(blocks[0].lines[0], "● Bash(mail de***@example.com)");
        assert_eq!(folded_title, "de***@example.com");
    }
}
