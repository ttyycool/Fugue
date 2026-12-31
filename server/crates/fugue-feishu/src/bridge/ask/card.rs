//! The Ask card: pending and resolved forms, and reading a submitted form (`FeishuAskCardBuilder.swift`).
//!
//! The pending card shows an agent's question(s) with what answers them: a button per option
//! for one short single-choice question (`ask_quick`), else a form with a select, checkers or a
//! text field per question (`ask_submit`). The resolved card replaces it once the question is
//! answered here, answered in the terminal, or cancelled. `parse_form_submission` and
//! `quick_answer` turn a card action into the answer (`FeishuBridgeAskCoordinator`'s
//! `parseFormSubmission` and its `ask_quick` branch).

use std::collections::BTreeMap;

use crate::card20::{
    callback_value, escape_markdown_inline, make_button_element, make_checker_element, make_form_element,
    sanitized_mention_open_id, Body, Config, Element, FeishuCard20, HrElement, InputElement, MarkdownElement,
    PlainText, SelectOption, SelectStaticElement,
};
use fugue_conversations::i18n::l;
use fugue_conversations::lf;

use super::protocol::{AskAnswer, AskQuestion};

pub const MAX_PROMPT_CHARS: usize = 600;
pub const MAX_DESCRIPTION_CHARS: usize = 180;
pub const MAX_BUTTON_LABEL_CHARS: usize = 40;
pub const MAX_QUICK_OPTIONS: usize = 4;

/// The callback `op` values of the card's buttons, and the one older cards may still send.
pub const OP_QUICK: &str = "ask_quick";
pub const OP_SUBMIT: &str = "ask_submit";
pub const OP_PASSTHROUGH: &str = "ask_passthrough";

/// Whose question it is and where it was asked (the builder's `agentName`, `workspaceName`,
/// `tabTitle` and `mentionOpenID`; the resolved card mentions nobody).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AskCardContext {
    pub agent_name: String,
    pub workspace_name: String,
    pub tab_title: String,
    pub mention_open_id: Option<String>,
}

/// How a question ended, as its card shows it (`FeishuAskCardResolution`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AskResolution {
    AnsweredInFeishu(AskAnswer),
    /// With what the terminal's answer was, when the agent's hook said.
    AnsweredInTerminal(Option<String>),
    /// With the reason, when there is one to show.
    Cancelled(Option<String>),
}

/// An option's label without its "(Recommended)" mark, and whether it had one
/// (`parseRecommendedLabel`).
pub fn parse_recommended_label(raw: &str) -> (String, bool) {
    const MARKS: [&str; 5] = ["(Recommended)", "（推荐）", "(推荐)", "[Recommended]", "[推荐]"];
    let trimmed = raw.trim();
    let lowered = trimmed.to_lowercase();
    let total = trimmed.chars().count();
    for mark in MARKS {
        if lowered.starts_with(&mark.to_lowercase()) {
            let rest: String = trimmed.chars().skip(mark.chars().count()).collect();
            let rest = rest.trim();
            return (if rest.is_empty() { trimmed } else { rest }.to_string(), true);
        }
    }
    for mark in MARKS {
        if lowered.ends_with(&mark.to_lowercase()) {
            let rest: String = trimmed.chars().take(total.saturating_sub(mark.chars().count())).collect();
            let rest = rest.trim();
            return (if rest.is_empty() { trimmed } else { rest }.to_string(), true);
        }
    }
    (trimmed.to_string(), false)
}

/// `text` trimmed and cut to `limit` characters, the last one an ellipsis.
fn clipped(text: &str, limit: usize) -> String {
    let trimmed = text.trim();
    if trimmed.chars().count() <= limit {
        return trimmed.to_string();
    }
    let mut out: String = trimmed.chars().take(limit.saturating_sub(1).max(1)).collect();
    out.push('…');
    out
}

fn context_subtitle(workspace_name: &str, tab_title: &str) -> String {
    let ws = workspace_name.trim();
    let tab = tab_title.trim();
    if !ws.is_empty() && !tab.is_empty() && ws != tab {
        return format!("{ws} · {tab}");
    }
    if !tab.is_empty() { tab } else { ws }.to_string()
}

fn markdown(content: String, text_size: &str, margin: &str) -> Element {
    let mut md = MarkdownElement::new(content, margin);
    md.text_size = text_size.into();
    Element::Markdown(md)
}

fn hr(margin: &str) -> Element {
    Element::Hr(HrElement { tag: "hr".into(), margin: margin.into() })
}

/// A one-line field for a typed answer beside the options.
fn custom_input(question_index: usize, margin: &str) -> Element {
    Element::Input(InputElement {
        tag: "input".into(),
        name: format!("custom_{question_index}"),
        input_type: "text".into(),
        width: "fill".into(),
        max_length: 1000,
        margin: margin.into(),
        placeholder: PlainText::new(l("Or type your own answer…")),
        rows: None,
        auto_resize: None,
        max_rows: None,
        default_value: None,
    })
}

fn recommended(label: &str) -> String {
    format!("{label} ({})", l("Recommended"))
}

/// The form's name: `ask_` and the first 24 letters and digits of the ask's id.
fn form_name(ask_id: &str) -> String {
    let safe: String = ask_id.chars().filter(|c| c.is_alphabetic() || c.is_numeric()).take(24).collect();
    format!("ask_{safe}")
}

/// Whether the card answers with one button per option: a single question, one choice, at most
/// four options.
pub fn is_quick_single_choice(questions: &[AskQuestion]) -> bool {
    matches!(questions, [q] if !q.multi_select && !q.is_text_only && !q.options.is_empty() && q.options.len() <= MAX_QUICK_OPTIONS)
}

// MARK: - Pending card

