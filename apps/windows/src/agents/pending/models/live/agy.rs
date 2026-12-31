//! The model and level agy's own status line names. The server takes them from agy's status payload
//! (`agent.status`) and no longer reads the screen for them; this client still does.
use fugue_agents::screen::agy::{effort_id, split_model_effort};

/// The model agy runs and its reasoning level, as its status line under the input box shows them:
/// the model's name as agy titles it ("Gemini Neon") and the effort id (`xhigh`), when it names one.
///
/// agy draws its input box as a `>` row between two rules; below it come the running shell
/// commands and the status line. agy hands a custom `statusLine` command the model's display
/// name with the effort in it ("Gemini Neon (XHigh)"), which such a command usually prints first
/// ("🤖 Gemini Neon (XHigh) | 📁 repo | …"); agy's own status line puts an effort badge next to
/// the model. Read, bottom up, from the rows below the last input box only, so a line of the
/// conversation is never taken for it, each row split at `|`, `│` and ` · `:
/// - "Name (Effort)" or "Name [Effort]", after any icon;
/// - "Name · Effort" and "Name Effort" (a known model family's name);
/// - a model id that names its effort ("gemini-4-neon-xhigh");
/// - a known family's name alone, first on its row ("Gemini 3.1 Flash Lite", "Orchestrator").
///
/// None when no input box shows (a picker or a question covers it) or no row names a model.
pub fn status_line_model(screen: &str) -> Option<(String, Option<String>)> {
    let lines: Vec<&str> = screen.split('\n').collect();
    let input = lines.iter().enumerate().rposition(|(i, l)| opens_input(l) && i > 0 && is_rule(lines[i - 1]))?;
    lines[input + 1..].iter().rev().find_map(|l| model_in_row(l))
}

fn is_rule(line: &str) -> bool {
    let t = line.trim();
    t.chars().count() >= 10 && t.chars().all(|c| c == '─' || c == '━')
}

/// agy's input row: `>` at its start, then nothing or a space and what is typed.
fn opens_input(line: &str) -> bool {
    let t = line.trim_end();
    t == ">" || t.starts_with("> ")
}

/// Families agy offers models of: a name of one is a model even without an effort beside it.
const FAMILIES: &[&str] = &["gemini", "gemma", "claude", "gpt", "orchestrator", "grok", "llama", "deepseek", "qwen", "kimi", "glm", "mistral", "opus", "sonnet", "haiku"];

fn of_family(name: &str) -> bool {
    let first = name.split(|c: char| c == ' ' || c == '-').next().unwrap_or("").to_ascii_lowercase();
    FAMILIES.iter().any(|f| first == *f || (first.starts_with(f) && first[f.len()..].chars().all(|c| c.is_ascii_digit() || c == '.')))
}

/// A model's name as a status line shows it: a letter first, then letters, digits, spaces and
/// `.-_+`, up to 6 words.
fn is_model_name(name: &str) -> bool {
    let n = name.chars().count();
    (2..=60).contains(&n)
        && name.chars().next().is_some_and(|c| c.is_ascii_alphabetic())
        && name.chars().all(|c| c.is_ascii_alphanumeric() || " .-_+".contains(c))
        && name.split_whitespace().count() <= 6
}

fn model_in_row(row: &str) -> Option<(String, Option<String>)> {
    let mut first = true;
    for cell in row.split(['|', '│', '┃']).flat_map(|c| c.split("   ")) {
        if cell.trim().is_empty() {
            continue;
        }
        let parts: Vec<&str> = cell.split(" · ").collect();
        for (i, part) in parts.iter().enumerate() {
            if let Some(found) = model_in_cell(part, parts.get(i + 1).copied(), first) {
                return Some(found);
            }
            first = false;
        }
    }
    None
}

