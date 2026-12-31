//! The session launcher card (`FeishuStreamingCardBuilder.makeSessionLauncherCard` in
//! `Sources/Fugue/FeishuCard20Builder.swift`): the Fugue session, the agent, its model, and a
//! form with the directory, the effort, fast mode and the first prompt.

use serde_json::Value;

use crate::card20::{
    callback_value, escape_markdown_inline, make_button_element, make_card_shell, make_checker_element,
    make_form_element, make_input_element, make_markdown_element, make_select_static_element, Element,
    FeishuCard20, LauncherOption, MAX_HEADER_TITLE_LENGTH,
};
use crate::redact::redact_sensitive_audit_patterns;
use fugue_conversations::i18n::l;
use fugue_conversations::lf;

/// `AgentModelValidation.defaultModelSentinel` / `customModelSentinel` / `defaultEffortSentinel`.
pub const DEFAULT_MODEL: &str = "default";
pub const CUSTOM_MODEL: &str = "__custom__";
pub const DEFAULT_EFFORT: &str = "default";

/// Where an Agent Relay comes from (`FeishuRelaySourceCardContext`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RelaySourceCardContext {
    pub source_agent_name: String,
    pub source_workspace_name: String,
    pub source_display_path: String,
}

/// Everything the launcher card shows (`makeSessionLauncherCard`'s parameters).
#[derive(Debug, Clone, Default)]
pub struct LauncherCardInput {
    pub session_options: Vec<LauncherOption>,
    pub selected_session_value: String,
    pub is_new_session: bool,
    pub is_new_window: bool,
    /// The agent options (`FeishuLauncherAgent.allCases`: raw value, option label).
    pub agent_options: Vec<LauncherOption>,
    pub selected_agent: String,
    pub model_options: Vec<LauncherOption>,
    pub selected_model_value: String,
    pub custom_model: String,
    pub effort_options: Vec<LauncherOption>,
    pub selected_effort_value: String,
    pub supports_fast_mode: bool,
    pub fast_mode: bool,
    pub custom_directory: String,
    pub custom_session_name: String,
    pub initial_prompt: String,
    pub relay_source: Option<RelaySourceCardContext>,
    pub relay_role_options: Vec<LauncherOption>,
    pub selected_relay_role_value: String,
    pub quoted_context_preview: Option<String>,
    pub mention_open_id: Option<String>,
}

fn grey_label(text: &str, margin: &str) -> Element {
    make_markdown_element(format!("<font color='grey'>{}</font>", escape_markdown_inline(text)), margin)
}

