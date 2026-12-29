//! An error Antigravity (agy) printed in reply to the prompt above it (port of Deck's
//! `DeckTranscriptFallback.detectPromptError`). agy prints
//!
//! ```text
//! > asdasd
//!
//! ⚠ failed to construct executor: unknown model key …
//! Error ID: b7487846-…
//! ```
//!
//! and writes neither to its log when it fails before starting the turn. Only the last `⚠` near
//! the bottom of the screen counts, and only when the prompt echo is right above it: a later
//! exchange leaves the old error behind the newer prompt.

use super::trim;

/// Antigravity's in-turn authorization menu. A partial redraw or a different
/// tool in any scoped label must not produce an actionable choice.
pub fn permission_dialog(lines: &[&str]) -> Option<super::claude::SessionDialog> {
    let question = lines.iter().rposition(|line| trim(line) == "Grant requested permission?")?;
    let tool = lines[..question].iter().rev().map(|l| trim(l)).find(|l| !l.is_empty())?;
    if !tool.starts_with("tool:") || tool.len() <= 5 || tool.contains(char::is_whitespace) {
        return None;
    }
    let options = vec![
        "Yes, grant permission".to_owned(),
        format!("Yes, and always grant permission for '{tool}' in this conversation"),
        format!("Yes, and always grant permission for '{tool}' (Persist to settings.json)"),
        "No, deny permission".to_owned(),
        format!("No, and always deny permission for '{tool}' in this conversation"),
        format!("No, and always deny permission for '{tool}' (Persist to settings.json)"),
    ];
    let mut rows: Vec<String> = Vec::new();
    let mut highlighted = None;
    let mut footer = false;
    for line in &lines[question + 1..] {
        let text = trim(line);
        if text.is_empty() { continue; }
        if text.starts_with("↑/↓ Navigate") || text.starts_with('🤖') {
            footer = true;
            continue;
        }
        if footer { return None; }
        let marked = text.strip_prefix(['>', '❯', '›', '▶', '▸', '→']);
        let text = marked.unwrap_or(text).trim_start();
        if let Some(label) = text.strip_prefix(&format!("{}. ", rows.len() + 1)) {
            if marked.is_some() && highlighted.replace(rows.len()).is_some() { return None; }
            rows.push(label.to_owned());
        } else if marked.is_none() {
            rows.last_mut()?.push_str(text);
        } else {
            return None;
        }
    }
    let compact = |s: &String| s.split_whitespace().collect::<String>();
    if highlighted.is_none() || !rows.iter().map(compact).eq(options.iter().map(compact)) {
        return None;
    }
    Some(super::claude::SessionDialog {
        detail: "choice", heading: tool.to_owned(), options, highlighted, details: None,
        prompt: "Grant requested permission?".to_owned(),
    })
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PromptError {
    pub prompt: String,
    pub message: String,
}

pub fn prompt_error(lines: &[&str]) -> Option<PromptError> {
    let start = lines.len().saturating_sub(40);
    let window: Vec<&str> = lines[start..].iter().map(|l| trim(l)).collect();
    let error_index = window.iter().rposition(|l| l.starts_with('⚠'))?;

    // The prompt echo above it: blank lines, then the prompt (it may wrap onto a few lines).
    let mut index = error_index as isize - 1;
    while index >= 0 && window[index as usize].is_empty() {
        index -= 1;
    }
    let mut prompt_lines: Vec<String> = Vec::new();
    while index >= 0 && prompt_lines.len() < 8 {
        let line = window[index as usize];
        if let Some(p) = line.strip_prefix("> ").or_else(|| line.strip_prefix("❯ ")) {
            prompt_lines.insert(0, p.to_string());
            break;
        }
        if line.is_empty() || line.starts_with('─') || line.starts_with('⚠') {
            return None;
        }
        prompt_lines.insert(0, line.to_string());
        index -= 1;
    }
    if index < 0 || prompt_lines.first().is_none_or(|p| trim(p).is_empty()) {
        return None;
    }

    // The error, with the lines that continue it ("Error ID: …"), up to a blank line.
    // "⚠️" may carry a variation selector after the sign.
    let first = window[error_index]['⚠'.len_utf8()..]
        .trim_start_matches(|c: char| c == '\u{FE0F}' || c.is_whitespace());
    let mut message_lines = vec![trim(first).to_string()];
    let mut next = error_index + 1;
    while next < window.len() && !window[next].is_empty() && message_lines.len() < 6 {
        message_lines.push(window[next].to_string());
        next += 1;
    }
    let message = message_lines.join("\n");
    if message.is_empty() {
        return None;
    }

    // A prompt echoed below the error means the user has moved on. The input box also starts
    // with "> ", but its bottom border follows it.
    for later in next..window.len() {
        if window[later].starts_with('>') || window[later].starts_with('❯') {
            let following = window[later + 1..].iter().find(|l| !l.is_empty());
            if let Some(following) = following {
                if !following.starts_with('─') {
                    return None;
                }
            }
        }
    }
    Some(PromptError {
        prompt: trim(&prompt_lines.join("\n")).to_string(),
        message,
    })
}

/// The reasoning level a word names (agy's status line payload, a model's display name), as the launchers spell it
/// (`--effort`): "XHigh", "Extra High" → `xhigh`. None for any other word.
pub fn effort_id(word: &str) -> Option<&'static str> {
    let key: String = word.chars().filter(|c| c.is_ascii_alphanumeric()).collect::<String>().to_ascii_lowercase();
    Some(match key.as_str() {
        "none" => "none",
        "minimal" => "minimal",
        "low" => "low",
        "medium" | "med" => "medium",
        "high" => "high",
        "xhigh" | "extrahigh" | "extra" => "xhigh",
        "max" | "maximum" => "max",
        "ultra" => "ultra",
        _ => return None,
    })
}

/// An agy model id with its effort at the end (`gemini-4-neon-xhigh`, as agy logs it): the id
/// without it and the effort. None for an id without one.
pub fn split_model_effort(id: &str) -> Option<(String, String)> {
    let (base, effort) = id.trim().rsplit_once('-')?;
    let effort = effort.to_ascii_lowercase();
    (!base.is_empty() && ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"].contains(&effort.as_str()))
        .then(|| (base.to_string(), effort))
}

#[cfg(test)]
mod status_tests {
    use super::*;

    #[test]
    fn effort_words_and_logged_ids() {
        assert_eq!(effort_id("XHigh"), Some("xhigh"));
        assert_eq!(effort_id("Extra High"), Some("xhigh"));
        assert_eq!(effort_id("medium"), Some("medium"));
        assert_eq!(effort_id("Carbon"), None);
        assert_eq!(split_model_effort("gemini-4-stub-xhigh"), Some(("gemini-4-stub".into(), "xhigh".into())));
        assert_eq!(split_model_effort("gemini-pro-orchestrator"), None);
    }
}
