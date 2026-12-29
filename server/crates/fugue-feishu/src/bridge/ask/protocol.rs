//! Agent question types, answers and the keys that answer a picker (`AgentAskProtocol.swift`).
//!
//! The question and answer types keep the Swift `Codable` JSON (`AgentAskQuestion`,
//! `AgentAskAnswer`): the `questions_json` an `ask-hook` sends decodes here. The picker actions
//! are `FeishuBridgeAskCoordinator.computePickerActions`: what to type into the terminal's own
//! question picker so that it ends with the answer given in Feishu.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashSet;

/// One selectable option of a question (`AgentAskOption`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AskOption {
    pub key: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
}

impl AskOption {
    pub fn new(key: impl Into<String>, label: impl Into<String>) -> Self {
        Self { key: key.into(), label: label.into(), description: None }
    }

    pub fn described(key: impl Into<String>, label: impl Into<String>, description: impl Into<String>) -> Self {
        Self { key: key.into(), label: label.into(), description: Some(description.into()) }
    }
}

/// A question as Claude Code (`AskUserQuestion`), Antigravity (`ask_question`) or Codex
/// (`request_user_input`) asks it (`AgentAskQuestion`). Every field but `header` is required in
/// JSON, as Swift's synthesized decoder requires it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AskQuestion {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub header: Option<String>,
    pub prompt: String,
    pub multi_select: bool,
    pub is_text_only: bool,
    pub allow_custom_input: bool,
    pub options: Vec<AskOption>,
}

impl AskQuestion {
    /// `AgentAskQuestion(id:prompt:)` with Swift's defaults: single choice, custom input allowed,
    /// no options.
    pub fn new(id: impl Into<String>, prompt: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            header: None,
            prompt: prompt.into(),
            multi_select: false,
            is_text_only: false,
            allow_custom_input: true,
            options: Vec::new(),
        }
    }

    /// Whether the picker shows a text field only (`isTextOnly || options.isEmpty`).
    pub fn takes_text_only(&self) -> bool {
        self.is_text_only || self.options.is_empty()
    }
}

/// How a question ended (`AgentAskResolutionKind`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AskAnswerKind {
    /// Answered in Feishu.
    #[serde(rename = "answered")]
    Answered,
    /// Left to the agent's own picker in the terminal.
    #[serde(rename = "passthrough")]
    Passthrough,
    /// Cancelled before an answer.
    #[serde(rename = "cancelled")]
    Cancelled,
    #[serde(rename = "timed_out")]
    TimedOut,
}

/// The answer to a batch of questions (`AgentAskAnswer`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AskAnswer {
    pub kind: AskAnswerKind,
    /// The picked option keys, per question.
    pub answers_by_question: Vec<Vec<String>>,
    /// A typed answer per question; when not empty it replaces that question's picks.
    pub custom_answers: Vec<Option<String>>,
    /// One text for the whole card: the answer of any question with no pick and no typed answer.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub freeform_reply: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

impl AskAnswer {
    pub fn new(kind: AskAnswerKind) -> Self {
        Self { kind, answers_by_question: Vec::new(), custom_answers: Vec::new(), freeform_reply: None, reason: None }
    }

    pub fn answered(answers_by_question: Vec<Vec<String>>, custom_answers: Vec<Option<String>>) -> Self {
        Self { answers_by_question, custom_answers, ..Self::new(AskAnswerKind::Answered) }
    }

    pub fn passthrough(reason: Option<String>) -> Self {
        Self { reason, ..Self::new(AskAnswerKind::Passthrough) }
    }

    pub fn cancelled(reason: Option<String>) -> Self {
        Self { reason, ..Self::new(AskAnswerKind::Cancelled) }
    }

    pub fn timed_out(reason: Option<String>) -> Self {
        Self { reason, ..Self::new(AskAnswerKind::TimedOut) }
    }

    /// The answer to `question` (the `index`-th) as text: the typed answer, else the picked
    /// options' labels joined with ", ", else the whole-card reply, else `empty_fallback`
    /// (`resolvedAnswerText(for:at:emptyFallback:)`).
    pub fn resolved_answer_text(&self, question: &AskQuestion, index: usize, empty_fallback: &str) -> String {
        if let Some(Some(custom)) = self.custom_answers.get(index) {
            let custom = custom.trim();
            if !custom.is_empty() {
                return custom.to_string();
            }
        }
        if let Some(keys) = self.answers_by_question.get(index).filter(|keys| !keys.is_empty()) {
            return keys
                .iter()
                .map(|key| question.options.iter().find(|o| &o.key == key).map(|o| o.label.as_str()).unwrap_or(key))
                .collect::<Vec<_>>()
                .join(", ");
        }
        if let Some(freeform) = self.freeform_reply.as_deref().map(str::trim).filter(|f| !f.is_empty()) {
            return freeform.to_string();
        }
        empty_fallback.to_string()
    }
}