/// The card of a question waiting for its answer (`buildPendingCard`). `ask_id` comes back in
/// every action of the card.
pub fn pending_card(ask_id: &str, questions: &[AskQuestion], ctx: &AskCardContext) -> FeishuCard20 {
    let escaped_agent = escape_markdown_inline(&ctx.agent_name);
    let title_line = format!(
        "❓ **{}**  <text_tag color='orange'>{}</text_tag>",
        lf!("%@ is asking", escaped_agent),
        escape_markdown_inline(&l("Waiting for Answer"))
    );
    let mention_prefix = sanitized_mention_open_id(ctx.mention_open_id.as_deref())
        .map(|id| format!("<at id={id}></at> "))
        .unwrap_or_default();
    let context_text = context_subtitle(&ctx.workspace_name, &ctx.tab_title);

    let mut elements = vec![markdown(title_line, "normal", "0px 0px 2px 0px")];
    if !mention_prefix.is_empty() || !context_text.is_empty() {
        let subline = format!("{mention_prefix}<font color='grey'>{}</font>", escape_markdown_inline(&context_text));
        elements.push(markdown(subline, "notation", "0px 0px 6px 0px"));
    }
    elements.push(hr("2px 0px 6px 0px"));

    let form = form_name(ask_id);
    if is_quick_single_choice(questions) {
        let q = &questions[0];
        elements.extend(question_markdown_elements(q, 0, 1, true));
        for (opt_index, option) in q.options.iter().enumerate() {
            let (display, is_recommended) = parse_recommended_label(&option.label);
            let base = clipped(&display, MAX_BUTTON_LABEL_CHARS);
            let label = if is_recommended { recommended(&base) } else { base };
            elements.push(Element::Button(make_button_element(
                &label,
                if is_recommended { "primary_filled" } else { "default" },
                callback_value(&[("op", OP_QUICK), ("ask_id", ask_id), ("opt_index", &opt_index.to_string())]),
                None,
                None,
                "fill",
                "medium",
                "2px 0px 2px 0px",
            )));
        }
        if q.allow_custom_input {
            elements.push(make_form_element(
                &form,
                vec![
                    custom_input(0, "0px"),
                    Element::Button(make_button_element(
                        &l("Send Custom Answer"),
                        "default",
                        callback_value(&[("op", OP_SUBMIT), ("ask_id", ask_id)]),
                        Some("ask_submit_custom"),
                        Some("submit"),
                        "fill",
                        "medium",
                        "2px 0px 0px 0px",
                    )),
                ],
                "6px 0px 0px 0px",
            ));
        }
    } else {
        let mut form_elements: Vec<Element> = Vec::new();
        for (qi, q) in questions.iter().enumerate() {
            if qi > 0 {
                form_elements.push(hr("4px 0px 4px 0px"));
            }
            form_elements.extend(question_markdown_elements(q, qi, questions.len(), !q.multi_select));

            if q.takes_text_only() {
                form_elements.push(Element::Input(InputElement {
                    tag: "input".into(),
                    name: format!("custom_{qi}"),
                    input_type: "multiline_text".into(),
                    width: "fill".into(),
                    max_length: 2000,
                    margin: "2px 0px 2px 0px".into(),
                    placeholder: PlainText::new(l("Type your answer…")),
                    rows: Some(2),
                    auto_resize: Some(true),
                    max_rows: Some(5),
                    default_value: None,
                }));
            } else if q.multi_select {
                for (oi, opt) in q.options.iter().enumerate() {
                    let (display, is_recommended) = parse_recommended_label(&opt.label);
                    let mut text = if is_recommended { recommended(&display) } else { display };
                    if let Some(desc) = opt.description.as_deref().filter(|d| !d.is_empty()) {
                        text.push_str(&format!(" — {}", clipped(desc, 80)));
                    }
                    form_elements.push(make_checker_element(
                        &format!("opt_{qi}_{oi}"),
                        &clipped(&text, 140),
                        false,
                        "2px 0px 2px 0px",
                    ));
                }
                if q.allow_custom_input {
                    form_elements.push(custom_input(qi, "4px 0px 2px 0px"));
                }
            } else {
                let mut recommended_index: Option<String> = None;
                let options: Vec<SelectOption> = q
                    .options
                    .iter()
                    .enumerate()
                    .map(|(oi, opt)| {
                        let (display, is_recommended) = parse_recommended_label(&opt.label);
                        if is_recommended && recommended_index.is_none() {
                            recommended_index = Some(oi.to_string());
                        }
                        let shown = if is_recommended { recommended(&display) } else { display };
                        SelectOption { text: PlainText::new(clipped(&shown, 80)), value: oi.to_string() }
                    })
                    .collect();
                form_elements.push(Element::SelectStatic(SelectStaticElement {
                    tag: "select_static".into(),
                    name: format!("pick_{qi}"),
                    behaviors: Vec::new(),
                    width: "fill".into(),
                    margin: "2px 0px 2px 0px".into(),
                    placeholder: PlainText::new(l("Choose an option")),
                    options,
                    initial_option: recommended_index,
                }));
                if q.allow_custom_input {
                    form_elements.push(custom_input(qi, "4px 0px 2px 0px"));
                }
            }
        }

        form_elements.push(Element::Button(make_button_element(
            &l("Submit Answer"),
            "primary_filled",
            callback_value(&[("op", OP_SUBMIT), ("ask_id", ask_id)]),
            Some("ask_submit_btn"),
            Some("submit"),
            "fill",
            "medium",
            "6px 0px 0px 0px",
        )));
        elements.push(make_form_element(&form, form_elements, "2px 0px 0px 0px"));
    }

    elements.push(markdown(
        format!(
            "<font color='grey'>{}</font>",
            escape_markdown_inline(&l(
                "You can answer here, reply directly to this card, or answer in the Fugue terminal (synced automatically)."
            ))
        ),
        "notation",
        "6px 0px 0px 0px",
    ));

    let summary_prompt = match questions.first() {
        Some(q) => clipped(&q.prompt, 60),
        None => clipped(&l("Agent question"), 60),
    };
    FeishuCard20::new(
        Config::new(format!("❓ {}: {summary_prompt}", ctx.agent_name)),
        Body::new("12px 14px 12px 14px", elements),
    )
}

