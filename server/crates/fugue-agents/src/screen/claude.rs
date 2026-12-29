//! Claude Code's own bottom-of-screen UI: its session dialogs (port of Deck's
//! `DeckAgentInterstitial.locateClaudeDialog`), its "Waiting for N background agents" spinner
//! (`DeckBackgroundWork.screenSaysWaitingForAgents`), compacting
//! (`DeckLocalTrackAReader.terminalShowsCompaction`) and its API retry line
//! (`DeckLocalTrackAReader.terminalAPIRetry`).

use super::{is_rule, trim};
use fugue_protocol::ApiRetry;

/// A Claude Code dialog in the middle of a session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionDialog {
    /// `session_paused` (its safeguards flagged the session) or `choice` (a limit or model menu).
    pub detail: &'static str,
    /// The dialog's own heading ("Session paused").
    pub heading: String,
    pub options: Vec<String>,
    pub highlighted: Option<usize>,
    /// Its "Details: `[frontier_llm]`" line.
    pub details: Option<String>,
    /// What it says, paragraphs unwrapped.
    pub prompt: String,
}

/// "❯ 1. Switch to Opus 5" / "2. Edit prompt and retry": (number, label, highlighted).
fn numbered_option(raw: &str) -> Option<(u32, String, bool)> {
    let mut text = trim(raw);
    let mut highlighted = false;
    if let Some(rest) = text.strip_prefix('❯') {
        highlighted = true;
        text = rest.trim_start_matches(' ');
    }
    let digits: String = text.chars().take_while(|c| c.is_ascii_digit()).collect();
    if !(1..=2).contains(&digits.len()) {
        return None;
    }
    let number: u32 = digits.parse().ok()?;
    let rest = &text[digits.len()..];
    let rest = rest.strip_prefix('.').or_else(|| rest.strip_prefix(')'))?;
    let rest = rest.strip_prefix(' ')?;
    let label = trim(rest);
    if label.is_empty() || label.chars().count() > 120 {
        return None;
    }
    Some((number, label.to_string(), highlighted))
}

const HIGHLIGHT_MARKERS: &[char] = &['›', '❯', '>', '▶', '▸', '→'];