/// One cell of the status line. `next`: the cell after it within ` · `; `first`: it opens the
/// row, where a name of no known family is taken for a model too when it names an effort.
fn model_in_cell(cell: &str, next: Option<&str>, first: bool) -> Option<(String, Option<String>)> {
    // An icon before the name ("🤖", "◆"): anything up to the first letter or digit.
    let text = cell.trim_start_matches(|c: char| !c.is_alphanumeric()).trim();
    if text.is_empty() {
        return None;
    }
    // "Gemini Neon (XHigh)", "Gemini Neon [XHigh]", "Orchestrator (Carbon)".
    for (open, close) in [('(', ')'), ('[', ']')] {
        let Some(body) = text.strip_suffix(close) else { continue };
        let at = body.rfind(open)?;
        let (name, inner) = (body[..at].trim(), body[at + open.len_utf8()..].trim());
        if !is_model_name(name) || !(first || of_family(name)) {
            return None;
        }
        if let Some(effort) = effort_id(inner) {
            return Some((name.to_string(), Some(effort.to_string())));
        }
        // Not an effort: part of the name (an orchestrator's planner).
        return (of_family(name) && is_model_name(inner)).then(|| (text.to_string(), None));
    }
    if !is_model_name(text) || !of_family(text) {
        return None;
    }
    // "Gemini Neon · XHigh".
    if let Some(effort) = next.and_then(|n| effort_id(n.trim())) {
        return Some((text.to_string(), Some(effort.to_string())));
    }
    // "gemini-4-neon-xhigh": an id that names its effort.
    if !text.contains(' ') {
        if let Some((base, effort)) = split_model_effort(text) {
            return Some((base, Some(effort)));
        }
    }
    // "Gemini Neon XHigh".
    if let Some((name, last)) = text.rsplit_once(' ') {
        if let Some(effort) = effort_id(last).filter(|_| is_model_name(name.trim())) {
            return Some((name.trim().to_string(), Some(effort.to_string())));
        }
    }
    first.then(|| (text.to_string(), None))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn screen(status: &str) -> String {
        let rule = "─".repeat(40);
        format!("  Done with the change.\n{rule}\n>\n{rule}\n  ● [10:00:00] cargo build running\n{rule}\n{status}\n\n")
    }

    #[test]
    fn a_custom_status_line_names_the_model_and_effort() {
        let s = screen("🤖 Gemini Stub (XHigh) | 📁 proj | ⚡️ 12.0% · 30.1k tokens | 📊 5h 2% · 3h");
        assert_eq!(status_line_model(&s), Some(("Gemini Stub".into(), Some("xhigh".into()))));
        // Without the icon, other separators, other words for the level.
        assert_eq!(status_line_model(&screen("Gemini 4 Stub (High) │ proj")), Some(("Gemini 4 Stub".into(), Some("high".into()))));
        assert_eq!(status_line_model(&screen("◆ Claude Stub 5.5 [Extra High]")), Some(("Claude Stub 5.5".into(), Some("xhigh".into()))));
        assert_eq!(status_line_model(&screen("  Gemini Stub · Low · ctx 12%")), Some(("Gemini Stub".into(), Some("low".into()))));
        assert_eq!(status_line_model(&screen("Gemini Stub Max   ctx 40%")), Some(("Gemini Stub".into(), Some("max".into()))));
        assert_eq!(status_line_model(&screen("Gemini Stub Max")), Some(("Gemini Stub".into(), Some("max".into()))));
        assert_eq!(status_line_model(&screen("gemini-stub-xhigh | proj")), Some(("gemini-stub".into(), Some("xhigh".into()))));
        // A model with no levels; an orchestrator with its planner.
        assert_eq!(status_line_model(&screen("🤖 Gemini 3.1 Flash Stub | 📁 proj")), Some(("Gemini 3.1 Flash Stub".into(), None)));
        assert_eq!(status_line_model(&screen("Orchestrator (Carbon) | proj")), Some(("Orchestrator (Carbon)".into(), None)));
    }

    #[test]
    fn what_is_not_the_status_line_is_not_read() {
        // A conversation line above the input box.
        let rule = "─".repeat(40);
        assert_eq!(status_line_model(&format!("Gemini Stub (High) is great\n{rule}\n>\n{rule}\n📁 proj\n")), None);
        // No input box: a picker covers it.
        assert_eq!(status_line_model("Select a model\n  Gemini Stub (High)\n  Gemini Other (Low)\n"), None);
        // Rows that are not a model: a folder, usage, a running command, a branch.
        for row in ["📁 proj | 🌿 main ●", "⚡️ 12.0% · 30.1k tokens", "● [10:00:00] echo Gemini (High) running", "📁 proj | 🌿 fix (high)", "~/repos/gemini (High)", "Working... 12s"] {
            assert_eq!(status_line_model(&screen(row)), None, "{row}");
        }
        // A folder named like a model is not taken for one after the first cell.
        assert_eq!(status_line_model(&screen("Antigravity | 📁 gemini-tools")), None);
    }
}