// MARK: - Resolved card

/// The card of a question that is over (`buildResolvedCard`): what was asked, the answer when
/// it was given in Feishu, and how it ended.
pub fn resolved_card(questions: &[AskQuestion], resolution: &AskResolution, ctx: &AskCardContext) -> FeishuCard20 {
    let (tag_text, tag_color, status_line) = match resolution {
        AskResolution::AnsweredInFeishu(_) => (l("Answered"), "green", l("Answer sent to the agent.")),
        AskResolution::AnsweredInTerminal(summary) => {
            let base = l("This question was answered directly in the Fugue terminal.");
            let status = match summary.as_deref().filter(|s| !s.trim().is_empty()) {
                Some(summary) => format!("{base} → {}", clipped(summary, 240)),
                None => base,
            };
            (l("Answered in Terminal"), "blue", status)
        }
        AskResolution::Cancelled(reason) => {
            let status = match reason.as_deref().filter(|r| !r.trim().is_empty()) {
                Some(reason) => reason.to_string(),
                None => l("This question was cancelled before an answer was submitted."),
            };
            (l("Cancelled"), "neutral", status)
        }
    };

    let title_line = format!(
        "❓ **{}**  <text_tag color='{tag_color}'>{}</text_tag>",
        escape_markdown_inline(&ctx.agent_name),
        escape_markdown_inline(&tag_text)
    );
    let context_text = context_subtitle(&ctx.workspace_name, &ctx.tab_title);

    let mut elements = vec![markdown(title_line, "normal", "0px 0px 2px 0px")];
    if !context_text.is_empty() {
        elements.push(markdown(
            format!("<font color='grey'>{}</font>", escape_markdown_inline(&context_text)),
            "notation",
            "0px 0px 4px 0px",
        ));
    }
    elements.push(hr("2px 0px 6px 0px"));

    let mut summary_lines: Vec<String> = Vec::new();
    for (qi, q) in questions.iter().enumerate() {
        let prefix = if questions.len() > 1 { format!("{}. ", qi + 1) } else { String::new() };
        let escaped_prompt = escape_markdown_inline(&clipped(&q.prompt, 200));
        if let AskResolution::AnsweredInFeishu(answer) = resolution {
            let resolved = answer.resolved_answer_text(q, qi, &l("Skipped"));
            let escaped_answer = escape_markdown_inline(&clipped(&resolved, 300));
            summary_lines.push(format!("**{prefix}{escaped_prompt}**\n→ {escaped_answer}"));
        } else {
            summary_lines.push(format!("<font color='grey'>{prefix}{escaped_prompt}</font>"));
        }
    }
    if !summary_lines.is_empty() {
        elements.push(markdown(summary_lines.join("\n\n"), "normal", "0px 0px 6px 0px"));
    }
    elements.push(markdown(
        format!("<font color='grey'>{}</font>", escape_markdown_inline(&status_line)),
        "notation",
        "0px",
    ));

    FeishuCard20::new(
        Config::new(format!("❓ {} · {tag_text}", ctx.agent_name)),
        Body::new("12px 14px 12px 14px", elements),
    )
}

// MARK: - Helpers

fn question_markdown_elements(q: &AskQuestion, index: usize, total: usize, include_descriptions: bool) -> Vec<Element> {
    let (kind_label, kind_color) = if q.takes_text_only() {
        (l("Text answer"), "blue")
    } else if q.multi_select {
        (l("Multi-select"), "orange")
    } else {
        (l("Single choice"), "blue")
    };
    let header_part = match q.header.as_deref().map(str::trim).filter(|h| !h.is_empty()) {
        Some(header) => format!("{header} · {kind_label}"),
        None => kind_label,
    };

    let mut lines = vec![format!("<font color='{kind_color}'>**{}**</font>", escape_markdown_inline(&header_part))];
    let number_prefix = if total > 1 { format!("{}. ", index + 1) } else { String::new() };
    let escaped_prompt = escape_markdown_inline(&clipped(&q.prompt, MAX_PROMPT_CHARS));
    lines.push(format!("**{number_prefix}{escaped_prompt}**"));

    if include_descriptions {
        let described: Vec<String> = q
            .options
            .iter()
            .filter_map(|opt| {
                let desc = opt.description.as_deref().map(str::trim).filter(|d| !d.is_empty())?;
                let (display, is_recommended) = parse_recommended_label(&opt.label);
                let tag = if is_recommended {
                    format!(" <text_tag color='green'>{}</text_tag>", escape_markdown_inline(&l("Recommended")))
                } else {
                    String::new()
                };
                Some(format!(
                    "• **{}**{tag}：<font color='grey'>{}</font>",
                    escape_markdown_inline(&display),
                    escape_markdown_inline(&clipped(desc, MAX_DESCRIPTION_CHARS))
                ))
            })
            .collect();
        if !described.is_empty() {
            lines.push(described.join("\n"));
        }
    }

    vec![markdown(lines.join("\n"), "normal", "2px 0px 4px 0px")]
}

// MARK: - Card actions

/// The answer a quick button gives (`ask_quick`): the option at `opt_index` of the first
/// question. None when the index is not one of its options.
pub fn quick_answer(questions: &[AskQuestion], opt_index: Option<&str>) -> Option<AskAnswer> {
    let first = questions.first()?;
    let index = usize::try_from(opt_index?.parse::<i64>().ok()?).ok()?;
    let option = first.options.get(index)?;
    Some(AskAnswer::answered(vec![vec![option.key.clone()]], vec![None]))
}