/// A Claude Code dialog at the bottom of the screen: a rule (coloured on screen), the dialog's
/// heading and what it says, and numbered options with one highlighted (`❯`), which end the
/// screen (a hint line or two may follow; no input box does). Claude Code 2.1.339:
///
/// ```text
/// ✻ Waiting for API response · will retry in 0s · check your network
/// ────────────────────────────────────────────────
///   Session paused
///
///   Opus 5.5's safeguards flagged this session. …
///
///   Details: `[frontier_llm]`
///
///   ❯ 1. Switch to Opus 5
///     2. Edit prompt and retry with Opus 5.5
/// ```
///
/// Not one: the permission dialog ("Do you want to proceed?", the approval detector's),
/// AskUserQuestion's picker ("Type something.", Claude's log), the input box (a rule under it), a
/// numbered list in a reply (the input box under it).
pub fn session_dialog(lines: &[&str]) -> Option<SessionDialog> {
    let last_option = (0..lines.len())
        .rev()
        .find(|&i| numbered_option(lines[i]).is_some())?;
    // Below the options: blank lines and at most a few hints, no rule (the input box's) and no
    // prompt line.
    let below: Vec<&str> = lines[last_option + 1..]
        .iter()
        .map(|l| trim(l))
        .filter(|l| !l.is_empty())
        .collect();
    if below.len() > 3
        || below.iter().any(|l| {
            is_rule(l)
                || l.chars()
                    .next()
                    .is_some_and(|c| HIGHLIGHT_MARKERS.contains(&c))
        })
    {
        return None;
    }

    // The options, upwards from the last: numbered from 1, a wrapped or described line between
    // them at most.
    struct Found {
        line: usize,
        number: u32,
        label: String,
        highlighted: bool,
    }
    let mut found: Vec<Found> = Vec::new();
    let mut gap = 0;
    let mut index = last_option as isize;
    while index >= 0 {
        let line = lines[index as usize];
        if let Some((number, label, highlighted)) = numbered_option(line) {
            if let Some(next) = found.first() {
                if number + 1 != next.number {
                    return None;
                }
            }
            found.insert(
                0,
                Found {
                    line: index as usize,
                    number,
                    label,
                    highlighted,
                },
            );
            gap = 0;
            if number == 1 {
                break;
            }
        } else {
            gap += 1;
            if gap > 2 || is_rule(line) {
                return None;
            }
        }
        index -= 1;
    }
    let first = found.first()?;
    if first.number != 1
        || !(2..=9).contains(&found.len())
        || found.iter().filter(|f| f.highlighted).count() != 1
    {
        return None;
    }
    // AskUserQuestion's picker: its own card answers it.
    if found.iter().any(|f| {
        let low = f.label.to_lowercase();
        low.starts_with("type something")
            || low.starts_with("chat about this")
            || low.starts_with('[')
    }) {
        return None;
    }

    // Up to the rule above: the heading and what the dialog says.
    let rule = (first.line.saturating_sub(30)..first.line)
        .rev()
        .find(|&i| is_rule(lines[i]) && trim(lines[i]).chars().count() >= 8)?;
    let body: Vec<&str> = lines[rule + 1..first.line]
        .iter()
        .map(|l| trim(l))
        .collect();
    let hints = below.join(" ").to_lowercase();
    if body
        .iter()
        .any(|l| l.starts_with("Do you want") && l.ends_with('?'))
        || hints.contains("tab to amend")
    {
        return None;
    }
    if body
        .iter()
        .any(|l| l.contains('☐') || l.contains('☒') || l.contains("✔ Submit"))
    {
        return None;
    }
    let heading_index = body.iter().position(|l| !l.is_empty())?;
    let heading = body[heading_index].to_string();

    let mut details = None;
    let mut text = Vec::new();
    for line in &body[heading_index + 1..] {
        if let Some(rest) = line.strip_prefix("Details:") {
            let d = rest.trim_matches(|c: char| c.is_whitespace() || c == '`');
            details = (!d.is_empty()).then(|| d.to_string());
            continue;
        }
        text.push(*line);
    }
    let paused = heading.to_lowercase() == "session paused"
        || body
            .iter()
            .any(|l| l.to_lowercase().contains("safeguards flagged this session"));
    Some(SessionDialog {
        detail: if paused { "session_paused" } else { "choice" },
        heading,
        options: found.iter().map(|f| f.label.clone()).collect(),
        highlighted: found.iter().position(|f| f.highlighted),
        details,
        prompt: unwrapped(&text),
    })
}

/// What a dialog says, as paragraphs: the lines the terminal wrapped joined again.
fn unwrapped(lines: &[&str]) -> String {
    let mut paragraphs: Vec<String> = Vec::new();
    let mut current = String::new();
    for line in lines {
        if line.is_empty() {
            if !current.is_empty() {
                paragraphs.push(std::mem::take(&mut current));
            }
            continue;
        }
        if current.is_empty() {
            current = line.to_string();
        } else {
            let joins_wide = !current.chars().last().is_some_and(|c| c.is_ascii())
                && !line.chars().next().is_some_and(|c| c.is_ascii());
            if !joins_wide {
                current.push(' ');
            }
            current.push_str(line);
        }
    }
    if !current.is_empty() {
        paragraphs.push(current);
    }
    paragraphs.truncate(8);
    paragraphs.join("\n\n")
}

