//! Feishu Card JSON 2.0 as the Mac app builds it: the typed document model, the card shell
//! (header line, tag, mention footer), its elements, and the launcher status and topic root
//! cards. A port of `FeishuCard20` and parts of `FeishuStreamingCardBuilder`
//! (Sources/Fugue/FeishuCard20Builder.swift), so cards the server sends look like the app's.

use crate::i18n::l;
use crate::redact::redact_secrets;
use regex::Regex;
use serde::{Serialize, Serializer};
use serde_json::Value;
use std::collections::BTreeMap;
use std::sync::OnceLock;

/// Hard encoded-JSON ceiling per Card 2.0 payload (Feishu rejects payloads > 30 KB).
pub const MAX_ENCODED_CARD_BYTES: usize = 29_500;
pub const MAX_HEADER_TITLE_LENGTH: usize = 80;
/// `FeishuScheduleTitleTemplate.maxRenderedLength`.
pub const MAX_CUSTOM_HEADER_TITLE_LENGTH: usize = 120;
pub const MENTION_FOOTER_ELEMENT_ID: &str = "fugue_card_mention_footer";

// MARK: - Document model

#[derive(Debug, Clone, Serialize)]
pub struct FeishuCard20 {
    pub schema: String,
    pub config: Config,
    pub body: Body,
}

#[derive(Debug, Clone, Serialize)]
pub struct Config {
    pub width_mode: String,
    pub update_multi: bool,
    pub summary: Summary,
    pub style: Style,
}