// MARK: - Wire JSON

/// `AgentAskAdapter.decodeQuestionsJSON`: None when the text is not the questions' JSON.
pub fn decode_questions_json(json: &str) -> Option<Vec<AskQuestion>> {
    serde_json::from_str(json).ok()
}

/// The questions of an `ask_open` request's `questions_json`; none when it does not decode.
pub fn parse_questions_json(json: &str) -> Vec<AskQuestion> {
    decode_questions_json(json).unwrap_or_default()
}

/// `AgentAskAdapter.encodeQuestionsJSON` (the key order is not part of the format).
pub fn encode_questions_json(questions: &[AskQuestion]) -> Option<String> {
    serde_json::to_string(questions).ok()
}

/// `AgentAskAdapter.encodeAnswerJSON`.
pub fn encode_answer_json(answer: &AskAnswer) -> Option<String> {
    serde_json::to_string(answer).ok()
}

/// `AgentAskAdapter.decodeAnswerJSON`.
pub fn decode_answer_json(json: &str) -> Option<AskAnswer> {
    serde_json::from_str(json).ok()
}

// MARK: - Codex `request_user_input`

fn trimmed_string(value: Option<&Value>) -> Option<String> {
    value.and_then(Value::as_str).map(|s| s.trim().to_string())
}

fn is_true(value: Option<&Value>) -> bool {
    value.and_then(Value::as_bool) == Some(true)
}

/// The questions of a Codex `request_user_input` call, from its JSON arguments
/// (`AgentAskAdapter.parseCodexRequestUserInput`). None for a malformed call and for any batch
/// with a secret question, which never goes to a chat.
pub fn parse_codex_request_user_input(arguments_json: &str) -> Option<Vec<AskQuestion>> {
    let root: Value = serde_json::from_str(arguments_json).ok()?;
    let raw_questions = root.as_object()?.get("questions")?.as_array()?;
    if raw_questions.is_empty() {
        return None;
    }
    let mut seen_ids: HashSet<String> = HashSet::new();
    let mut parsed = Vec::new();
    for (idx, q) in raw_questions.iter().enumerate() {
        let q = q.as_object()?;
        if is_true(q.get("isSecret")) {
            return None;
        }
        let id = trimmed_string(q.get("id")).filter(|s| !s.is_empty()).unwrap_or_else(|| format!("q{idx}"));
        if !seen_ids.insert(id.clone()) {
            return None;
        }
        let raw_prompt = trimmed_string(q.get("question")).filter(|s| !s.is_empty());
        let raw_header = trimmed_string(q.get("header")).filter(|s| !s.is_empty());
        let prompt = raw_prompt.or_else(|| raw_header.clone()).unwrap_or_else(|| format!("Question {}", idx + 1));
        let header = raw_header.filter(|h| *h != prompt);
        let multi_select = is_true(q.get("multiSelect"));
        match q.get("options") {
            None | Some(Value::Null) => {
                if multi_select {
                    return None;
                }
                parsed.push(AskQuestion {
                    id,
                    header,
                    prompt,
                    multi_select: false,
                    is_text_only: true,
                    allow_custom_input: true,
                    options: Vec::new(),
                });
            }
            Some(Value::Array(raw_options)) if raw_options.len() >= 2 => {
                let mut seen_labels: HashSet<String> = HashSet::new();
                let mut options = Vec::new();
                for opt in raw_options {
                    let opt = opt.as_object()?;
                    let label = trimmed_string(opt.get("label")).filter(|s| !s.is_empty())?;
                    if !seen_labels.insert(label.clone()) {
                        return None;
                    }
                    let description = trimmed_string(opt.get("description")).filter(|s| !s.is_empty());
                    options.push(AskOption { key: label.clone(), label, description });
                }
                parsed.push(AskQuestion {
                    id,
                    header,
                    prompt,
                    multi_select,
                    is_text_only: false,
                    allow_custom_input: true,
                    options,
                });
            }
            _ => return None,
        }
    }
    (!parsed.is_empty()).then_some(parsed)
}

// MARK: - Picker keys