/// Claude Code's spinner line while it waits on background subagents: "✻ Waiting for 1
/// background agent to finish" (also "… and 2 dynamic workflows to finish"). Only a spinner line
/// counts (a glyph, then the words), not the phrase quoted in the conversation. Some(n agents).
pub fn waiting_for_background_agents(lines: &[&str]) -> Option<u32> {
    let start = lines.len().saturating_sub(40);
    for raw in &lines[start..] {
        let line = trim(raw);
        let mut chars = line.chars();
        let Some(first) = chars.next() else { continue };
        if first.is_alphanumeric() || first.is_whitespace() {
            continue;
        }
        let rest = trim(chars.as_str());
        let Some(tail) = rest.strip_prefix("Waiting for ") else {
            continue;
        };
        let digits: String = tail.chars().take_while(|c| c.is_ascii_digit()).collect();
        if digits.is_empty() {
            continue;
        }
        if tail[digits.len()..].starts_with(" background agent") {
            return digits.parse().ok();
        }
    }
    None
}

/// Claude Code compacting its context right now ("Compacting conversation…"). The log records a
/// compaction only once it is done, so the screen is the one place to see it in progress.
pub fn compacting(lines: &[&str]) -> bool {
    lines
        .iter()
        .filter(|l| !l.is_empty())
        .rev()
        .take(14)
        .any(|l| l.to_lowercase().contains("compacting conversation"))
}

/// The number right after the first of `prefixes` that is followed by a digit.
fn number_after(lowered: &str, prefixes: &[&str]) -> Option<u32> {
    for prefix in prefixes {
        let mut from = 0;
        while let Some(pos) = lowered[from..].find(prefix) {
            let after = &lowered[from + pos + prefix.len()..];
            let digits: String = after.chars().take_while(|c| c.is_ascii_digit()).collect();
            if !digits.is_empty() {
                return digits.parse().ok();
            }
            from += pos + prefix.len();
        }
    }
    None
}

/// Claude Code waiting to retry a request that failed or got no answer, as its spinner line says
/// ("✻ Waiting for API response · will retry in 0s · check your network"; earlier versions
/// "⎿ API Error (…) · Retrying in 5 seconds… (attempt 2/10)"). Unknown numbers are 0.
pub fn api_retry(lines: &[&str]) -> Option<ApiRetry> {
    let non_empty: Vec<&str> = lines.iter().copied().filter(|l| !l.is_empty()).collect();
    let start = non_empty.len().saturating_sub(24);
    for raw in non_empty[start..].iter().rev() {
        let line = trim(raw);
        // Claude's own status line starts with its spinner glyph or "⎿", not with a word: a reply
        // that quotes these words is not one.
        let Some(first) = line.chars().next() else {
            continue;
        };
        if first.is_alphanumeric() {
            continue;
        }
        let lowered = line.to_lowercase();
        let waiting = lowered.contains("waiting for api response");
        let retrying = number_after(&lowered, &["retrying in "]).is_some();
        if !waiting && !retrying {
            continue;
        }
        let seconds = number_after(&lowered, &["retry in ", "retrying in "]).unwrap_or(0);
        let attempt = number_after(&lowered, &["attempt "]).unwrap_or(0);
        return Some(ApiRetry { seconds, attempt });
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn numbered_options() {
        assert_eq!(
            numbered_option("  ❯ 1. Switch to Opus 5"),
            Some((1, "Switch to Opus 5".into(), true))
        );
        assert_eq!(
            numbered_option("2) Retry"),
            Some((2, "Retry".into(), false))
        );
        assert_eq!(numbered_option("1.Retry"), None);
        assert_eq!(numbered_option("123. x"), None);
        assert_eq!(numbered_option("❯ "), None);
    }

    #[test]
    fn retry_numbers() {
        let lines = ["⎿  API Error (Request timed out.) · Retrying in 5 seconds… (attempt 2/10)"];
        assert_eq!(
            api_retry(&lines),
            Some(ApiRetry {
                seconds: 5,
                attempt: 2
            })
        );
        assert_eq!(
            api_retry(&["✻ Thinking… (esc to interrupt)"]),
            None,
            "not a retry line"
        );
    }
}