#[derive(Debug, Clone, Serialize)]
pub struct Summary {
    pub content: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct Style {
    pub color: ColorPalette,
}

#[derive(Debug, Clone, Serialize)]
pub struct ColorPalette {
    pub mm_ink: AdaptiveColor,
}

#[derive(Debug, Clone, Serialize)]
pub struct AdaptiveColor {
    pub light_mode: String,
    pub dark_mode: String,
}

impl Config {
    pub fn new(summary: impl Into<String>) -> Self {
        Self {
            width_mode: "fill".into(),
            update_multi: true,
            summary: Summary { content: summary.into() },
            style: Style {
                color: ColorPalette {
                    mm_ink: AdaptiveColor {
                        light_mode: "rgba(28,31,36,1)".into(),
                        dark_mode: "rgba(244,246,248,1)".into(),
                    },
                },
            },
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct Body {
    pub direction: String,
    pub horizontal_spacing: String,
    pub vertical_spacing: String,
    pub padding: String,
    pub elements: Vec<Element>,
}

impl Body {
    pub fn new(padding: impl Into<String>, elements: Vec<Element>) -> Self {
        Self {
            direction: "vertical".into(),
            horizontal_spacing: "8px".into(),
            vertical_spacing: "6px".into(),
            padding: padding.into(),
            elements,
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct PlainText {
    pub tag: String,
    pub content: String,
}

impl PlainText {
    pub fn new(content: impl Into<String>) -> Self {
        Self { tag: "plain_text".into(), content: content.into() }
    }
}

/// A button's or select's behaviour: a callback with its value, or a link.
#[derive(Debug, Clone)]
pub enum Behavior {
    Callback(BTreeMap<String, String>),
    OpenUrl(String),
}

impl Serialize for Behavior {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeMap;
        let mut map = s.serialize_map(Some(2))?;
        match self {
            Self::Callback(value) => {
                map.serialize_entry("type", "callback")?;
                map.serialize_entry("value", value)?;
            }
            Self::OpenUrl(url) => {
                map.serialize_entry("type", "open_url")?;
                map.serialize_entry("default_url", url)?;
            }
        }
        map.end()
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct SelectOption {
    pub text: PlainText,
    pub value: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct Column {
    pub tag: String,
    pub width: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub weight: Option<i64>,
    pub elements: Vec<Element>,
}

#[derive(Debug, Clone, Serialize)]
pub struct StandardIcon {
    pub tag: String,
    pub token: String,
    pub color: String,
    pub size: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct CollapsibleHeader {
    pub title: MarkdownTitle,
    pub vertical_align: String,
    pub padding: String,
    pub icon: StandardIcon,
    pub icon_position: String,
    pub icon_expanded_angle: i64,
}

#[derive(Debug, Clone, Serialize)]
pub struct MarkdownTitle {
    pub tag: String,
    pub content: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct Border {
    pub color: String,
    pub corner_radius: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct MarkdownElement {
    pub tag: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub element_id: Option<String>,
    pub content: String,
    pub text_align: String,
    pub text_size: String,
    pub margin: String,
}

impl MarkdownElement {
    pub fn new(content: impl Into<String>, margin: impl Into<String>) -> Self {
        Self {
            tag: "markdown".into(),
            element_id: None,
            content: content.into(),
            text_align: "left".into(),
            text_size: "normal".into(),
            margin: margin.into(),
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct HrElement {
    pub tag: String,
    pub margin: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct FormElement {
    pub tag: String,
    pub name: String,
    pub direction: String,
    pub vertical_spacing: String,
    pub margin: String,
    pub elements: Vec<Element>,
}

#[derive(Debug, Clone, Serialize)]
pub struct InputElement {
    pub tag: String,
    pub name: String,
    pub input_type: String,
    pub width: String,
    pub max_length: i64,
    pub margin: String,
    pub placeholder: PlainText,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rows: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub auto_resize: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub max_rows: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub default_value: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct SelectStaticElement {
    pub tag: String,
    pub name: String,
    pub behaviors: Vec<Behavior>,
    pub width: String,
    pub margin: String,
    pub placeholder: PlainText,
    pub options: Vec<SelectOption>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub initial_option: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct CheckerElement {
    pub tag: String,
    pub name: String,
    pub text: PlainText,
    pub checked: bool,
    pub margin: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct ButtonElement {
    pub tag: String,
    pub text: PlainText,
    #[serde(rename = "type")]
    pub kind: String,
    pub width: String,
    pub size: String,
    pub margin: String,
    pub behaviors: Vec<Behavior>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub form_action_type: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct ColumnSetElement {
    pub tag: String,
    pub flex_mode: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub horizontal_spacing: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub background_style: Option<String>,
    pub margin: String,
    pub columns: Vec<Column>,
}

#[derive(Debug, Clone, Serialize)]
pub struct CollapsiblePanelElement {
    pub tag: String,
    pub expanded: bool,
    pub vertical_spacing: String,
    pub padding: String,
    pub margin: String,
    pub header: CollapsibleHeader,
    pub border: Border,
    pub elements: Vec<Element>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(untagged)]
pub enum Element {
    Markdown(MarkdownElement),
    Hr(HrElement),
    Form(FormElement),
    Input(InputElement),
    SelectStatic(SelectStaticElement),
    Checker(CheckerElement),
    Button(ButtonElement),
    ColumnSet(ColumnSetElement),
    CollapsiblePanel(CollapsiblePanelElement),
}

impl Element {
    pub fn to_json_value(&self) -> Value {
        serde_json::to_value(self).unwrap_or(Value::Null)
    }
}

impl FeishuCard20 {
    pub fn new(config: Config, body: Body) -> Self {
        Self { schema: "2.0".into(), config, body }
    }

    pub fn to_json_value(&self) -> Value {
        serde_json::to_value(self).unwrap_or(Value::Null)
    }

    /// The card as Feishu takes it (`JSONEncoder` without escaped slashes).
    pub fn encoded(&self) -> String {
        serde_json::to_string(self).unwrap_or_default()
    }
}

// MARK: - Activity state and layout

/// The state an agent's topic shows (`FeishuAgentActivityState`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AgentActivityState {
    Idle,
    Working,
    Blocked,
    Done,
    Error,
    Exited,
}

impl AgentActivityState {
    pub fn raw(self) -> &'static str {
        match self {
            Self::Idle => "idle",
            Self::Working => "working",
            Self::Blocked => "blocked",
            Self::Done => "done",
            Self::Error => "error",
            Self::Exited => "exited",
        }
    }

    pub fn text_tag_color(self) -> &'static str {
        match self {
            Self::Working => "blue",
            Self::Blocked => "orange",
            Self::Done => "green",
            Self::Error => "red",
            Self::Idle | Self::Exited => "neutral",
        }
    }

    pub fn badge_emoji(self) -> &'static str {
        match self {
            Self::Working => "⚡",
            Self::Blocked => "⏳",
            Self::Done => "✅",
            Self::Error => "⚠️",
            Self::Idle => "💤",
            Self::Exited => "⏹",
        }
    }

    pub fn label(self) -> String {
        l(match self {
            Self::Working => "Working",
            Self::Blocked => "Waiting for you",
            Self::Done => "Done",
            Self::Error => "Failed",
            Self::Idle => "Idle",
            Self::Exited => "Exited",
        })
    }
}

/// How a session is shown in a conversation (`FeishuSessionLayout`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SessionLayout {
    /// A root card, its output as replies in the card's thread.
    #[default]
    Topic,
    /// A group bound to one tab: its cards are ordinary chat messages.
    Flat,
}

/// One choice of a select (`FeishuLauncherOption`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LauncherOption {
    pub label: String,
    pub value: String,
}

// MARK: - Text helpers

pub fn escape_markdown_inline(text: &str) -> String {
    text.replace('\n', " ")
}

/// A topic root card title on one line, at most `max_length` characters (default 120).
pub fn truncated_topic_title(raw: &str, max_length: usize) -> String {
    let collapsed = raw.replace("\r\n", " ").replace(['\n', '\r'], " ");
    let collapsed = collapsed.trim().to_string();
    if max_length < 2 || collapsed.chars().count() <= max_length {
        return collapsed;
    }
    let mut out: String = collapsed.chars().take(max_length - 1).collect();
    out.push('…');
    out
}

/// A Feishu user `open_id` (`ou_…`), trimmed, or None when absent or malformed.
pub fn sanitized_mention_open_id(raw: Option<&str>) -> Option<String> {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| Regex::new(r"^ou_[A-Za-z0-9_-]+$").expect("static regex"));
    let trimmed = raw?.trim();
    (!trimmed.is_empty() && re.is_match(trimmed)).then(|| trimmed.to_string())
}

fn is_horizontal_whitespace(c: char) -> bool {
    c == ' ' || c == '\t' || (!c.is_ascii() && c.is_whitespace() && !is_newline(c))
}

fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// `FeishuTranscriptExtractor.truncateInline`: `text` on one line (line breaks become one space,
/// runs of spaces kept between words, leading and trailing ones dropped), cut to `max_length`
/// characters with `…`.
pub fn truncate_inline(text: &str, max_length: usize) -> String {
    if text.is_empty() {
        return String::new();
    }
    let limit = max_length;
    let mut result: Vec<char> = Vec::new();
    let mut pending: Vec<char> = Vec::new();
    let mut has_content = false;
    let mut needs_line_separator = false;
    let mut truncated = false;
    for ch in text.chars() {
        if is_newline(ch) {
            pending.clear();
            if has_content {
                needs_line_separator = true;
            }
            continue;
        }
        if is_horizontal_whitespace(ch) {
            if has_content && !needs_line_separator {
                pending.push(ch);
            }
            continue;
        }
        if needs_line_separator {
            needs_line_separator = false;
            if result.len() < limit {
                result.push(' ');
            } else {
                truncated = true;
                break;
            }
        } else if !pending.is_empty() {
            if result.len() + pending.len() > limit {
                for sp in &pending {
                    if result.len() < limit {
                        result.push(*sp);
                    } else {
                        break;
                    }
                }
                truncated = true;
                break;
            }
            result.append(&mut pending);
        }
        has_content = true;
        if result.len() < limit {
            result.push(ch);
        } else {
            truncated = true;
            break;
        }
    }
    if truncated {
        let keep = max_length.saturating_sub(1).max(1);
        let mut out: String = if result.len() > keep {
            result[..keep].iter().collect()
        } else {
            result.iter().collect()
        };
        out.push('…');
        return out;
    }
    result.into_iter().collect()
}

/// A window or tab title for a card header: no session UUIDs, no repeated agent name, no pipes
/// (`"Test | Fugue | 01a1c98b-24ad-..."` → `"Test · Fugue"`), at most 42 characters.
pub fn clean_card_subtitle(raw: &str, agent_name: &str) -> String {
    truncate_inline(&card_subtitle_text(raw, agent_name), 42)
}

/// The session name a topic card shows, untruncated: the tab title, or the workspace name when
/// the tab title only names the agent. Empty while neither says more than the agent's name.
pub fn session_display_name(tab_title: &str, workspace_name: &str, agent_name: &str) -> String {
    let from_tab = card_subtitle_text(tab_title, agent_name);
    if from_tab.is_empty() {
        card_subtitle_text(workspace_name, agent_name)
    } else {
        from_tab
    }
}

pub fn card_subtitle_text(raw: &str, agent_name: &str) -> String {
    static UUID_TOKEN: OnceLock<Regex> = OnceLock::new();
    let uuid_token = UUID_TOKEN.get_or_init(|| {
        Regex::new(r"^[0-9a-fA-F]{6,}(?:-[0-9a-fA-F]{2,})+(?:\.{2,3}|…)?$").expect("static regex")
    });
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let lower_agent = agent_name.trim().to_lowercase();
    let normalized = trimmed.replace(" | ", "|");
    normalized
        .split('|')
        .flat_map(|part| part.split(" · "))
        .map(str::trim)
        .filter(|token| !token.is_empty() && token.to_lowercase() != lower_agent && !uuid_token.is_match(token))
        .collect::<Vec<_>>()
        .join(" · ")
}

// MARK: - Elements

pub fn make_markdown_element(content: impl Into<String>, margin: &str) -> Element {
    Element::Markdown(MarkdownElement::new(content, margin))
}

/// `makeMarkdownElement` with its default margin.
pub fn markdown(content: impl Into<String>) -> Element {
    make_markdown_element(content, "2px 16px 0px 16px")
}

pub fn make_form_element(name: &str, elements: Vec<Element>, margin: &str) -> Element {
    Element::Form(FormElement {
        tag: "form".into(),
        name: name.into(),
        direction: "vertical".into(),
        vertical_spacing: "8px".into(),
        margin: margin.into(),
        elements,
    })
}

pub fn make_input_element(
    name: &str,
    placeholder: &str,
    multiline: bool,
    default_value: Option<&str>,
    margin: &str,
) -> Element {
    Element::Input(InputElement {
        tag: "input".into(),
        name: name.into(),
        input_type: if multiline { "multiline_text" } else { "text" }.into(),
        width: "fill".into(),
        max_length: 1000,
        margin: margin.into(),
        placeholder: PlainText::new(placeholder),
        rows: multiline.then_some(2),
        auto_resize: multiline.then_some(true),
        max_rows: multiline.then_some(6),
        default_value: default_value.filter(|v| !v.is_empty()).map(String::from),
    })
}

pub fn make_select_static_element(
    name: &str,
    placeholder: &str,
    initial_option: Option<&str>,
    options: &[LauncherOption],
    callback_value: Option<BTreeMap<String, String>>,
    margin: &str,
) -> Element {
    let behaviors = match callback_value {
        Some(v) if !v.is_empty() => vec![Behavior::Callback(v)],
        _ => Vec::new(),
    };
    let initial = initial_option
        .filter(|candidate| options.iter().any(|o| o.value == *candidate))
        .map(String::from);
    Element::SelectStatic(SelectStaticElement {
        tag: "select_static".into(),
        name: name.into(),
        behaviors,
        width: "fill".into(),
        margin: margin.into(),
        placeholder: PlainText::new(placeholder),
        options: options
            .iter()
            .map(|o| SelectOption {
                text: PlainText::new(o.label.chars().take(80).collect::<String>()),
                value: o.value.clone(),
            })
            .collect(),
        initial_option: initial,
    })
}

pub fn make_checker_element(name: &str, label: &str, checked: bool, margin: &str) -> Element {
    Element::Checker(CheckerElement {
        tag: "checker".into(),
        name: name.into(),
        text: PlainText::new(label),
        checked,
        margin: margin.into(),
    })
}

/// A callback button (`makeButtonElement`; Swift defaults: width `fill`, size `medium`, margin `0px`).
#[allow(clippy::too_many_arguments)]
pub fn make_button_element(
    title: &str,
    kind: &str,
    value: BTreeMap<String, String>,
    name: Option<&str>,
    form_action_type: Option<&str>,
    width: &str,
    size: &str,
    margin: &str,
) -> ButtonElement {
    ButtonElement {
        tag: "button".into(),
        text: PlainText::new(title),
        kind: kind.into(),
        width: width.into(),
        size: size.into(),
        margin: margin.into(),
        behaviors: vec![Behavior::Callback(value)],
        name: name.filter(|n| !n.is_empty()).map(String::from),
        form_action_type: form_action_type.filter(|t| !t.is_empty()).map(String::from),
    }
}

/// A link button (`makeOpenURLButtonElement`; Swift defaults: width `default`, size `small`).
pub fn make_open_url_button_element(title: &str, kind: &str, url: &str, width: &str, size: &str, margin: &str) -> ButtonElement {
    ButtonElement {
        tag: "button".into(),
        text: PlainText::new(title),
        kind: kind.into(),
        width: width.into(),
        size: size.into(),
        margin: margin.into(),
        behaviors: vec![Behavior::OpenUrl(url.into())],
        name: None,
        form_action_type: None,
    }
}

pub fn make_horizontal_button_row_element(buttons: Vec<ButtonElement>, margin: &str) -> Element {
    Element::ColumnSet(ColumnSetElement {
        tag: "column_set".into(),
        flex_mode: "none".into(),
        horizontal_spacing: Some("8px".into()),
        background_style: None,
        margin: margin.into(),
        columns: buttons
            .into_iter()
            .map(|b| Column { tag: "column".into(), width: "auto".into(), weight: None, elements: vec![Element::Button(b)] })
            .collect(),
    })
}

pub fn make_context_footer_element(text: &str) -> Element {
    context_band(escape_markdown_inline(text), None)
}

/// The grey band at the bottom of a card holding `content` (markdown, already escaped).
fn context_band(content: String, element_id: Option<&str>) -> Element {
    let mut md = MarkdownElement::new(format!("<font color='grey'>{content}</font>"), "8px 16px 8px 16px");
    md.text_size = "small".into();
    md.element_id = element_id.map(str::to_string);
    Element::ColumnSet(ColumnSetElement {
        tag: "column_set".into(),
        flex_mode: "none".into(),
        horizontal_spacing: None,
        background_style: Some("grey-50".into()),
        margin: "8px 0px 0px 0px".into(),
        columns: vec![Column {
            tag: "column".into(),
            width: "weighted".into(),
            weight: Some(1),
            elements: vec![Element::Markdown(md)],
        }],
    })
}

/// `["k": "v"]` callback values.
pub fn callback_value(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
    pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect()
}

// MARK: - Card shell

/// The frame every card shares: a header line (bold title, tag, grey subtitle), `elements`, a
/// "Sent to: @someone" footer when `mention_open_id` is a valid `ou_…`, and an optional context
/// footer. Title, subtitle and summary are redacted.
#[allow(clippy::too_many_arguments)]
pub fn make_card_shell(
    title: &str,
    tag_text: &str,
    tag_color: &str,
    subtitle_meta: &str,
    summary: &str,
    footer: Option<&str>,
    mention_open_id: Option<&str>,
    max_title_length: usize,
    elements: Vec<Element>,
) -> FeishuCard20 {
    let safe_title = redact_secrets(title);
    let safe_subtitle = redact_secrets(subtitle_meta);
    let safe_summary = redact_secrets(summary);

    let shown_title: String = safe_title.chars().take(max_title_length).collect();
    let mut header_line = format!(
        "<font color='mm_ink'>**{}**</font>  <text_tag color='{}'>{}</text_tag>",
        escape_markdown_inline(&shown_title),
        tag_color,
        escape_markdown_inline(tag_text)
    );
    if !safe_subtitle.is_empty() {
        header_line.push_str(&format!("  <font color='grey'>{safe_subtitle}</font>"));
    }

    let mut body_elements = vec![make_markdown_element(header_line, "14px 16px 2px 16px")];
    body_elements.extend(elements);

    let sent_to = sanitized_mention_open_id(mention_open_id)
        .map(|open_id| crate::lf!("Sent to: %@", format!("<at id={open_id}></at>")));
    let footer = footer.filter(|f| !f.is_empty());
    let (has_mention_footer, has_footer) = match (sent_to, footer) {
        // Both on one line of the grey band: whom the card was sent to, then the context.
        (Some(sent_to), Some(f)) => {
            let line = format!("{sent_to} · {}", escape_markdown_inline(f));
            body_elements.push(context_band(line, Some(MENTION_FOOTER_ELEMENT_ID)));
            (true, true)
        }
        (Some(sent_to), None) => {
            body_elements.push(Element::Hr(HrElement { tag: "hr".into(), margin: "2px 16px 0px 16px".into() }));
            let mut md = MarkdownElement::new(format!("<font color='grey'>{sent_to}</font>"), "0px 16px 0px 16px");
            md.element_id = Some(MENTION_FOOTER_ELEMENT_ID.into());
            md.text_size = "notation".into();
            body_elements.push(Element::Markdown(md));
            (true, false)
        }
        (None, Some(f)) => {
            body_elements.push(make_context_footer_element(f));
            (false, true)
        }
        (None, None) => (false, false),
    };

    let bottom_padding = if has_footer {
        "0px"
    } else if has_mention_footer {
        "0px 0px 8px 0px"
    } else {
        "0px 0px 14px 0px"
    };

    FeishuCard20::new(
        Config::new(safe_summary.chars().take(200).collect::<String>()),
        Body::new(bottom_padding, body_elements),
    )
}

// MARK: - Launcher status card

/// A status card with a title, a tag and a markdown body (`makeLauncherStatusCard`).
/// `subtitle_meta` is `Fugue × Feishu` in the app unless a caller names another;
/// `max_title_length` is `MAX_HEADER_TITLE_LENGTH` unless the title is a custom one.
pub fn make_launcher_status_card(
    title: &str,
    tag_text: &str,
    tag_color: &str,
    subtitle_meta: &str,
    body_markdown: &str,
    mention_open_id: Option<&str>,
    max_title_length: usize,
) -> FeishuCard20 {
    make_card_shell(
        title,
        tag_text,
        tag_color,
        &escape_markdown_inline(subtitle_meta),
        &format!("{title} · {tag_text}"),
        None,
        mention_open_id,
        max_title_length,
        vec![markdown(redact_secrets(body_markdown))],
    )
}

pub const DEFAULT_STATUS_SUBTITLE: &str = "Fugue × Feishu";

pub fn build_launcher_status_card_object(
    title: &str,
    tag_text: &str,
    tag_color: &str,
    subtitle_meta: &str,
    body_markdown: &str,
    mention_open_id: Option<&str>,
    max_title_length: usize,
) -> Value {
    make_launcher_status_card(title, tag_text, tag_color, subtitle_meta, body_markdown, mention_open_id, max_title_length)
        .to_json_value()
}

// MARK: - Topic root card

/// What a topic root card shows (`makeTopicRootCard`'s parameters; `Default` is the Swift's
/// defaults: inbound control on, topic layout, mention scope missing).
#[derive(Debug, Clone)]
pub struct TopicRootCardInput {
    pub agent_name: String,
    pub tab_title: String,
    pub workspace_name: String,
    pub display_path: String,
    pub activity_state: AgentActivityState,
    pub block_id: String,
    pub allow_inbound_control: bool,
    pub web_terminal_url: Option<String>,
    pub enable_web_terminal_callback: bool,
    pub enable_share_to_group_callback: bool,
    pub requires_group_bot_mention: bool,
    pub bot_mention_name: Option<String>,
    pub mention_scope_missing: bool,
    pub mention_open_id: Option<String>,
    pub layout: SessionLayout,
    pub custom_title: Option<String>,
}

impl Default for TopicRootCardInput {
    fn default() -> Self {
        Self {
            agent_name: String::new(),
            tab_title: String::new(),
            workspace_name: String::new(),
            display_path: String::new(),
            activity_state: AgentActivityState::Idle,
            block_id: String::new(),
            allow_inbound_control: true,
            web_terminal_url: None,
            enable_web_terminal_callback: false,
            enable_share_to_group_callback: false,
            requires_group_bot_mention: false,
            bot_mention_name: None,
            mention_scope_missing: true,
            mention_open_id: None,
            layout: SessionLayout::Topic,
            custom_title: None,
        }
    }
}

/// The root card of a session's topic: its title, where it runs, how to reply, and buttons for
/// the web terminal, relaying and sharing.
pub fn make_topic_root_card(input: &TopicRootCardInput) -> FeishuCard20 {
    let agent_name = input.agent_name.as_str();
    let workspace_name = input.workspace_name.as_str();
    let trimmed_custom_title = input
        .custom_title
        .as_deref()
        .map(|t| truncated_topic_title(t, MAX_CUSTOM_HEADER_TITLE_LENGTH))
        .unwrap_or_default();
    let (title, subtitle_meta) = if !trimmed_custom_title.is_empty() {
        let clean_agent = agent_name.trim();
        let clean_workspace = workspace_name.trim();
        let subtitle = if !clean_agent.is_empty()
            && !clean_workspace.is_empty()
            && clean_agent.to_lowercase() != clean_workspace.to_lowercase()
        {
            escape_markdown_inline(&format!("{clean_agent} · {clean_workspace}"))
        } else if !clean_agent.is_empty() {
            escape_markdown_inline(clean_agent)
        } else {
            escape_markdown_inline(clean_workspace)
        };
        (trimmed_custom_title.clone(), subtitle)
    } else {
        let cleaned_tab = clean_card_subtitle(&input.tab_title, agent_name);
        let context_label = if cleaned_tab.is_empty() {
            clean_card_subtitle(workspace_name, agent_name)
        } else {
            cleaned_tab
        };
        // The conversation first, then the agent: "<title> · <agent>".
        let lower_agent = agent_name.to_lowercase();
        let mut topic = context_label.as_str();
        for prefix in [format!("{lower_agent} · "), format!("{lower_agent} ")] {
            if !lower_agent.is_empty() && topic.to_lowercase().starts_with(&prefix) && topic.is_char_boundary(prefix.len()) {
                topic = topic[prefix.len()..].trim();
                break;
            }
        }
        let title = if topic.is_empty() || topic.to_lowercase() == lower_agent {
            agent_name.to_string()
        } else if agent_name.trim().is_empty() {
            topic.to_string()
        } else {
            format!("{topic} · {agent_name}")
        };
        (title, escape_markdown_inline(workspace_name))
    };
    // What the topic is listed as (the card's summary): "<state> <title> · <agent>"; a custom
    // title names the agent there too.
    let clean_agent = agent_name.trim();
    let listed = if !trimmed_custom_title.is_empty()
        && !clean_agent.is_empty()
        && !trimmed_custom_title.to_lowercase().ends_with(&clean_agent.to_lowercase())
    {
        format!("{trimmed_custom_title} · {clean_agent}")
    } else {
        title.clone()
    };

    let state = input.activity_state;
    let hint = if state == AgentActivityState::Exited {
        l("This agent session has exited.")
    } else if input.layout == SessionLayout::Flat {
        flat_topic_root_hint(
            input.allow_inbound_control,
            input.requires_group_bot_mention,
            input.bot_mention_name.as_deref(),
        )
    } else if !input.allow_inbound_control {
        l("Open this thread to follow live terminal output from this agent window.")
    } else if input.requires_group_bot_mention {
        let bot = input.bot_mention_name.as_deref().unwrap_or("").trim().to_string();
        match (bot.is_empty(), input.mention_scope_missing) {
            (false, true) => crate::lf!(
                "In group threads, reply with @%@ to send prompts (enable im:message.group_msg in Feishu Console for @-free replies).",
                bot
            ),
            (true, true) => l("In group threads, @mention the bot when replying to send prompts (enable im:message.group_msg in Feishu Console for @-free replies)."),
            (false, false) => crate::lf!("In group threads, reply with @%@ to send prompts.", bot),
            (true, false) => l("In group threads, @mention the bot when replying to send prompts."),
        }
    } else {
        l("Open this thread and reply directly to send prompts to the agent window.")
    };
    let mut elements = vec![markdown(format!(
        "<font color='grey'>📂 {}\n{} {}</font>",
        escape_markdown_inline(&input.display_path),
        if state == AgentActivityState::Exited { "⏹" } else { "💬" },
        escape_markdown_inline(&hint)
    ))];

    let block_id = input.block_id.as_str();
    let mut buttons: Vec<ButtonElement> = Vec::new();
    if state != AgentActivityState::Exited {
        let web_url = input.web_terminal_url.as_deref().map(str::trim).filter(|u| !u.is_empty());
        if let Some(url) = web_url {
            buttons.push(make_open_url_button_element(
                &format!("🖥 {}", l("Live Web Terminal")),
                "default",
                url,
                "default",
                "small",
                "0px",
            ));
        } else if input.enable_web_terminal_callback && !block_id.is_empty() {
            buttons.push(make_button_element(
                &format!("🖥 {}", l("Live Web Terminal")),
                "default",
                callback_value(&[("op", "open_web_terminal"), ("block", block_id)]),
                None,
                None,
                "default",
                "small",
                "0px",
            ));
        }
        if input.allow_inbound_control && !block_id.is_empty() {
            buttons.push(make_button_element(
                &format!("⇄ {}", l("Relay to Another Agent…")),
                "default",
                callback_value(&[("op", "open_relay_launcher"), ("block", block_id)]),
                None,
                None,
                "default",
                "small",
                "0px",
            ));
        }
        if input.enable_share_to_group_callback && !block_id.is_empty() {
            buttons.push(make_button_element(
                &format!("📤 {}", l("Share to Group…")),
                "default",
                callback_value(&[("op", "open_share_picker"), ("block", block_id)]),
                None,
                None,
                "default",
                "small",
                "0px",
            ));
        }
    }
    if buttons.len() == 1 {
        let mut single = buttons.remove(0);
        single.margin = "4px 16px 0px 16px".into();
        elements.push(Element::Button(single));
    } else if buttons.len() > 1 {
        elements.push(make_horizontal_button_row_element(buttons, "4px 16px 0px 16px"));
    }

    make_card_shell(
        &title,
        &state.label(),
        state.text_tag_color(),
        &subtitle_meta,
        &format!("{} {}", state.badge_emoji(), listed),
        None,
        input.mention_open_id.as_deref(),
        if trimmed_custom_title.is_empty() { MAX_HEADER_TITLE_LENGTH } else { MAX_CUSTOM_HEADER_TITLE_LENGTH },
        elements,
    )
}

pub fn build_topic_root_card_object(input: &TopicRootCardInput) -> Value {
    make_topic_root_card(input).to_json_value()
}

/// The root card's hint for a tab bound to a flat group, whose output arrives as chat messages.
pub fn flat_topic_root_hint(
    allow_inbound_control: bool,
    requires_group_bot_mention: bool,
    bot_mention_name: Option<&str>,
) -> String {
    if !allow_inbound_control {
        return l("Live terminal output from this terminal tab follows in this group.");
    }
    if !requires_group_bot_mention {
        return l("This group is bound to this terminal tab: messages go straight to it. Send /unbind to release the tab or /bind to switch tabs.");
    }
    let bot = bot_mention_name.unwrap_or("").trim();
    if !bot.is_empty() {
        return crate::lf!(
            "This group is bound to this terminal tab: messages with @%@ go straight to it. Send /unbind to release the tab or /bind to switch tabs.",
            bot
        );
    }
    l("This group is bound to this terminal tab: messages that @mention the bot go straight to it. Send /unbind to release the tab or /bind to switch tabs.")
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn first_markdown_content(card: &Value) -> String {
        card["body"]["elements"][0]["content"].as_str().unwrap_or_default().to_string()
    }

    fn contains_tag(tag: &str, value: &Value) -> bool {
        match value {
            Value::Object(map) => {
                map.get("tag").and_then(Value::as_str) == Some(tag) || map.values().any(|v| contains_tag(tag, v))
            }
            Value::Array(items) => items.iter().any(|v| contains_tag(tag, v)),
            _ => false,
        }
    }

    fn root(input: TopicRootCardInput) -> Value {
        build_topic_root_card_object(&input)
    }

    /// FeishuScheduleReviewFixesTests.testF7RegularCardsTruncateAt80WhileCustomAndScheduledTitlesPreserve120
    /// (the status and topic root parts).
    #[test]
    fn f7_regular_cards_truncate_at_80_while_custom_and_scheduled_titles_preserve_120() {
        let title100 = "X".repeat(100);
        let title115 = "Y".repeat(115);
        let title130 = "Z".repeat(130);

        let status = build_launcher_status_card_object(&title100, "Info", "blue", DEFAULT_STATUS_SUBTITLE, "body", None, MAX_HEADER_TITLE_LENGTH);
        let header = first_markdown_content(&status);
        assert!(header.contains(&format!("**{}**", "X".repeat(80))), "{header}");
        assert!(!header.contains(&"X".repeat(81)));

        let regular = root(TopicRootCardInput {
            agent_name: "Claude Code".into(),
            tab_title: title100.clone(),
            workspace_name: "WS".into(),
            display_path: "/tmp".into(),
            activity_state: AgentActivityState::Working,
            ..Default::default()
        });
        assert!(!first_markdown_content(&regular).contains(&"X".repeat(81)));

        let custom = root(TopicRootCardInput {
            agent_name: "Claude Code".into(),
            tab_title: "tab".into(),
            workspace_name: "WS".into(),
            display_path: "/tmp".into(),
            activity_state: AgentActivityState::Working,
            custom_title: Some(title115.clone()),
            ..Default::default()
        });
        assert!(first_markdown_content(&custom).contains(&format!("**{title115}**")));

        let over = root(TopicRootCardInput {
            agent_name: "Claude Code".into(),
            tab_title: "tab".into(),
            workspace_name: "WS".into(),
            display_path: "/tmp".into(),
            activity_state: AgentActivityState::Working,
            custom_title: Some(title130),
            ..Default::default()
        });
        assert!(first_markdown_content(&over).contains(&format!("**{}…**", "Z".repeat(119))));
    }

    /// FeishuBridgeFlatGroupTests (the root card hint when the mention scope is granted).
    #[test]
    fn group_root_hint_asks_for_the_mention_without_the_scope_note() {
        let card = root(TopicRootCardInput {
            agent_name: "Codex".into(),
            tab_title: "Codex".into(),
            workspace_name: "api".into(),
            display_path: "/tmp".into(),
            activity_state: AgentActivityState::Idle,
            requires_group_bot_mention: true,
            bot_mention_name: Some("Fugue".into()),
            mention_scope_missing: false,
            ..Default::default()
        });
        let text = card.to_string();
        let expected = crate::lf!("In group threads, reply with @%@ to send prompts.", "Fugue");
        assert!(text.contains(&expected), "{text}");
        assert!(!text.contains("im:message.group_msg"));
    }

    /// FeishuBridgeTests (topic root cards: only the relay button, never forms; read-only has none).
    #[test]
    fn topic_root_cards_carry_only_standalone_buttons() {
        let block_id = "block:11111111-2222-3333-4444-555555555555";
        let working = root(TopicRootCardInput {
            agent_name: "Claude Code".into(),
            tab_title: "Fugue".into(),
            workspace_name: "Fugue".into(),
            display_path: "~/repos/Fugue".into(),
            activity_state: AgentActivityState::Working,
            block_id: block_id.into(),
            allow_inbound_control: true,
            ..Default::default()
        });
        for tag in ["form", "input", "select_static", "checker", "collapsible_panel"] {
            assert!(!contains_tag(tag, &working), "{tag}");
        }
        assert!(contains_tag("button", &working));
        assert!(working.to_string().contains("\"open_relay_launcher\""));
        assert_eq!(working["schema"], "2.0");
        assert_eq!(working["config"]["update_multi"], true);
        // One button stands alone with its own margin.
        let button = &working["body"]["elements"][2];
        assert_eq!(button["tag"], "button");
        assert_eq!(button["margin"], "4px 16px 0px 16px");
        assert_eq!(button["behaviors"][0], json!({"type": "callback", "value": {"op": "open_relay_launcher", "block": block_id}}));

        let read_only = root(TopicRootCardInput {
            agent_name: "Codex".into(),
            tab_title: String::new(),
            workspace_name: "Fugue".into(),
            display_path: "~/repos/Fugue".into(),
            activity_state: AgentActivityState::Idle,
            block_id: block_id.into(),
            allow_inbound_control: false,
            ..Default::default()
        });
        assert!(!contains_tag("button", &read_only));
        assert!(!contains_tag("form", &read_only));
        assert!(first_markdown_content(&read_only).contains("**Fugue · Codex**"));
    }

    #[test]
    fn topic_root_card_shape() {
        let card = root(TopicRootCardInput {
            agent_name: "Claude Code".into(),
            tab_title: "Claude Code | Fugue | 01a1c98b-24ad-4b2e".into(),
            workspace_name: "Fugue".into(),
            display_path: "~/repos/Fugue".into(),
            activity_state: AgentActivityState::Working,
            block_id: "block:1".into(),
            web_terminal_url: Some("https://relay/s/1".into()),
            enable_share_to_group_callback: true,
            mention_open_id: Some("ou_abc".into()),
            ..Default::default()
        });
        let header = first_markdown_content(&card);
        assert_eq!(
            header,
            format!(
                "<font color='mm_ink'>**Fugue · Claude Code**</font>  <text_tag color='blue'>{}</text_tag>  <font color='grey'>Fugue</font>",
                l("Working")
            )
        );
        assert_eq!(card["config"]["summary"]["content"], "⚡ Fugue · Claude Code");
        let hint = card["body"]["elements"][1]["content"].as_str().unwrap();
        assert!(hint.starts_with("<font color='grey'>📂 ~/repos/Fugue\n💬 "), "{hint}");
        // Three buttons in a row: the web terminal link first.
        let row = &card["body"]["elements"][2];
        assert_eq!(row["tag"], "column_set");
        assert_eq!(row["columns"].as_array().unwrap().len(), 3);
        assert_eq!(
            row["columns"][0]["elements"][0]["behaviors"][0],
            json!({"type": "open_url", "default_url": "https://relay/s/1"})
        );
        assert_eq!(row["columns"][2]["elements"][0]["behaviors"][0]["value"]["op"], "open_share_picker");
        // The mention footer and the padding it brings.
        let elements = card["body"]["elements"].as_array().unwrap();
        assert_eq!(elements[elements.len() - 2]["tag"], "hr");
        let footer = elements.last().unwrap();
        assert_eq!(footer["element_id"], MENTION_FOOTER_ELEMENT_ID);
        assert_eq!(footer["text_size"], "notation");
        assert!(footer["content"].as_str().unwrap().contains("<at id=ou_abc></at>"));
        assert_eq!(card["body"]["padding"], "0px 0px 8px 0px");

        // Exited: no buttons, the exited hint.
        let exited = root(TopicRootCardInput {
            agent_name: "Codex".into(),
            workspace_name: "api".into(),
            display_path: "/tmp".into(),
            activity_state: AgentActivityState::Exited,
            block_id: "block:1".into(),
            ..Default::default()
        });
        assert!(!contains_tag("button", &exited));
        assert!(exited.to_string().contains(&l("This agent session has exited.")));
    }

    #[test]
    fn custom_title_subtitle_names_agent_and_workspace() {
        let card = root(TopicRootCardInput {
            agent_name: "Codex".into(),
            workspace_name: "Scheduled Tasks".into(),
            display_path: "/tmp".into(),
            activity_state: AgentActivityState::Working,
            custom_title: Some("⏰ Daily report\n2026-12-10".into()),
            ..Default::default()
        });
        let header = first_markdown_content(&card);
        assert!(header.contains("**⏰ Daily report 2026-12-10**"), "{header}");
        assert!(header.ends_with("<font color='grey'>Codex · Scheduled Tasks</font>"), "{header}");
    }

    #[test]
    fn launcher_status_card_shape() {
        let card = build_launcher_status_card_object(
            "⏰ Report",
            "Scheduled",
            "blue",
            DEFAULT_STATUS_SUBTITLE,
            "line one\nDB_PASSWORD=postgres",
            Some(" ou_owner "),
            MAX_HEADER_TITLE_LENGTH,
        );
        assert_eq!(card["schema"], "2.0");
        assert_eq!(card["config"]["width_mode"], "fill");
        assert_eq!(card["config"]["summary"]["content"], "⏰ Report · Scheduled");
        assert_eq!(card["config"]["style"]["color"]["mm_ink"]["dark_mode"], "rgba(244,246,248,1)");
        assert_eq!(
            first_markdown_content(&card),
            "<font color='mm_ink'>**⏰ Report**</font>  <text_tag color='blue'>Scheduled</text_tag>  <font color='grey'>Fugue × Feishu</font>"
        );
        let body = &card["body"]["elements"][1];
        assert_eq!(body["margin"], "2px 16px 0px 16px");
        assert_eq!(body["text_align"], "left");
        assert_eq!(body["content"], "line one\nDB_PASSWORD=[REDACTED_SECRET]");
        assert!(body.get("element_id").is_none());
        let footer = &card["body"]["elements"][3];
        assert_eq!(
            footer["content"],
            format!("<font color='grey'>{}</font>", crate::lf!("Sent to: %@", "<at id=ou_owner></at>"))
        );

        // No mention: no footer, the wider padding.
        let plain = build_launcher_status_card_object("T", "Info", "grey", "", "b", Some("not-an-open-id"), MAX_HEADER_TITLE_LENGTH);
        assert_eq!(plain["body"]["elements"].as_array().unwrap().len(), 2);
        assert_eq!(plain["body"]["padding"], "0px 0px 14px 0px");
        assert_eq!(first_markdown_content(&plain), "<font color='mm_ink'>**T**</font>  <text_tag color='grey'>Info</text_tag>");
    }

    #[test]
    fn card_shell_with_context_footer() {
        let card = make_card_shell("T", "x", "blue", "", "s", Some("footer\ntext"), None, 80, vec![]).to_json_value();
        let footer = &card["body"]["elements"][1];
        assert_eq!(footer["tag"], "column_set");
        assert_eq!(footer["background_style"], "grey-50");
        assert!(footer.get("horizontal_spacing").is_none());
        assert_eq!(footer["columns"][0]["weight"], 1);
        assert_eq!(footer["columns"][0]["elements"][0]["content"], "<font color='grey'>footer text</font>");
        assert_eq!(footer["columns"][0]["elements"][0]["text_size"], "small");
        assert_eq!(card["body"]["padding"], "0px");
    }

    #[test]
    fn sent_to_and_the_context_share_one_line_of_the_band() {
        let card = make_card_shell("T", "x", "blue", "", "s", Some("claude-opus-5-5 · ctx 12% (120k/1.0M)"), Some("ou_abc"), 80, vec![])
            .to_json_value();
        let elements = card["body"]["elements"].as_array().unwrap();
        assert_eq!(elements.len(), 2, "the header and the band, no divider or second line: {elements:?}");
        let band = &elements[1];
        assert_eq!(band["background_style"], "grey-50");
        let line = &band["columns"][0]["elements"][0];
        assert_eq!(line["element_id"], MENTION_FOOTER_ELEMENT_ID);
        let content = line["content"].as_str().unwrap();
        assert!(content.starts_with("<font color='grey'>"), "{content}");
        assert!(content.ends_with("<at id=ou_abc></at> · claude-opus-5-5 · ctx 12% (120k/1.0M)</font>"), "{content}");
        assert_eq!(card["body"]["padding"], "0px");

        // Either alone keeps its own look.
        let mention_only = make_card_shell("T", "x", "blue", "", "s", None, Some("ou_abc"), 80, vec![]).to_json_value();
        assert_eq!(mention_only["body"]["elements"][1]["tag"], "hr");
        assert_eq!(mention_only["body"]["elements"][2]["element_id"], MENTION_FOOTER_ELEMENT_ID);
        let footer_only = make_card_shell("T", "x", "blue", "", "s", Some("ctx 5%"), None, 80, vec![]).to_json_value();
        assert!(footer_only["body"]["elements"][1]["columns"][0]["elements"][0].get("element_id").is_none());
    }

    #[test]
    fn form_elements_encode_like_the_app() {
        let input = make_input_element("prompt", "Prompt", true, Some(""), "0px").to_json_value();
        assert_eq!(
            input,
            json!({"tag": "input", "name": "prompt", "input_type": "multiline_text", "width": "fill", "max_length": 1000,
                   "margin": "0px", "placeholder": {"tag": "plain_text", "content": "Prompt"},
                   "rows": 2, "auto_resize": true, "max_rows": 6})
        );
        let options = vec![
            LauncherOption { label: "Codex".into(), value: "codex".into() },
            LauncherOption { label: "x".repeat(90), value: "long".into() },
        ];
        let select = make_select_static_element("agent", "Agent", Some("missing"), &options, Some(callback_value(&[("op", "launcher_select_agent")])), "0px").to_json_value();
        assert!(select.get("initial_option").is_none());
        assert_eq!(select["behaviors"][0]["value"]["op"], "launcher_select_agent");
        assert_eq!(select["options"][1]["text"]["content"].as_str().unwrap().chars().count(), 80);
        let checker = make_checker_element("fast", "Fast", true, "0px").to_json_value();
        assert_eq!(checker["text"]["tag"], "plain_text");
        let button = Element::Button(make_button_element("Go", "primary", callback_value(&[("op", "launcher_submit")]), Some("submit"), Some("submit"), "fill", "medium", "0px")).to_json_value();
        assert_eq!(button["type"], "primary");
        assert_eq!(button["form_action_type"], "submit");
        let form = make_form_element("launcher", vec![], "4px 16px 0px 16px").to_json_value();
        assert_eq!(form["vertical_spacing"], "8px");
    }

    #[test]
    fn subtitles_drop_uuids_agent_names_and_pipes() {
        assert_eq!(card_subtitle_text("Test | Fugue | 01a1c98b-24ad-4b2e", "Claude Code"), "Test · Fugue");
        assert_eq!(card_subtitle_text("Claude Code · api", "claude code"), "api");
        assert_eq!(clean_card_subtitle(&"a".repeat(50), "x").chars().count(), 42);
        assert_eq!(session_display_name("Codex", "api", "Codex"), "api");
        assert_eq!(session_display_name("", "", "Codex"), "");
    }

    #[test]
    fn inline_text_helpers() {
        assert_eq!(truncate_inline("  a  b\n\n c  ", 10), "a  b c");
        assert_eq!(truncate_inline("abcdef", 4), "abc…");
        assert_eq!(truncated_topic_title(" a\r\nb\nc ", 120), "a b c");
        assert_eq!(truncated_topic_title("abcdef", 4), "abc…");
        assert_eq!(escape_markdown_inline("a\nb"), "a b");
        assert_eq!(sanitized_mention_open_id(Some(" ou_A-1 ")), Some("ou_A-1".into()));
        assert_eq!(sanitized_mention_open_id(Some("oc_1")), None);
        assert_eq!(sanitized_mention_open_id(None), None);
    }

    #[test]
    fn activity_states_keep_their_raw_values_and_tags() {
        assert_eq!(serde_json::to_string(&AgentActivityState::Blocked).unwrap(), "\"blocked\"");
        assert_eq!(AgentActivityState::Blocked.text_tag_color(), "orange");
        assert_eq!(AgentActivityState::Exited.badge_emoji(), "⏹");
        assert_eq!(AgentActivityState::Blocked.label(), l("Waiting for you"));
        assert_eq!(serde_json::to_string(&SessionLayout::Flat).unwrap(), "\"flat\"");
    }

    #[test]
    fn flat_hints() {
        assert_eq!(
            flat_topic_root_hint(true, true, Some("Fugue")),
            crate::lf!(
                "This group is bound to this terminal tab: messages with @%@ go straight to it. Send /unbind to release the tab or /bind to switch tabs.",
                "Fugue"
            )
        );
        assert_eq!(
            flat_topic_root_hint(false, true, None),
            l("Live terminal output from this terminal tab follows in this group.")
        );
    }
}