pub fn make_session_launcher_card(input: &LauncherCardInput) -> FeishuCard20 {
    let mut elements: Vec<Element> = Vec::new();

    if let Some(relay) = &input.relay_source {
        let note = lf!(
            "Source: %@ (%@) — packages transcript, Git diff & terminal snapshot",
            relay.source_agent_name.clone(),
            relay.source_workspace_name.clone()
        );
        elements.push(make_markdown_element(
            format!("<font color='grey'>📤 {}</font>", escape_markdown_inline(&note)),
            "2px 16px 2px 16px",
        ));
    } else if let Some(preview) = input
        .quoted_context_preview
        .as_deref()
        .map(str::trim)
        .filter(|p| !p.is_empty())
    {
        let clean = redact_sensitive_audit_patterns(preview, false);
        let compact = clean
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty())
            .take(4)
            .collect::<Vec<_>>()
            .join(" / ");
        let clipped = if compact.chars().count() > 220 {
            format!("{}…", compact.chars().take(220).collect::<String>())
        } else {
            compact
        };
        elements.push(make_markdown_element(
            format!(
                "<font color='grey'>📎 **{}**\n{}</font>",
                escape_markdown_inline(&l("Attached quoted/forwarded context")),
                escape_markdown_inline(&clipped)
            ),
            "2px 16px 4px 16px",
        ));
    }

    // 1. The Fugue session.
    elements.push(grey_label(&l("Fugue Session"), "2px 16px 0px 16px"));
    elements.push(make_select_static_element(
        "session_target",
        &l("Select Fugue Session"),
        Some(&input.selected_session_value),
        &input.session_options,
        Some(callback_value(&[("op", "launcher_select_session")])),
        "0px 16px 2px 16px",
    ));

    // 2. The agent.
    let agent_label = if input.relay_source.is_some() { l("Target Agent") } else { l("Coding Agent") };
    elements.push(grey_label(&agent_label, "2px 16px 0px 16px"));
    elements.push(make_select_static_element(
        "agent_target",
        &l("Select Agent"),
        Some(&input.selected_agent),
        &input.agent_options,
        Some(callback_value(&[("op", "launcher_select_agent")])),
        "0px 16px 2px 16px",
    ));

    // 3. The model.
    elements.push(grey_label(&l("Model"), "2px 16px 0px 16px"));
    elements.push(make_select_static_element(
        "model_target",
        &l("Select Model"),
        Some(&input.selected_model_value),
        &input.model_options,
        Some(callback_value(&[("op", "launcher_select_model")])),
        "0px 16px 2px 16px",
    ));

    // 4. The form: directory and name, custom model, handoff role, effort, fast mode, prompt.
    let mut form: Vec<Element> = Vec::new();
    if input.is_new_session || input.is_new_window {
        let title = if input.is_new_window {
            l("New Window Directory & Name")
        } else {
            l("New Session Directory & Name")
        };
        form.push(grey_label(&title, "0px"));
        form.push(make_input_element(
            "custom_cwd",
            &l("Working directory (e.g. ~/repos/Fugue)"),
            false,
            Some(&input.custom_directory),
            "0px",
        ));
        form.push(make_input_element(
            "session_name",
            &l("Session name (optional, leave blank for auto)"),
            false,
            Some(&input.custom_session_name),
            "0px",
        ));
    }
    if input.selected_model_value == CUSTOM_MODEL {
        form.push(make_input_element(
            "custom_model",
            &l("Enter custom model ID (e.g. claude-opus-5-5)"),
            false,
            Some(&input.custom_model),
            "0px",
        ));
    }
    if input.relay_source.is_some() && !input.relay_role_options.is_empty() {
        form.push(grey_label(&l("Handoff Role"), "0px"));
        form.push(make_select_static_element(
            "relay_role",
            &l("Handoff Role"),
            Some(&input.selected_relay_role_value),
            &input.relay_role_options,
            None,
            "0px",
        ));
    }
    if !input.effort_options.is_empty() {
        form.push(grey_label(&l("Reasoning Effort"), "0px"));
        form.push(make_select_static_element(
            "effort",
            &l("Select Reasoning Effort"),
            Some(&input.selected_effort_value),
            &input.effort_options,
            None,
            "0px",
        ));
    }
    if input.supports_fast_mode {
        form.push(make_checker_element(
            "fast_mode",
            &l("⚡ Fast Mode (priority inference)"),
            input.fast_mode,
            "0px",
        ));
    }
    let clean_prompt = redact_sensitive_audit_patterns(input.initial_prompt.trim(), false);
    let (prompt_label, prompt_placeholder) = if input.relay_source.is_some() {
        (l("Handoff Instruction"), l("Optional handoff focus or extra instructions…"))
    } else {
        (l("Initial Prompt"), l("Initial prompt (optional — leave blank to launch only)"))
    };
    form.push(grey_label(&prompt_label, "0px"));
    form.push(make_input_element("prompt", &prompt_placeholder, true, Some(&clean_prompt), "0px"));
    let submit_title = if input.relay_source.is_some() {
        format!("🚀 {}", l("Start Agent Relay"))
    } else if !clean_prompt.is_empty() {
        l("Create & Send")
    } else {
        l("Create & Open Thread")
    };
    form.push(Element::Button(make_button_element(
        &submit_title,
        "primary_filled",
        callback_value(&[("op", "launcher_submit")]),
        Some("launcher_submit_btn"),
        Some("submit"),
        "fill",
        "medium",
        "0px",
    )));
    elements.push(make_form_element("launcher_form", form, "2px 16px 0px 16px"));
    elements.push(Element::Button(make_button_element(
        &l("Cancel"),
        "default",
        callback_value(&[("op", "launcher_cancel")]),
        None,
        None,
        "fill",
        "medium",
        "2px 16px 0px 16px",
    )));

    if let Some(relay) = &input.relay_source {
        let from_tag = lf!("From %@", relay.source_agent_name.clone());
        let subtitle = if relay.source_display_path.is_empty() {
            escape_markdown_inline(&relay.source_workspace_name)
        } else {
            escape_markdown_inline(&format!("{} · {}", relay.source_workspace_name, relay.source_display_path))
        };
        let title = format!("⇄ {}", l("Agent Relay"));
        return make_card_shell(
            &title,
            &from_tag,
            "blue",
            &subtitle,
            &format!("{title} · {from_tag}"),
            None,
            input.mention_open_id.as_deref(),
            MAX_HEADER_TITLE_LENGTH,
            elements,
        );
    }
    make_card_shell(
        &l("New Session"),
        &l("Launcher"),
        "blue",
        "Fugue × Feishu",
        &l("New Session"),
        None,
        input.mention_open_id.as_deref(),
        MAX_HEADER_TITLE_LENGTH,
        elements,
    )
}