/// The agent whose question picker is open in the terminal (`AgentPickerKind`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum PickerKind {
    Claude,
    Agy,
    Codex,
}

impl PickerKind {
    /// `AgentPickerKind.resolve(rawAgent:)`: an agent the bridge does not know has Claude's picker.
    pub fn resolve(raw_agent: &str) -> Self {
        match raw_agent.trim().to_lowercase().as_str() {
            "claude" | "claude-code" => Self::Claude,
            "agy" | "antigravity" => Self::Agy,
            "codex" => Self::Codex,
            _ => Self::Claude,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Claude => "claude",
            Self::Agy => "agy",
            Self::Codex => "codex",
        }
    }
}

/// One step of answering a picker (`AgentPickerAction`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PickerAction {
    /// A key by name: `down`, `space`, `enter`.
    Key(String),
    /// Text typed into the picker's field, then Enter when `submit`.
    Text { text: String, submit: bool },
    /// Wait until the screen shows one of `tokens`, at most `timeout_ms`.
    WaitForScreen { tokens: Vec<String>, timeout_ms: u64 },
}

impl PickerAction {
    pub fn key(name: &str) -> Self {
        Self::Key(name.to_string())
    }

    pub fn text(text: impl Into<String>, submit: bool) -> Self {
        Self::Text { text: text.into(), submit }
    }

    pub fn wait_for_screen(tokens: &[&str], timeout_ms: u64) -> Self {
        Self::WaitForScreen { tokens: tokens.iter().map(|t| t.to_string()).collect(), timeout_ms }
    }
}

/// The keys, text and waits that give `answer` to the picker of `kind` showing `questions`
/// (`computePickerActions`).
pub fn compute_picker_actions(kind: PickerKind, questions: &[AskQuestion], answer: &AskAnswer) -> Vec<PickerAction> {
    match kind {
        PickerKind::Codex => compute_codex_picker_actions(questions, answer),
        PickerKind::Claude => compute_claude_picker_actions(questions, answer),
        PickerKind::Agy => compute_agy_picker_actions(questions, answer),
    }
}

fn push_downs(actions: &mut Vec<PickerAction>, count: usize) {
    for _ in 0..count {
        actions.push(PickerAction::key("down"));
    }
}

fn selected_keys(answer: &AskAnswer, index: usize) -> &[String] {
    answer.answers_by_question.get(index).map(Vec::as_slice).unwrap_or(&[])
}

/// The rows of the picked options, in the picker's order.
fn selected_rows(question: &AskQuestion, keys: &[String]) -> Vec<usize> {
    let mut rows: Vec<usize> =
        keys.iter().filter_map(|key| question.options.iter().position(|o| &o.key == key)).collect();
    rows.sort_unstable();
    rows
}

/// The row of the first picked option; the first row when none is picked or known.
fn target_row(question: &AskQuestion, keys: &[String]) -> usize {
    keys.first().and_then(|key| question.options.iter().position(|o| &o.key == key)).unwrap_or(0)
}

/// Space on each picked row, moving down from the first row; the row the cursor ends on.
fn push_multi_select_picks(actions: &mut Vec<PickerAction>, rows: &[usize]) -> usize {
    let mut cursor = 0;
    for &row in rows {
        if row > cursor {
            push_downs(actions, row - cursor);
        }
        actions.push(PickerAction::key("space"));
        cursor = row;
    }
    cursor
}

/// Codex `request_user_input`: one question per screen; rows from 0, the custom row after the
/// last option.
pub fn compute_codex_picker_actions(questions: &[AskQuestion], answer: &AskAnswer) -> Vec<PickerAction> {
    let mut actions = Vec::new();
    for (qi, q) in questions.iter().enumerate() {
        let custom = normalized_custom_answer(answer, qi);
        let keys = selected_keys(answer, qi);

        if q.takes_text_only() {
            let text = custom.or_else(|| normalized_picker_input_text(answer.freeform_reply.as_deref())).unwrap_or_default();
            actions.push(PickerAction::text(text, true));
            continue;
        }
        if let Some(custom) = custom.filter(|_| q.allow_custom_input) {
            push_downs(&mut actions, q.options.len());
            actions.push(PickerAction::text(custom, true));
            continue;
        }
        if keys.is_empty() && q.allow_custom_input {
            if let Some(fallback) = normalized_picker_input_text(answer.freeform_reply.as_deref()) {
                push_downs(&mut actions, q.options.len());
                actions.push(PickerAction::text(fallback, true));
                continue;
            }
        }
        if q.multi_select {
            push_multi_select_picks(&mut actions, &selected_rows(q, keys));
            actions.push(PickerAction::key("enter"));
        } else {
            push_downs(&mut actions, target_row(q, keys));
            actions.push(PickerAction::key("enter"));
        }
    }
    actions
}