/// The answer a submitted form gives (`parseFormSubmission`): per question the typed text
/// (`custom_<q>`) and the picks (`opt_<q>_<o>` checkers; `pick_<q>` holding an option's index,
/// key or label). None when nothing was answered, or when a batch of several questions leaves
/// a single-choice or text question unanswered.
pub fn parse_form_submission(questions: &[AskQuestion], form_value: &BTreeMap<String, String>) -> Option<AskAnswer> {
    let field = |name: String| form_value.get(&name).map(|v| v.trim()).unwrap_or("");
    let mut answers_by_question: Vec<Vec<String>> = Vec::new();
    let mut custom_answers: Vec<Option<String>> = Vec::new();
    let mut has_any_answer = false;

    for (qi, q) in questions.iter().enumerate() {
        let custom = Some(field(format!("custom_{qi}"))).filter(|c| !c.is_empty()).map(str::to_string);

        let mut picked: Vec<String> = Vec::new();
        if q.multi_select {
            for (oi, opt) in q.options.iter().enumerate() {
                let raw = field(format!("opt_{qi}_{oi}")).to_lowercase();
                if raw == "1" || raw == "true" || raw == "yes" {
                    picked.push(opt.key.clone());
                }
            }
        } else if !q.is_text_only && !q.options.is_empty() {
            let raw_pick = field(format!("pick_{qi}"));
            if !raw_pick.is_empty() {
                let by_index = raw_pick.parse::<i64>().ok().map(|idx| usize::try_from(idx).ok().and_then(|i| q.options.get(i)));
                let matched = match by_index {
                    Some(Some(option)) => Some(option),
                    _ => q.options.iter().find(|o| o.key == raw_pick || o.label == raw_pick),
                };
                if let Some(option) = matched {
                    picked = vec![option.key.clone()];
                }
            }
        }

        if custom.is_some() || !picked.is_empty() {
            has_any_answer = true;
        } else if questions.len() > 1 && !q.multi_select {
            // Several questions: every single-choice or text question needs its answer.
            return None;
        }

        answers_by_question.push(picked);
        custom_answers.push(custom);
    }

    has_any_answer.then(|| AskAnswer::answered(answers_by_question, custom_answers))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::ask::protocol::{AskAnswerKind, AskOption};
    use serde_json::{json, Value};

    fn english() {
        fugue_conversations::i18n::set_thread_language(fugue_conversations::i18n::Language::English);
    }

    fn ctx(agent: &str, mention: Option<&str>) -> AskCardContext {
        AskCardContext {
            agent_name: agent.into(),
            workspace_name: "Fugue".into(),
            tab_title: "Repo".into(),
            mention_open_id: mention.map(String::from),
        }
    }

    fn single_question() -> Vec<AskQuestion> {
        vec![AskQuestion {
            header: Some("Deploy".into()),
            options: vec![
                AskOption::described("staging", "(Recommended) Staging", "Safe sandbox"),
                AskOption::described("prod", "Production", "Live users"),
            ],
            ..AskQuestion::new("q0", "Choose environment")
        }]
    }

    fn multi_questions() -> Vec<AskQuestion> {
        vec![
            single_question().remove(0),
            AskQuestion {
                multi_select: true,
                options: vec![AskOption::new("lint", "Lint"), AskOption::new("test", "Test")],
                ..AskQuestion::new("q1", "Select checks")
            },
            AskQuestion { is_text_only: true, ..AskQuestion::new("q2", "Release note") },
        ]
    }

    fn form(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
        pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect()
    }

    /// `FeishuAgentAskTests.testAskCardBuilderRendersQuickSingleChoiceMultiQuestionFormAndResolvedStates`.
    #[test]
    fn ask_card_builder_renders_quick_single_choice_multi_question_form_and_resolved_states() {
        english();
        let single = single_question();
        let quick_json = pending_card("ask-quick-1", &single, &ctx("Claude Code", Some("ou_owner"))).encoded();
        assert!(quick_json.contains("\"ask_quick\""));
        assert!(!quick_json.contains("\"ask_passthrough\""));
        assert!(quick_json.contains("Safe sandbox"));
        assert!(quick_json.contains("primary_filled"));
        // Card 2.0 markdown needs the unquoted `<at id=...>`; a quoted one mentions nobody.
        assert!(quick_json.contains("<at id=ou_owner></at>"));
        assert!(!quick_json.contains("<at id=\\\"ou_owner\\\"></at>"));

        let multi = multi_questions();
        let form_json = pending_card("ask-form-1", &multi, &ctx("Codex", Some("ou_owner_form"))).encoded();
        assert!(form_json.contains("select_static"));
        assert!(form_json.contains("pick_0"));
        assert!(form_json.contains("opt_1_0"));
        assert!(form_json.contains("custom_2"));
        assert!(form_json.contains("\"ask_submit\""));
        assert!(!form_json.contains("\"ask_passthrough\""));
        assert!(form_json.contains("<at id=ou_owner_form></at>"));
        assert!(!form_json.contains("<at id=\\\"ou_owner_form\\\"></at>"));

        let resolved_json = resolved_card(
            &single,
            &AskResolution::AnsweredInFeishu(AskAnswer::answered(vec![vec!["staging".into()]], vec![None])),
            &ctx("Claude Code", None),
        )
        .encoded();
        assert!(resolved_json.contains("(Recommended) Staging"));
        assert!(resolved_json.contains("green"));

        let terminal_json =
            resolved_card(&single, &AskResolution::AnsweredInTerminal(Some("Production".into())), &ctx("Claude Code", None))
                .encoded();
        assert!(terminal_json.contains("Production"));
        assert!(terminal_json.contains("blue"));
    }

    fn md(content: &str, text_size: &str, margin: &str) -> Value {
        json!({"tag": "markdown", "content": content, "text_align": "left", "text_size": text_size, "margin": margin})
    }

    fn card(summary: &str, elements: Value) -> Value {
        json!({
            "schema": "2.0",
            "config": {
                "width_mode": "fill",
                "update_multi": true,
                "summary": {"content": summary},
                "style": {"color": {"mm_ink": {"light_mode": "rgba(28,31,36,1)", "dark_mode": "rgba(244,246,248,1)"}}},
            },
            "body": {
                "direction": "vertical",
                "horizontal_spacing": "8px",
                "vertical_spacing": "6px",
                "padding": "12px 14px 12px 14px",
                "elements": elements,
            },
        })
    }

    const HINT: &str = "<font color='grey'>You can answer here, reply directly to this card, or answer in the Fugue terminal (synced automatically).</font>";

    /// The whole quick card, element by element as `buildPendingCard` writes it.
    #[test]
    fn the_quick_card_is_the_apps_json() {
        english();
        let got = pending_card("ASK-quick_1", &single_question(), &ctx("Claude Code", Some("ou_owner"))).to_json_value();
        let want = card(
            "❓ Claude Code: Choose environment",
            json!([
                md("❓ **Claude Code is asking**  <text_tag color='orange'>Waiting for Answer</text_tag>", "normal", "0px 0px 2px 0px"),
                md("<at id=ou_owner></at> <font color='grey'>Fugue · Repo</font>", "notation", "0px 0px 6px 0px"),
                {"tag": "hr", "margin": "2px 0px 6px 0px"},
                md(
                    "<font color='blue'>**Deploy · Single choice**</font>\n**Choose environment**\n• **Staging** <text_tag color='green'>Recommended</text_tag>：<font color='grey'>Safe sandbox</font>\n• **Production**：<font color='grey'>Live users</font>",
                    "normal",
                    "2px 0px 4px 0px"
                ),
                {
                    "tag": "button", "text": {"tag": "plain_text", "content": "Staging (Recommended)"},
                    "type": "primary_filled", "width": "fill", "size": "medium", "margin": "2px 0px 2px 0px",
                    "behaviors": [{"type": "callback", "value": {"op": "ask_quick", "ask_id": "ASK-quick_1", "opt_index": "0"}}],
                },
                {
                    "tag": "button", "text": {"tag": "plain_text", "content": "Production"},
                    "type": "default", "width": "fill", "size": "medium", "margin": "2px 0px 2px 0px",
                    "behaviors": [{"type": "callback", "value": {"op": "ask_quick", "ask_id": "ASK-quick_1", "opt_index": "1"}}],
                },
                {
                    "tag": "form", "name": "ask_ASKquick1", "direction": "vertical", "vertical_spacing": "8px",
                    "margin": "6px 0px 0px 0px",
                    "elements": [
                        {
                            "tag": "input", "name": "custom_0", "input_type": "text", "width": "fill", "max_length": 1000,
                            "margin": "0px", "placeholder": {"tag": "plain_text", "content": "Or type your own answer…"},
                        },
                        {
                            "tag": "button", "text": {"tag": "plain_text", "content": "Send Custom Answer"},
                            "type": "default", "width": "fill", "size": "medium", "margin": "2px 0px 0px 0px",
                            "behaviors": [{"type": "callback", "value": {"op": "ask_submit", "ask_id": "ASK-quick_1"}}],
                            "name": "ask_submit_custom", "form_action_type": "submit",
                        },
                    ],
                },
                md(HINT, "notation", "6px 0px 0px 0px"),
            ]),
        );
        assert_eq!(got, want);
    }

    /// The whole form card for several questions: a select, checkers and a text field.
    #[test]
    fn the_form_card_is_the_apps_json() {
        english();
        let mut questions = multi_questions();
        questions[1].options[1].description = Some("Unit and UI".into());
        let got = pending_card("0f8fad5b-d9cb-469f-a165-70867728950e", &questions, &ctx("Codex", None)).to_json_value();
        let custom = |name: &str| {
            json!({
                "tag": "input", "name": name, "input_type": "text", "width": "fill", "max_length": 1000,
                "margin": "4px 0px 2px 0px", "placeholder": {"tag": "plain_text", "content": "Or type your own answer…"},
            })
        };
        let want = card(
            "❓ Codex: Choose environment",
            json!([
                md("❓ **Codex is asking**  <text_tag color='orange'>Waiting for Answer</text_tag>", "normal", "0px 0px 2px 0px"),
                md("<font color='grey'>Fugue · Repo</font>", "notation", "0px 0px 6px 0px"),
                {"tag": "hr", "margin": "2px 0px 6px 0px"},
                {
                    "tag": "form", "name": "ask_0f8fad5bd9cb469fa1657086", "direction": "vertical", "vertical_spacing": "8px",
                    "margin": "2px 0px 0px 0px",
                    "elements": [
                        md(
                            "<font color='blue'>**Deploy · Single choice**</font>\n**1. Choose environment**\n• **Staging** <text_tag color='green'>Recommended</text_tag>：<font color='grey'>Safe sandbox</font>\n• **Production**：<font color='grey'>Live users</font>",
                            "normal",
                            "2px 0px 4px 0px"
                        ),
                        {
                            "tag": "select_static", "name": "pick_0", "behaviors": [], "width": "fill",
                            "margin": "2px 0px 2px 0px", "placeholder": {"tag": "plain_text", "content": "Choose an option"},
                            "options": [
                                {"text": {"tag": "plain_text", "content": "Staging (Recommended)"}, "value": "0"},
                                {"text": {"tag": "plain_text", "content": "Production"}, "value": "1"},
                            ],
                            "initial_option": "0",
                        },
                        custom("custom_0"),
                        {"tag": "hr", "margin": "4px 0px 4px 0px"},
                        md("<font color='orange'>**Multi-select**</font>\n**2. Select checks**", "normal", "2px 0px 4px 0px"),
                        {"tag": "checker", "name": "opt_1_0", "text": {"tag": "plain_text", "content": "Lint"}, "checked": false, "margin": "2px 0px 2px 0px"},
                        {"tag": "checker", "name": "opt_1_1", "text": {"tag": "plain_text", "content": "Test — Unit and UI"}, "checked": false, "margin": "2px 0px 2px 0px"},
                        custom("custom_1"),
                        {"tag": "hr", "margin": "4px 0px 4px 0px"},
                        md("<font color='blue'>**Text answer**</font>\n**3. Release note**", "normal", "2px 0px 4px 0px"),
                        {
                            "tag": "input", "name": "custom_2", "input_type": "multiline_text", "width": "fill", "max_length": 2000,
                            "margin": "2px 0px 2px 0px", "placeholder": {"tag": "plain_text", "content": "Type your answer…"},
                            "rows": 2, "auto_resize": true, "max_rows": 5,
                        },
                        {
                            "tag": "button", "text": {"tag": "plain_text", "content": "Submit Answer"},
                            "type": "primary_filled", "width": "fill", "size": "medium", "margin": "6px 0px 0px 0px",
                            "behaviors": [{"type": "callback", "value": {"op": "ask_submit", "ask_id": "0f8fad5b-d9cb-469f-a165-70867728950e"}}],
                            "name": "ask_submit_btn", "form_action_type": "submit",
                        },
                    ],
                },
                md(HINT, "notation", "6px 0px 0px 0px"),
            ]),
        );
        assert_eq!(got, want);
    }

    #[test]
    fn which_questions_get_quick_buttons() {
        english();
        let single = single_question();
        assert!(is_quick_single_choice(&single));
        assert!(!is_quick_single_choice(&multi_questions()));
        assert!(!is_quick_single_choice(&[]));
        let mut five = single.clone();
        five[0].options = (0..5).map(|i| AskOption::new(format!("k{i}"), format!("Option {i}"))).collect();
        assert!(!is_quick_single_choice(&five));
        let card = pending_card("a", &five, &ctx("Claude Code", None)).encoded();
        assert!(card.contains("select_static") && !card.contains("ask_quick"));
        let mut multi = single.clone();
        multi[0].multi_select = true;
        assert!(!is_quick_single_choice(&multi));
        let text_only = vec![AskQuestion { is_text_only: true, ..AskQuestion::new("q0", "Why?") }];
        assert!(!is_quick_single_choice(&text_only));
        // No custom input: buttons only, no form.
        let mut closed = single;
        closed[0].allow_custom_input = false;
        let card = pending_card("a", &closed, &ctx("Claude Code", None)).encoded();
        assert!(card.contains("ask_quick") && !card.contains("\"form\"") && !card.contains("ask_submit"));
    }

    #[test]
    fn the_pending_card_without_a_place_or_a_valid_mention_has_no_subline() {
        english();
        let context = AskCardContext { agent_name: "Antigravity".into(), mention_open_id: Some("not an id".into()), ..Default::default() };
        let got = pending_card("a", &[AskQuestion { is_text_only: true, ..AskQuestion::new("q0", "Why?\nReally?") }], &context)
            .to_json_value();
        let elements = got["body"]["elements"].as_array().unwrap();
        assert_eq!(elements[0], md("❓ **Antigravity is asking**  <text_tag color='orange'>Waiting for Answer</text_tag>", "normal", "0px 0px 2px 0px"));
        assert_eq!(elements[1], json!({"tag": "hr", "margin": "2px 0px 6px 0px"}));
        assert_eq!(elements[2]["elements"][0], md("<font color='blue'>**Text answer**</font>\n**Why? Really?**", "normal", "2px 0px 4px 0px"));
        // The summary keeps the prompt as it is (clipped only).
        assert_eq!(got["config"]["summary"]["content"], "❓ Antigravity: Why?\nReally?");
        // No questions: the summary names an agent question.
        let empty = pending_card("a", &[], &context).to_json_value();
        assert_eq!(empty["config"]["summary"]["content"], "❓ Antigravity: Agent question");
        // The same workspace and tab name show once; a mention alone still makes the subline.
        let same = AskCardContext { agent_name: "Codex".into(), workspace_name: " Repo ".into(), tab_title: "Repo".into(), mention_open_id: Some(" ou_a1 ".into()) };
        let got = pending_card("a", &[], &same).to_json_value();
        assert_eq!(got["body"]["elements"][1], md("<at id=ou_a1></at> <font color='grey'>Repo</font>", "notation", "0px 0px 6px 0px"));
    }

    #[test]
    fn resolved_cards_are_the_apps_json() {
        english();
        let single = single_question();
        let context = ctx("Claude Code", Some("ou_owner"));
        let answered = resolved_card(
            &single,
            &AskResolution::AnsweredInFeishu(AskAnswer::answered(vec![vec!["staging".into()]], vec![None])),
            &context,
        )
        .to_json_value();
        assert_eq!(
            answered,
            card(
                "❓ Claude Code · Answered",
                json!([
                    md("❓ **Claude Code**  <text_tag color='green'>Answered</text_tag>", "normal", "0px 0px 2px 0px"),
                    md("<font color='grey'>Fugue · Repo</font>", "notation", "0px 0px 4px 0px"),
                    {"tag": "hr", "margin": "2px 0px 6px 0px"},
                    md("**Choose environment**\n→ (Recommended) Staging", "normal", "0px 0px 6px 0px"),
                    md("<font color='grey'>Answer sent to the agent.</font>", "notation", "0px"),
                ]),
            )
        );

        let in_terminal =
            resolved_card(&single, &AskResolution::AnsweredInTerminal(Some(" Production ".into())), &context).to_json_value();
        assert_eq!(
            in_terminal,
            card(
                "❓ Claude Code · Answered in Terminal",
                json!([
                    md("❓ **Claude Code**  <text_tag color='blue'>Answered in Terminal</text_tag>", "normal", "0px 0px 2px 0px"),
                    md("<font color='grey'>Fugue · Repo</font>", "notation", "0px 0px 4px 0px"),
                    {"tag": "hr", "margin": "2px 0px 6px 0px"},
                    md("<font color='grey'>Choose environment</font>", "normal", "0px 0px 6px 0px"),
                    md("<font color='grey'>This question was answered directly in the Fugue terminal. → Production</font>", "notation", "0px"),
                ]),
            )
        );
        let no_summary = resolved_card(&single, &AskResolution::AnsweredInTerminal(Some("  ".into())), &context).to_json_value();
        assert_eq!(
            no_summary["body"]["elements"][4],
            md("<font color='grey'>This question was answered directly in the Fugue terminal.</font>", "notation", "0px")
        );

        // Several questions are numbered; one left without an answer reads "Skipped".
        let multi = multi_questions();
        let partly = AskAnswer::answered(
            vec![vec![], vec!["lint".into(), "test".into()], vec![]],
            vec![Some("canary".into()), None, None],
        );
        let cancelled_context = AskCardContext { workspace_name: String::new(), tab_title: String::new(), ..ctx("Codex", None) };
        let answered = resolved_card(&multi, &AskResolution::AnsweredInFeishu(partly), &cancelled_context).to_json_value();
        assert_eq!(
            answered["body"]["elements"],
            json!([
                md("❓ **Codex**  <text_tag color='green'>Answered</text_tag>", "normal", "0px 0px 2px 0px"),
                {"tag": "hr", "margin": "2px 0px 6px 0px"},
                md("**1. Choose environment**\n→ canary\n\n**2. Select checks**\n→ Lint, Test\n\n**3. Release note**\n→ Skipped", "normal", "0px 0px 6px 0px"),
                md("<font color='grey'>Answer sent to the agent.</font>", "notation", "0px"),
            ])
        );

        let cancelled = resolved_card(&multi, &AskResolution::Cancelled(None), &cancelled_context).to_json_value();
        assert_eq!(cancelled["config"]["summary"]["content"], "❓ Codex · Cancelled");
        assert_eq!(
            cancelled["body"]["elements"],
            json!([
                md("❓ **Codex**  <text_tag color='neutral'>Cancelled</text_tag>", "normal", "0px 0px 2px 0px"),
                {"tag": "hr", "margin": "2px 0px 6px 0px"},
                md("<font color='grey'>1. Choose environment</font>\n\n<font color='grey'>2. Select checks</font>\n\n<font color='grey'>3. Release note</font>", "normal", "0px 0px 6px 0px"),
                md("<font color='grey'>This question was cancelled before an answer was submitted.</font>", "notation", "0px"),
            ])
        );
        let with_reason =
            resolved_card(&[], &AskResolution::Cancelled(Some("The tab was closed.".into())), &cancelled_context).to_json_value();
        assert_eq!(
            with_reason["body"]["elements"],
            json!([
                md("❓ **Codex**  <text_tag color='neutral'>Cancelled</text_tag>", "normal", "0px 0px 2px 0px"),
                {"tag": "hr", "margin": "2px 0px 6px 0px"},
                md("<font color='grey'>The tab was closed.</font>", "notation", "0px"),
            ])
        );
    }

    #[test]
    fn card_texts_follow_the_bridge_language() {
        fugue_conversations::i18n::set_thread_language(fugue_conversations::i18n::Language::SimplifiedChinese);
        let zh = |key: &str| fugue_conversations::i18n::l_in(fugue_conversations::i18n::Language::SimplifiedChinese, key);
        let pending = pending_card("a", &single_question(), &ctx("Claude Code", None)).encoded();
        for key in ["Waiting for Answer", "Single choice", "Recommended", "Or type your own answer…", "Send Custom Answer"] {
            assert_ne!(zh(key), key, "{key} has a translation");
            assert!(pending.contains(&zh(key)), "{key}");
        }
        assert!(pending.contains(&fugue_conversations::i18n::lf_in(fugue_conversations::i18n::Language::SimplifiedChinese, "%@ is asking", &["Claude Code".into()])));
        let resolved = resolved_card(&single_question(), &AskResolution::Cancelled(None), &ctx("Claude Code", None)).encoded();
        assert!(resolved.contains(&zh("Cancelled")));
        assert!(resolved.contains(&zh("This question was cancelled before an answer was submitted.")));
    }

    #[test]
    fn recommended_marks_are_read_off_either_end_of_a_label() {
        assert_eq!(parse_recommended_label(" (Recommended) Staging "), ("Staging".to_string(), true));
        assert_eq!(parse_recommended_label("SQLite (recommended)"), ("SQLite".to_string(), true));
        assert_eq!(parse_recommended_label("（推荐）本地"), ("本地".to_string(), true));
        assert_eq!(parse_recommended_label("本地 [推荐]"), ("本地".to_string(), true));
        assert_eq!(parse_recommended_label("[Recommended]"), ("[Recommended]".to_string(), true));
        assert_eq!(parse_recommended_label("Production"), ("Production".to_string(), false));
        assert_eq!(parse_recommended_label("Not (Recommended) here"), ("Not (Recommended) here".to_string(), false));
    }

    #[test]
    fn long_texts_are_clipped_with_an_ellipsis() {
        english();
        assert_eq!(clipped("  short  ", 5), "short");
        assert_eq!(clipped("abcdef", 5), "abcd…");
        assert_eq!(clipped("abcdef", 1), "a…");
        let mut question = single_question();
        question[0].options[1].label = "P".repeat(60);
        question[0].prompt = "Q".repeat(700);
        let got = pending_card("a", &question, &ctx("Claude Code", None)).to_json_value();
        let button = got["body"]["elements"][5]["text"]["content"].as_str().unwrap();
        assert_eq!(button.chars().count(), MAX_BUTTON_LABEL_CHARS);
        assert!(button.ends_with('…'));
        let prompt_md = got["body"]["elements"][3]["content"].as_str().unwrap();
        assert!(prompt_md.contains(&format!("**{}…**", "Q".repeat(MAX_PROMPT_CHARS - 1))));
        assert_eq!(got["config"]["summary"]["content"], format!("❓ Claude Code: {}…", "Q".repeat(59)));
    }

    #[test]
    fn a_quick_button_answers_with_its_option() {
        let single = single_question();
        let answer = quick_answer(&single, Some("1")).unwrap();
        assert_eq!(answer.kind, AskAnswerKind::Answered);
        assert_eq!(answer.answers_by_question, vec![vec!["prod".to_string()]]);
        assert_eq!(answer.custom_answers, vec![None]);
        assert_eq!(quick_answer(&single, Some("0")).unwrap().answers_by_question, vec![vec!["staging".to_string()]]);
        assert_eq!(quick_answer(&single, Some("2")), None);
        assert_eq!(quick_answer(&single, Some("-1")), None);
        assert_eq!(quick_answer(&single, Some("x")), None);
        assert_eq!(quick_answer(&single, None), None);
        assert_eq!(quick_answer(&[], Some("0")), None);
    }

    /// The submitted form of
    /// `FeishuAgentAskTests.testCodexRolloutAskPostsCardAnswersViaTUIKeystrokesAndSyncsLocalTerminalAnswer`.
    #[test]
    fn a_submitted_form_gives_the_pick_and_the_typed_answer() {
        let questions = vec![
            AskQuestion {
                options: vec![AskOption::new("SQLite", "SQLite"), AskOption::new("Postgres", "Postgres")],
                ..AskQuestion::new("db", "Choose storage")
            },
            AskQuestion { is_text_only: true, ..AskQuestion::new("notes", "Any extra constraints?") },
        ];
        let answer = parse_form_submission(&questions, &form(&[("pick_0", "1"), ("custom_1", "Keep tests green")])).unwrap();
        assert_eq!(answer.kind, AskAnswerKind::Answered);
        assert_eq!(answer.answers_by_question, vec![vec!["Postgres".to_string()], vec![]]);
        assert_eq!(answer.custom_answers, vec![None, Some("Keep tests green".to_string())]);
        assert_eq!(answer.freeform_reply, None);
    }

    #[test]
    fn form_submissions_follow_the_apps_rules() {
        let multi = multi_questions();
        // Checkers count when "1", "true" or "yes"; a pick may be an index, a key or a label.
        let answer = parse_form_submission(
            &multi,
            &form(&[("pick_0", " prod "), ("opt_1_0", "1"), ("opt_1_1", " TRUE "), ("custom_2", " notes ")]),
        )
        .unwrap();
        assert_eq!(answer.answers_by_question, vec![vec!["prod".to_string()], vec!["lint".into(), "test".into()], vec![]]);
        assert_eq!(answer.custom_answers, vec![None, None, Some("notes".to_string())]);
        let by_label = parse_form_submission(&multi, &form(&[("pick_0", "Production"), ("opt_1_1", "yes"), ("opt_1_0", "0"), ("custom_2", "x")])).unwrap();
        assert_eq!(by_label.answers_by_question, vec![vec!["prod".to_string()], vec!["test".to_string()], vec![]]);
        // A typed answer stands beside a pick; both are kept.
        let both = parse_form_submission(&multi, &form(&[("pick_0", "0"), ("custom_0", "canary"), ("custom_2", "x")])).unwrap();
        assert_eq!(both.answers_by_question[0], vec!["staging".to_string()]);
        assert_eq!(both.custom_answers[0].as_deref(), Some("canary"));
        // Several questions: a multi-select may stay empty, a single choice or a text may not.
        assert!(parse_form_submission(&multi, &form(&[("pick_0", "0"), ("custom_2", "x")])).is_some());
        assert_eq!(parse_form_submission(&multi, &form(&[("pick_0", "0")])), None);
        assert_eq!(parse_form_submission(&multi, &form(&[("custom_2", "x")])), None);
        // An index out of range or an unknown value is no pick.
        assert_eq!(parse_form_submission(&multi, &form(&[("pick_0", "7"), ("custom_2", "x")])), None);
        assert_eq!(parse_form_submission(&multi, &form(&[("pick_0", "-1"), ("custom_2", "x")])), None);
        // One question: nothing filled in is no answer; a lone multi-select needs a pick or text.
        let single = single_question();
        assert_eq!(parse_form_submission(&single, &form(&[])), None);
        assert_eq!(parse_form_submission(&single, &form(&[("custom_0", "   ")])), None);
        let typed = parse_form_submission(&single, &form(&[("custom_0", " canary ")])).unwrap();
        assert_eq!(typed.answers_by_question, vec![Vec::<String>::new()]);
        assert_eq!(typed.custom_answers, vec![Some("canary".to_string())]);
        let lone_multi = &multi[1..2];
        assert_eq!(parse_form_submission(lone_multi, &form(&[("opt_0_0", "false")])), None);
        assert!(parse_form_submission(lone_multi, &form(&[("opt_0_1", "1")])).is_some());
        assert_eq!(parse_form_submission(&[], &form(&[("custom_0", "x")])), None);
        // A text-only question ignores a pick field.
        let text_only = vec![AskQuestion { is_text_only: true, options: single[0].options.clone(), ..AskQuestion::new("q0", "Why?") }];
        assert_eq!(parse_form_submission(&text_only, &form(&[("pick_0", "0")])), None);
    }
}