pub fn build_session_launcher_card_object(input: &LauncherCardInput) -> Value {
    make_session_launcher_card(input).to_json_value()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn opt(value: &str, label: &str) -> LauncherOption {
        LauncherOption { value: value.into(), label: label.into() }
    }

    fn input() -> LauncherCardInput {
        LauncherCardInput {
            session_options: vec![opt("session:s1", "🟢 Work · ~ (1 Tab · Active)"), opt("new_session", "➕ New Fugue Session…")],
            selected_session_value: "session:s1".into(),
            agent_options: vec![opt("codex", "Codex"), opt("claude", "Claude Code")],
            selected_agent: "codex".into(),
            model_options: vec![opt(DEFAULT_MODEL, "Use CLI default"), opt(CUSTOM_MODEL, "✏️ Custom model…")],
            selected_model_value: DEFAULT_MODEL.into(),
            effort_options: vec![opt(DEFAULT_EFFORT, "Use model default"), opt("high", "High")],
            selected_effort_value: DEFAULT_EFFORT.into(),
            supports_fast_mode: true,
            custom_directory: "~/repos".into(),
            ..Default::default()
        }
    }

    fn find_named<'a>(v: &'a Value, name: &str) -> Option<&'a Value> {
        match v {
            Value::Object(map) => {
                if map.get("name") == Some(&json!(name)) {
                    return Some(v);
                }
                map.values().find_map(|c| find_named(c, name))
            }
            Value::Array(items) => items.iter().find_map(|c| find_named(c, name)),
            _ => None,
        }
    }

    fn texts(v: &Value) -> String {
        v.to_string()
    }

    #[test]
    fn an_existing_session_card_has_the_pickers_and_a_form_without_the_directory() {
        let card = build_session_launcher_card_object(&input());
        assert_eq!(card["schema"], json!("2.0"));
        let session = find_named(&card, "session_target").unwrap();
        assert_eq!(session["initial_option"], json!("session:s1"));
        assert_eq!(session["behaviors"][0]["value"]["op"], json!("launcher_select_session"));
        assert_eq!(find_named(&card, "agent_target").unwrap()["initial_option"], json!("codex"));
        assert_eq!(find_named(&card, "model_target").unwrap()["behaviors"][0]["value"]["op"], json!("launcher_select_model"));
        assert!(find_named(&card, "custom_cwd").is_none(), "an existing session has no directory field");
        assert!(find_named(&card, "custom_model").is_none());
        assert!(find_named(&card, "effort").is_some());
        assert_eq!(find_named(&card, "fast_mode").unwrap()["tag"], json!("checker"));
        let submit = find_named(&card, "launcher_submit_btn").unwrap();
        assert_eq!(submit["form_action_type"], json!("submit"));
        assert_eq!(submit["behaviors"][0]["value"]["op"], json!("launcher_submit"));
        assert!(texts(&card).contains("launcher_cancel"));
    }

    #[test]
    fn a_new_session_asks_for_directory_and_name_and_a_custom_model_for_its_id() {
        let mut i = input();
        i.is_new_session = true;
        i.selected_session_value = "new_session".into();
        i.selected_model_value = CUSTOM_MODEL.into();
        i.custom_model = "gpt-x".into();
        i.supports_fast_mode = false;
        i.effort_options.clear();
        let card = build_session_launcher_card_object(&i);
        assert_eq!(find_named(&card, "custom_cwd").unwrap()["default_value"], json!("~/repos"));
        assert!(find_named(&card, "session_name").is_some());
        assert_eq!(find_named(&card, "custom_model").unwrap()["default_value"], json!("gpt-x"));
        assert!(find_named(&card, "effort").is_none());
        assert!(find_named(&card, "fast_mode").is_none());
    }

    #[test]
    fn a_prompt_changes_the_submit_title_and_is_redacted() {
        fugue_conversations::i18n::set_thread_language(fugue_conversations::i18n::Language::English);
        let mut i = input();
        let empty = build_session_launcher_card_object(&i);
        assert!(texts(&empty).contains("Create & Open Thread"));
        i.initial_prompt = "  fix the build  ".into();
        let card = build_session_launcher_card_object(&i);
        assert_eq!(find_named(&card, "prompt").unwrap()["default_value"], json!("fix the build"));
        assert!(texts(&card).contains("Create & Send"));
    }

    #[test]
    fn a_relay_card_names_its_source_and_offers_the_handoff_role() {
        fugue_conversations::i18n::set_thread_language(fugue_conversations::i18n::Language::English);
        let mut i = input();
        i.relay_source = Some(RelaySourceCardContext {
            source_agent_name: "Claude Code".into(),
            source_workspace_name: "Work".into(),
            source_display_path: "~/repos".into(),
        });
        i.relay_role_options = vec![opt("implement_plan", "Plan · Implement")];
        i.selected_relay_role_value = "implement_plan".into();
        let card = build_session_launcher_card_object(&i);
        let s = texts(&card);
        assert!(s.contains("Agent Relay"), "{s}");
        assert!(s.contains("From Claude Code"));
        assert!(find_named(&card, "relay_role").is_some());
        assert!(s.contains("Start Agent Relay"));
        assert!(s.contains("Target Agent"));
    }

    #[test]
    fn quoted_context_shows_four_lines_at_most() {
        let mut i = input();
        i.quoted_context_preview = Some("a\n\nb\nc\nd\ne".into());
        let card = build_session_launcher_card_object(&i);
        let s = texts(&card);
        assert!(s.contains("a / b / c / d"), "{s}");
        assert!(!s.contains("d / e"));
    }
}