/// Claude Code `AskUserQuestion`:
/// - single choice: Down to the option, Enter (a single question is then submitted);
/// - multi-select: Space on each picked option, then Down to "Next" (the row after
///   "Type something.") and Enter;
/// - a typed answer: Down to "Type something." (the row after the options), the text, Enter;
/// - several questions: wait for "Review your answers" / "Submit answers", then Enter.
pub fn compute_claude_picker_actions(questions: &[AskQuestion], answer: &AskAnswer) -> Vec<PickerAction> {
    if questions.is_empty() {
        return Vec::new();
    }
    let mut actions = vec![PickerAction::wait_for_screen(
        &["Type something", "Enter to select", "Esc to cancel", "Submit answers"],
        2_500,
    )];

    for (qi, q) in questions.iter().enumerate() {
        let custom = normalized_custom_answer(answer, qi);
        let keys = selected_keys(answer, qi);

        if q.takes_text_only() {
            let text = custom.or_else(|| normalized_picker_input_text(answer.freeform_reply.as_deref())).unwrap_or_default();
            actions.push(PickerAction::text(text, true));
            continue;
        }

        if q.multi_select {
            let rows = selected_rows(q, keys);
            let mut cursor = push_multi_select_picks(&mut actions, &rows);
            let custom_row = q.options.len();
            if let Some(custom) = custom.filter(|_| q.allow_custom_input) {
                if custom_row > cursor {
                    push_downs(&mut actions, custom_row - cursor);
                }
                actions.push(PickerAction::text(custom, true));
                cursor = custom_row;
            } else if rows.is_empty() && q.allow_custom_input {
                if let Some(fallback) = normalized_picker_input_text(answer.freeform_reply.as_deref()) {
                    push_downs(&mut actions, custom_row);
                    actions.push(PickerAction::text(fallback, true));
                    cursor = custom_row;
                }
            }
            // The rows of a multi-select: the options, "Type something.", then "Next".
            let next_row = q.options.len() + 1;
            if next_row > cursor {
                push_downs(&mut actions, next_row - cursor);
            }
            actions.push(PickerAction::key("enter"));
        } else if let Some(custom) = custom.filter(|_| q.allow_custom_input) {
            push_downs(&mut actions, q.options.len());
            actions.push(PickerAction::text(custom, true));
        } else if let Some(fallback) = normalized_picker_input_text(answer.freeform_reply.as_deref())
            .filter(|_| keys.is_empty() && q.allow_custom_input)
        {
            push_downs(&mut actions, q.options.len());
            actions.push(PickerAction::text(fallback, true));
        } else {
            push_downs(&mut actions, target_row(q, keys));
            actions.push(PickerAction::key("enter"));
        }
    }

    if questions.len() > 1 {
        actions.push(PickerAction::wait_for_screen(&["Review your answers", "Submit answers"], 3_000));
        actions.push(PickerAction::key("enter"));
    }
    actions
}

/// Antigravity `ask_question`: numbered options, then "Write-in..." on the row after them.
/// - single choice: Down to the option, Enter;
/// - multi-select: Space on each picked option, then Enter;
/// - a typed answer: Down to the write-in row, Enter to open it, the text, Enter.
pub fn compute_agy_picker_actions(questions: &[AskQuestion], answer: &AskAnswer) -> Vec<PickerAction> {
    if questions.is_empty() {
        return Vec::new();
    }
    let mut actions = vec![PickerAction::wait_for_screen(&["Write-in", "Question ", "1. "], 2_500)];

    for (qi, q) in questions.iter().enumerate() {
        let custom = normalized_custom_answer(answer, qi);
        let keys = selected_keys(answer, qi);

        if q.takes_text_only() {
            let text = custom.or_else(|| normalized_picker_input_text(answer.freeform_reply.as_deref())).unwrap_or_default();
            actions.push(PickerAction::text(text, true));
            continue;
        }
        if let Some(custom) = custom.filter(|_| q.allow_custom_input) {
            push_downs(&mut actions, q.options.len());
            actions.push(PickerAction::key("enter"));
            actions.push(PickerAction::text(custom, true));
            continue;
        }
        if keys.is_empty() && q.allow_custom_input {
            if let Some(fallback) = normalized_picker_input_text(answer.freeform_reply.as_deref()) {
                push_downs(&mut actions, q.options.len());
                actions.push(PickerAction::key("enter"));
                actions.push(PickerAction::text(fallback, true));
                continue;
            }
        }
        if q.multi_select {
            push_multi_select_picks(&mut actions, &selected_rows(q, keys));
            actions.push(PickerAction::key("enter"));
        } else {
            push_downs(&mut actions, target_row(q, keys));
            actions.push(PickerAction::key("enter"));
        }
    }
    actions
}

