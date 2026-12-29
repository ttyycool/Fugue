//! An agent asking the user to confirm something (port of Deck's
//! `DeckTranscriptFallback.detectApproval` / `detectNumberedPermissionDialog`; replaces
//! `dual_track::detect_approval_prompt`).

use super::{is_rule, trim};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Approval {
    /// What it asks: the dialog's context and question, or the line that asks.
    pub message: String,
    /// The numbered choices of a numbered dialog (empty for a generic confirmation).
    pub choices: Vec<String>,
}

/// Claude Code's permission dialog: what it wants to do, "Do you want to proceed?" (or "…make
/// this edit…?") and numbered choices, each picked by its number key:
///
/// ```text
///  Bash command
///  echo deck-probe > probe.txt
///  Do you want to proceed?
///  ❯ 1. Yes
///    2. Yes, and always allow access to … from this project
///    3. No
///  Esc to cancel · Tab to amend · ctrl+x r to report unwanted prompt
/// ```
pub fn numbered_permission_dialog(lines: &[&str]) -> Option<Approval> {
    let start = lines.len().saturating_sub(40);
    let lines: Vec<&str> = lines[start..].iter().map(|l| trim(l)).collect();
    let question = lines
        .iter()
        .rposition(|l| l.starts_with("Do you want") && l.ends_with('?'))?;
    let mut choices: Vec<String> = Vec::new();
    for line in &lines[question + 1..] {
        let text = match line.strip_prefix('❯') {
            Some(rest) => trim(rest),
            None => line,
        };
        if let Some(dot) = text.find('.') {
            if text[..dot].parse::<usize>().ok() == Some(choices.len() + 1) {
                choices.push(trim(&text[dot + 1..]).to_string());
                continue;
            }
        }
        if text.to_lowercase().starts_with("esc to cancel") {
            break;
        }
    }
    if !(2..=9).contains(&choices.len()) {
        return None;
    }
    // What it wants to do: the lines between the dialog's top rule and the question.
    let mut context: Vec<&str> = Vec::new();
    for line in lines[..question].iter().rev() {
        if line.chars().count() >= 8 && line.chars().all(|c| c == '─' || c == '━') {
            break;
        }
        if line.is_empty() || line.chars().all(|c| c == '╌' || c == '-' || c == '┄') {
            continue;
        }
        context.insert(0, line);
        if context.len() >= 6 {
            break;
        }
    }
    context.push(lines[question]);
    Some(Approval {
        message: context.join("\n"),
        choices,
    })
}

/// The confirmations agents print, lowercased, looked for in the last 10 lines. A hint row alone
/// ("Press enter to confirm", "enter confirm") is not one: a list the user opened ends with it too.
const TRIGGERS: &[&str] = &[
    "do you trust",
    "allow once",
    "approve?",
    "[y/n]",
    "do you want to proceed",
];

/// How many lines of a confirmation known only by its words are told.
const ASK_LINES: usize = 6;

/// The bottom rule of the agent's input box (a rule, a prompt line, a rule) near the bottom of
/// the screen: the agent waits for a prompt there, and what is above it is conversation.
fn input_box_bottom(lines: &[&str]) -> Option<usize> {
    let start = lines.len().saturating_sub(12);
    let rules: Vec<usize> = (start..lines.len())
        .filter(|&i| is_rule(lines[i]))
        .collect();
    rules.windows(2).rev().find_map(|pair| {
        let (top, bottom) = (pair[0], pair[1]);
        let prompt = trim(lines[top + 1]);
        let is_prompt = prompt
            .chars()
            .next()
            .is_some_and(|c| matches!(c, '❯' | '›' | '>'));
        ((2..=6).contains(&(bottom - top)) && is_prompt).then_some(bottom)
    })
}

/// Any agent's confirmation: a dialog with its choices, else one of the known phrases in the last
/// 10 non-empty lines. With the agent's input box on screen only the lines below it count: an
/// answer quoting "Do you trust …?" above the input box is not a question to the user.
pub fn detect(lines: &[&str]) -> Option<Approval> {
    if let Some(dialog) = with_choices(lines) {
        return Some(dialog);
    }
    let lines = match input_box_bottom(lines) {
        Some(bottom) => &lines[bottom + 1..],
        None => lines,
    };
    let non_empty: Vec<usize> = (0..lines.len()).filter(|&i| !lines[i].is_empty()).collect();
    let tail = &non_empty[non_empty.len().saturating_sub(10)..];
    let at = *tail.iter().rev().find(|&&i| {
        let low = lines[i].to_lowercase();
        TRIGGERS.iter().any(|t| low.contains(t))
    })?;
    // What it asks about: the lines right above, as far as they belong to it.
    let mut from = at;
    while from > 0 && at - from + 1 < ASK_LINES && !trim(lines[from - 1]).is_empty() && !is_rule(lines[from - 1]) {
        from -= 1;
    }
    Some(Approval {
        message: lines[from..=at].iter().map(|l| trim(l)).collect::<Vec<_>>().join("\n"),
        choices: Vec::new(),
    })
}

/// A dialog with its choices (`permission::dialog`; Claude Code's also with more under it).
pub fn with_choices(lines: &[&str]) -> Option<Approval> {
    if let Some(d) = super::permission::dialog(lines) {
        return Some(Approval { message: d.message(), choices: d.options });
    }
    numbered_permission_dialog(lines)
}