fn normalized_custom_answer(answer: &AskAnswer, index: usize) -> Option<String> {
    normalized_picker_input_text(answer.custom_answers.get(index)?.as_deref())
}

/// A typed answer on one line (its lines trimmed, the empty ones dropped, joined with " ; "),
/// so that a line break in it never presses Enter in the middle of a question.
pub fn normalized_picker_input_text(raw: Option<&str>) -> Option<String> {
    let lines: Vec<&str> = raw?
        .split(['\n', '\r', '\u{0B}', '\u{0C}', '\u{85}', '\u{2028}', '\u{2029}'])
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect();
    (!lines.is_empty()).then(|| lines.join(" ; "))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn key(name: &str) -> PickerAction {
        PickerAction::key(name)
    }

    fn picker_questions() -> Vec<AskQuestion> {
        vec![
            AskQuestion {
                options: vec![AskOption::new("SQLite", "SQLite"), AskOption::new("Postgres", "Postgres")],
                ..AskQuestion::new("q0", "Pick DB")
            },
            AskQuestion {
                multi_select: true,
                options: vec![
                    AskOption::new("Auth", "Auth"),
                    AskOption::new("Search", "Search"),
                    AskOption::new("Audit", "Audit"),
                ],
                ..AskQuestion::new("q1", "Pick features")
            },
        ]
    }

    /// `FeishuAgentAskTests.testComputePickerActionsCoversClaudeAgyAndCodex`.
    #[test]
    fn compute_picker_actions_covers_claude_agy_and_codex() {
        let questions = picker_questions();
        let multi_answer = AskAnswer::answered(
            vec![vec!["Postgres".into()], vec!["Auth".into(), "Audit".into()]],
            vec![None, None],
        );

        // Claude, several questions: wait -> Q0 Down+Enter -> Q1 Space, Down×2, Space, Down×2
        // (to Next), Enter -> wait for the review + Enter.
        let claude = compute_picker_actions(PickerKind::Claude, &questions, &multi_answer);
        assert_eq!(
            claude,
            vec![
                PickerAction::wait_for_screen(&["Type something", "Enter to select", "Esc to cancel", "Submit answers"], 2_500),
                key("down"),
                key("enter"),
                key("space"),
                key("down"),
                key("down"),
                key("space"),
                key("down"),
                key("down"),
                key("enter"),
                PickerAction::wait_for_screen(&["Review your answers", "Submit answers"], 3_000),
                key("enter"),
            ]
        );

        // Claude, one question: no review screen, no extra Enter.
        let claude_single = compute_picker_actions(
            PickerKind::Claude,
            &questions[..1],
            &AskAnswer::answered(vec![vec!["Postgres".into()]], vec![None]),
        );
        assert_eq!(
            claude_single,
            vec![
                PickerAction::wait_for_screen(&["Type something", "Enter to select", "Esc to cancel", "Submit answers"], 2_500),
                key("down"),
                key("enter"),
            ]
        );

        // Agy, several questions with a write-in answer (no review screen).
        let agy = compute_picker_actions(
            PickerKind::Agy,
            &questions,
            &AskAnswer::answered(vec![vec![], vec!["Search".into()]], vec![Some("DuckDB".into()), None]),
        );
        assert_eq!(
            agy,
            vec![
                PickerAction::wait_for_screen(&["Write-in", "Question ", "1. "], 2_500),
                key("down"),
                key("down"),
                key("enter"),
                PickerAction::text("DuckDB", true),
                key("down"),
                key("space"),
                key("enter"),
            ]
        );

        // Codex: an option, then a text-only question.
        let codex_questions =
            vec![questions[0].clone(), AskQuestion { is_text_only: true, ..AskQuestion::new("q2", "Extra note") }];
        let codex = compute_picker_actions(
            PickerKind::Codex,
            &codex_questions,
            &AskAnswer::answered(vec![vec!["Postgres".into()], vec![]], vec![None, Some("Ship tonight".into())]),
        );
        assert_eq!(codex, vec![key("down"), key("enter"), PickerAction::text("Ship tonight", true)]);
    }

    #[test]
    fn a_typed_answer_goes_to_each_pickers_custom_row() {
        let questions = picker_questions();
        let single = &questions[..1];
        let multi = &questions[1..];
        let wait_claude =
            PickerAction::wait_for_screen(&["Type something", "Enter to select", "Esc to cancel", "Submit answers"], 2_500);

        // Claude single choice: "Type something." is the row after the options; the text submits.
        let custom = AskAnswer::answered(vec![vec![]], vec![Some(" Redis \n cluster ".into())]);
        assert_eq!(
            compute_picker_actions(PickerKind::Claude, single, &custom),
            vec![wait_claude.clone(), key("down"), key("down"), PickerAction::text("Redis ; cluster", true)]
        );
        // Claude multi-select: picks, the typed answer on row N, then "Next" on row N + 1.
        let picks_and_custom = AskAnswer::answered(vec![vec!["Search".into()]], vec![Some("SSO".into())]);
        assert_eq!(
            compute_picker_actions(PickerKind::Claude, multi, &picks_and_custom),
            vec![
                wait_claude.clone(),
                key("down"),
                key("space"),
                key("down"),
                key("down"),
                PickerAction::text("SSO", true),
                key("down"),
                key("enter"),
            ]
        );
        // A text reply to the whole card answers a question with no pick.
        let freeform = AskAnswer {
            freeform_reply: Some("use what we have".into()),
            ..AskAnswer::answered(vec![vec![]], vec![None])
        };
        assert_eq!(
            compute_picker_actions(PickerKind::Claude, multi, &freeform),
            vec![
                wait_claude.clone(),
                key("down"),
                key("down"),
                key("down"),
                PickerAction::text("use what we have", true),
                key("down"),
                key("enter"),
            ]
        );
        assert_eq!(
            compute_picker_actions(PickerKind::Codex, single, &freeform),
            vec![key("down"), key("down"), PickerAction::text("use what we have", true)]
        );
        assert_eq!(
            compute_picker_actions(PickerKind::Agy, single, &freeform),
            vec![
                PickerAction::wait_for_screen(&["Write-in", "Question ", "1. "], 2_500),
                key("down"),
                key("down"),
                key("enter"),
                PickerAction::text("use what we have", true),
            ]
        );
        // Without custom input the typed answer is ignored and the first option is taken.
        let closed = AskQuestion { allow_custom_input: false, ..single[0].clone() };
        assert_eq!(
            compute_picker_actions(PickerKind::Codex, &[closed], &custom),
            vec![key("enter")]
        );
        // Codex multi-select: picks in row order whatever the order of the keys.
        let unordered = AskAnswer::answered(vec![vec!["Audit".into(), "Auth".into()]], vec![None]);
        assert_eq!(
            compute_picker_actions(PickerKind::Codex, multi, &unordered),
            vec![key("space"), key("down"), key("down"), key("space"), key("enter")]
        );
        // No question, no keys (and no wait).
        assert!(compute_picker_actions(PickerKind::Claude, &[], &custom).is_empty());
        assert!(compute_picker_actions(PickerKind::Agy, &[], &custom).is_empty());
        assert!(compute_picker_actions(PickerKind::Codex, &[], &custom).is_empty());
    }

    #[test]
    fn typed_answers_are_put_on_one_line() {
        assert_eq!(normalized_picker_input_text(None), None);
        assert_eq!(normalized_picker_input_text(Some("  \r\n \n")), None);
        assert_eq!(normalized_picker_input_text(Some(" one \r\n\r\n two\u{2028}three ")).as_deref(), Some("one ; two ; three"));
    }

    #[test]
    fn picker_kind_resolves_as_the_app_does() {
        assert_eq!(PickerKind::resolve(" Claude-Code "), PickerKind::Claude);
        assert_eq!(PickerKind::resolve("antigravity"), PickerKind::Agy);
        assert_eq!(PickerKind::resolve("agy"), PickerKind::Agy);
        assert_eq!(PickerKind::resolve("CODEX"), PickerKind::Codex);
        assert_eq!(PickerKind::resolve("cursor"), PickerKind::Claude);
        assert_eq!(PickerKind::Agy.as_str(), "agy");
    }

    /// The parsing half of
    /// `FeishuAgentAskTests.testCodexRolloutExtractorDetectsPendingRequestUserInputAndClearsOnOutputOrTurnComplete`.
    #[test]
    fn codex_request_user_input_parses_and_refuses_secrets() {
        let args = r#"{"questions":[{"id":"db","header":"Storage","question":"Choose storage","options":[{"label":"SQLite","description":"Local file"},{"label":"Postgres","description":"Server"}]},{"id":"notes","question":"Any extra constraints?","options":null}]}"#;
        let questions = parse_codex_request_user_input(args).unwrap();
        assert_eq!(questions.len(), 2);
        assert_eq!(questions[0].id, "db");
        assert_eq!(questions[0].header.as_deref(), Some("Storage"));
        assert_eq!(questions[0].options.len(), 2);
        assert_eq!(questions[0].options[0], AskOption::described("SQLite", "SQLite", "Local file"));
        assert!(!questions[0].is_text_only);
        assert!(questions[1].is_text_only);
        assert!(questions[1].allow_custom_input);

        // Secret questions are refused (never sent to a chat).
        assert_eq!(
            parse_codex_request_user_input(r#"{"questions":[{"id":"sec","question":"Enter API key","isSecret":true}]}"#),
            None
        );
    }

    #[test]
    fn codex_request_user_input_follows_the_apps_rules() {
        let parse = |v: Value| parse_codex_request_user_input(&v.to_string());
        // Malformed: not JSON, no questions, an empty list, a question that is not an object.
        assert_eq!(parse_codex_request_user_input("not json"), None);
        assert_eq!(parse(json!({})), None);
        assert_eq!(parse(json!({"questions": []})), None);
        assert_eq!(parse(json!({"questions": ["x"]})), None);
        assert_eq!(parse(json!([{"question": "x"}])), None);
        // Ids default to q<index>; a repeated id refuses the batch.
        let defaulted = parse(json!({"questions": [{"question": " A "}, {"id": " ", "question": "B"}]})).unwrap();
        assert_eq!(defaulted.iter().map(|q| q.id.as_str()).collect::<Vec<_>>(), ["q0", "q1"]);
        assert_eq!(defaulted[0].prompt, "A");
        assert_eq!(parse(json!({"questions": [{"id": "a", "question": "A"}, {"id": "a", "question": "B"}]})), None);
        // The prompt falls back to the header, then to "Question N"; the header is kept only
        // when it says something else.
        let prompts = parse(json!({"questions": [{"header": "Only header"}, {}, {"header": "H", "question": "Q"}]})).unwrap();
        assert_eq!(prompts[0].prompt, "Only header");
        assert_eq!(prompts[0].header, None);
        assert_eq!(prompts[1].prompt, "Question 2");
        assert_eq!(prompts[2].header.as_deref(), Some("H"));
        // No options: a text question, never multi-select.
        assert_eq!(parse(json!({"questions": [{"question": "Q", "multiSelect": true}]})), None);
        // Options: at least two objects, labels non-empty and unique; the key is the label.
        assert_eq!(parse(json!({"questions": [{"question": "Q", "options": [{"label": "A"}]}]})), None);
        assert_eq!(parse(json!({"questions": [{"question": "Q", "options": []}]})), None);
        assert_eq!(parse(json!({"questions": [{"question": "Q", "options": ["A", "B"]}]})), None);
        assert_eq!(parse(json!({"questions": [{"question": "Q", "options": [{"label": "A"}, {"label": " A "}]}]})), None);
        assert_eq!(parse(json!({"questions": [{"question": "Q", "options": [{"label": "A"}, {"label": " "}]}]})), None);
        let multi = parse(json!({"questions": [{
            "question": "Q", "multiSelect": true,
            "options": [{"label": " A ", "description": " "}, {"label": "B", "description": " b "}],
        }]}))
        .unwrap();
        assert!(multi[0].multi_select);
        assert_eq!(multi[0].options, vec![AskOption::new("A", "A"), AskOption::described("B", "B", "b")]);
        // `isSecret` and `multiSelect` count only as JSON booleans.
        assert!(parse(json!({"questions": [{"question": "Q", "isSecret": 1}]})).is_some());
        assert!(parse(json!({"questions": [{"question": "Q", "multiSelect": "true"}]})).is_some());
    }

    #[test]
    fn questions_json_is_the_swift_codable_form() {
        let json = r#"[{"id":"q0","header":"Deploy","prompt":"Choose environment","multiSelect":false,"isTextOnly":false,"allowCustomInput":true,"options":[{"key":"staging","label":"Staging","description":"Safe sandbox"},{"key":"prod","label":"Production"}]},{"id":"q1","prompt":"Release note","multiSelect":false,"isTextOnly":true,"allowCustomInput":true,"options":[]}]"#;
        let questions = decode_questions_json(json).unwrap();
        assert_eq!(questions.len(), 2);
        assert_eq!(questions[0].header.as_deref(), Some("Deploy"));
        assert_eq!(questions[0].options[0], AskOption::described("staging", "Staging", "Safe sandbox"));
        assert_eq!(questions[0].options[1], AskOption::new("prod", "Production"));
        assert_eq!(questions[1], AskQuestion { is_text_only: true, ..AskQuestion::new("q1", "Release note") });
        assert_eq!(parse_questions_json(json), questions);
        // What is absent stays absent when written again, as `JSONEncoder` leaves out nil.
        let encoded: Value = serde_json::from_str(&encode_questions_json(&questions).unwrap()).unwrap();
        assert_eq!(encoded, serde_json::from_str::<Value>(json).unwrap());

        // A required field missing, a wrong type, or text that is not the list: nothing.
        assert_eq!(decode_questions_json(r#"[{"id":"q0","prompt":"P","multiSelect":false,"isTextOnly":false,"options":[]}]"#), None);
        assert_eq!(decode_questions_json(r#"[{"id":"q0","prompt":"P","multiSelect":0,"isTextOnly":false,"allowCustomInput":true,"options":[]}]"#), None);
        assert_eq!(decode_questions_json(r#"{"questions":[]}"#), None);
        assert!(parse_questions_json("").is_empty());
        // A null header and unknown keys are fine.
        let lenient = decode_questions_json(r#"[{"id":"q0","header":null,"prompt":"P","multiSelect":false,"isTextOnly":false,"allowCustomInput":true,"options":[],"extra":1}]"#).unwrap();
        assert_eq!(lenient, vec![AskQuestion::new("q0", "P")]);
    }

    #[test]
    fn answer_json_is_the_swift_codable_form() {
        let answer = AskAnswer {
            freeform_reply: Some("whatever".into()),
            ..AskAnswer::answered(vec![vec!["a".into()], vec![]], vec![None, Some("typed".into())])
        };
        let encoded: Value = serde_json::from_str(&encode_answer_json(&answer).unwrap()).unwrap();
        assert_eq!(
            encoded,
            json!({"kind": "answered", "answersByQuestion": [["a"], []], "customAnswers": [null, "typed"], "freeformReply": "whatever"})
        );
        assert_eq!(decode_answer_json(&encoded.to_string()), Some(answer));
        assert_eq!(
            decode_answer_json(r#"{"kind":"timed_out","answersByQuestion":[],"customAnswers":[],"reason":"late"}"#),
            Some(AskAnswer::timed_out(Some("late".into())))
        );
        assert_eq!(decode_answer_json(r#"{"kind":"timedOut","answersByQuestion":[],"customAnswers":[]}"#), None);
        assert_eq!(AskAnswer::passthrough(None).kind, AskAnswerKind::Passthrough);
        assert_eq!(AskAnswer::cancelled(Some("gone".into())).reason.as_deref(), Some("gone"));
    }

    #[test]
    fn answer_text_prefers_typed_then_labels_then_the_card_reply() {
        let question = AskQuestion {
            options: vec![AskOption::new("staging", "(Recommended) Staging"), AskOption::new("prod", "Production")],
            ..AskQuestion::new("q0", "Choose environment")
        };
        let picked = AskAnswer::answered(vec![vec!["staging".into(), "unknown".into()]], vec![None]);
        assert_eq!(picked.resolved_answer_text(&question, 0, ""), "(Recommended) Staging, unknown");
        let typed = AskAnswer::answered(vec![vec!["prod".into()]], vec![Some("  canary  ".into())]);
        assert_eq!(typed.resolved_answer_text(&question, 0, ""), "canary");
        let blank_typed = AskAnswer::answered(vec![vec!["prod".into()]], vec![Some("  ".into())]);
        assert_eq!(blank_typed.resolved_answer_text(&question, 0, ""), "Production");
        let freeform = AskAnswer { freeform_reply: Some(" later ".into()), ..AskAnswer::answered(vec![vec![]], vec![None]) };
        assert_eq!(freeform.resolved_answer_text(&question, 0, "Skipped"), "later");
        assert_eq!(freeform.resolved_answer_text(&question, 3, "Skipped"), "later");
        let nothing = AskAnswer::answered(vec![], vec![]);
        assert_eq!(nothing.resolved_answer_text(&question, 0, "Skipped"), "Skipped");
    }
}
