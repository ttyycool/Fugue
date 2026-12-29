//! Cursor CLI's live activity from the bottom of its screen (port of Fugue's
//! `CursorActivityProbe`, `Sources/FugueCodingAgents/CursorActivityMonitor.swift`, including the
//! "Loading conversation" fix of 2e33637). Cursor's CLI (`cursor-agent` / `agent`) reports no
//! OSC 7501 status, so its state is read from its own Ink TUI chrome:
//!
//! - **Blocked**: approval dropdown (`Run (once) (y)` + `Skip (esc or n)`), mode-switch approval,
//!   AskQuestion, plan approval (`Ready to build?` + `Yes, build locally`), workspace trust, or the
//!   decision prompt bar.
//! - **Working**: `ctrl+c to stop` right-aligned on the composer row, or Cursor's 2-cell Braille
//!   spinner row (`⠀⠞`/`⠠⠜`/`⠰⠰`/`⠘⠤`/`⠘⠆`/`⠘⠣`/`⠰⠳`/`⠠⠛` + an active verb) right above the
//!   composer.
//! - **Idle**: the composer row without either, or the idle footer.

use crate::facts::CursorObservation;
use fugue_protocol::BlockedKind;

/// Cursor CLI's 2-cell Braille spinner frames (`spinner-definitions.ts`, 250 ms interval).
pub const SPINNER_FRAMES: &[&str] = &["⠀⠞", "⠠⠜", "⠰⠰", "⠘⠤", "⠘⠆", "⠘⠣", "⠰⠳", "⠠⠛"];

const SINGLE_CELL_SPINNERS: &str = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏";

fn swift_trim(line: &str) -> &str {
    line.trim_matches(|c: char| c.is_whitespace())
}

fn blocked(kind: BlockedKind, message: &str) -> CursorObservation {
    CursorObservation::Blocked {
        kind,
        message: message.to_string(),
    }
}

/// What Cursor's screen shows. `lines`: the bottom of the screen; `title`: the terminal title
/// (Cursor's optional status indicators, used when the screen says nothing).
pub fn observe(lines: &[&str], title: &str) -> CursorObservation {
    let non_empty: Vec<&str> = lines
        .iter()
        .flat_map(|l| l.split('\r'))
        .map(swift_trim)
        .filter(|l| !is_blank_or_box_padding(l))
        .collect();
    if non_empty.is_empty() {
        return observe_title(title).unwrap_or(CursorObservation::Unknown);
    }
    let bottom = &non_empty[non_empty.len().saturating_sub(20)..];

    // 1. Anchor on the bottom-most composer row (`→ …`, or ASCII `>` / `!` / `&`). With a composer
    // on screen, a trust/plan/decision box above it is finished history; only prompts at or below
    // the composer (or anywhere in the bottom window when it is hidden) block.
    if let Some((index, has_ctrl_c_stop)) = find_composer_row(bottom) {
        if let Some(b) = detect_blocked(&bottom[index..]) {
            return told(b, lines);
        }
        if has_ctrl_c_stop {
            return CursorObservation::Working;
        }
        let above = &bottom[index.saturating_sub(5)..index];
        // Cursor's live `topStatus` slot right above the composer (or above a `Tip:` line) covers
        // working without `ctrl+c to stop`: submitting, typing a follow-up draft, narrow
        // terminals, `Summarizing`, `Reconnecting`.
        if has_live_top_status_spinner(above) {
            return CursorObservation::Working;
        }
        return CursorObservation::Idle {
            cancelled: contains_user_cancellation(above),
        };
    }

    // 2. Composer hidden: blocked dialogs before working (Cursor can keep its generating banner
    // mounted above them).
    if let Some(b) = detect_blocked(&bottom[bottom.len().saturating_sub(14)..]) {
        return told(b, lines);
    }

    // 3. No composer and not blocked (prompt bar hidden, `/diff` while generating).
    let tail_six = &bottom[bottom.len().saturating_sub(6)..];
    if tail_six
        .iter()
        .any(|l| is_spinner_status_line(l) || is_diff_generating_row(l))
    {
        return CursorObservation::Working;
    }

    // 4. Known idle footer chrome without a composer row (Ctrl+C/D exit confirmation).
    let tail_four = &bottom[bottom.len().saturating_sub(4)..];
    for line in tail_four {
        let lower = line.to_lowercase();
        if lower.contains("press ctrl+c again to exit")
            || lower.contains("press ctrl+d again to exit")
        {
            return CursorObservation::Idle { cancelled: true };
        }
    }
    if tail_four.iter().any(|l| is_footer_status_line(l)) {
        return CursorObservation::Idle { cancelled: false };
    }
    observe_title(title).unwrap_or(CursorObservation::Unknown)
}

/// Cursor's live `topStatus` spinner row: `⠠⠛ Running  174.01k tokens`, `⠀⠞ Thinking`,
/// `⠘⠆ Generating`, `⠰⠰ Summarizing`, `⠠⠜ Reconnecting (attempt 1, 3s)`.
pub fn is_spinner_status_line(trimmed: &str) -> bool {
    spinner_status_word(trimmed).is_some()
}

fn has_live_top_status_spinner(above: &[&str]) -> bool {
    let Some(last) = above.last() else {
        return false;
    };
    if is_spinner_status_line(last) {
        return true;
    }
    if (last.starts_with("Tip:") || last.starts_with("Tip ")) && above.len() >= 2 {
        return is_spinner_status_line(above[above.len() - 2]);
    }
    false
}

fn spinner_status_word(line: &str) -> Option<String> {
    if line.is_empty() {
        return None;
    }
    let mut remainder: Option<&str> = SPINNER_FRAMES
        .iter()
        .find_map(|frame| line.strip_prefix(frame));
    if remainder.is_none() {
        let mut chars = line.chars();
        if let Some(first) = chars.next() {
            if SINGLE_CELL_SPINNERS.contains(first) {
                let next_is_braille = chars
                    .clone()
                    .next()
                    .is_some_and(|c| ('\u{2800}'..='\u{28FF}').contains(&c));
                if !next_is_braille {
                    remainder = Some(chars.as_str());
                }
            }
        }
    }
    let remainder = remainder?;
    if !remainder.chars().next()?.is_whitespace() {
        return None;
    }
    let rest = swift_trim(remainder);
    if rest.is_empty() || rest.chars().count() > 96 {
        return None;
    }
    // `--resume` draws the same spinner beside "Loading conversation" while it loads the chat,
    // right above the composer: that is Cursor starting up, not a turn (2e33637).
    if rest.starts_with("Loading conversation") {
        return None;
    }
    let first_word: String = rest.chars().take_while(|c| c.is_alphabetic()).collect();
    let mut word_chars = first_word.chars();
    let first_char = word_chars.next()?;
    if first_word.chars().count() < 3
        || !first_char.is_ascii_uppercase()
        || !word_chars.all(|c| c.is_ascii_lowercase())
    {
        return None;
    }
    let after = swift_trim(&rest[first_word.len()..]);
    if after.is_empty() || after == "..." || after == "…" {
        return Some(first_word);
    }
    let lower_after = after.to_lowercase();
    if lower_after.ends_with("tokens")
        || lower_after.contains("attempt ")
        || after.chars().count() <= 48
    {
        return Some(first_word);
    }
    None
}

fn is_blank_or_box_padding(trimmed: &str) -> bool {
    trimmed.is_empty() || trimmed.chars().all(|c| c == '│' || c.is_whitespace())
}

fn is_diff_generating_row(line: &str) -> bool {
    line.starts_with("Generating  —") || line.starts_with("Generating —")
}

/// `line` ends with `suffix` and at least `min_ws` whitespace characters precede it.
fn ends_with_after_spaces(line: &str, suffix: &str, min_ws: usize) -> Option<usize> {
    let head = line.strip_suffix(suffix)?;
    let trimmed = head.trim_end_matches(|c: char| c.is_whitespace());
    let spaces = head[trimmed.len()..].chars().count();
    (spaces >= min_ws).then_some(trimmed.len())
}

/// Cursor's footer status line (`AgentScreenChrome.cursor.statusLines`):
/// - `^\S.*?(?:\s·\s\d+(?:\.\d+)?%)?\s{3,}(?:Run Everything|Run in Sandbox|Auto-review)$`
/// - `^\S.*\s·\s\d+(?:\.\d+)?%$`
/// - `^\S.*\s·\sMAX$`
fn is_footer_status_line(line: &str) -> bool {
    if line.chars().next().is_none_or(|c| c.is_whitespace()) {
        return false;
    }
    for label in ["Run Everything", "Run in Sandbox", "Auto-review"] {
        if ends_with_after_spaces(line, label, 3).is_some_and(|head| head > 0) {
            return true;
        }
    }
    // "… · 25.7%"
    if let Some(head) = line.strip_suffix('%') {
        let number_start = head
            .char_indices()
            .rev()
            .take_while(|(_, c)| c.is_ascii_digit() || *c == '.')
            .last()
            .map(|(i, _)| i);
        if let Some(start) = number_start {
            let number = &head[start..];
            let valid = !number.starts_with('.')
                && !number.ends_with('.')
                && number.matches('.').count() <= 1;
            if valid && separated_by_dot(&head[..start]) {
                return true;
            }
        }
    }
    if let Some(head) = line.strip_suffix("MAX") {
        if separated_by_dot(head) {
            return true;
        }
    }
    false
}

/// `head` ends with `\s·\s` and has something before it.
fn separated_by_dot(head: &str) -> bool {
    let mut rev = head.chars().rev();
    let (Some(a), Some(dot), Some(b)) = (rev.next(), rev.next(), rev.next()) else {
        return false;
    };
    a.is_whitespace() && dot == '·' && b.is_whitespace() && rev.next().is_some()
}

fn contains_user_cancellation(lines: &[&str]) -> bool {
    lines[lines.len().saturating_sub(3)..].iter().any(|l| {
        let lower = l.to_lowercase();
        lower.contains("cancelled by user") || lower.contains("aborted by user")
    })
}

/// The bottom-most composer row in the last 12 lines: (index, has `ctrl+c to stop`).
fn find_composer_row(bottom: &[&str]) -> Option<(usize, bool)> {
    let lower_bound = bottom.len().saturating_sub(12);
    for index in (lower_bound..bottom.len()).rev() {
        let line = bottom[index];
        let mut chars = line.chars();
        let Some(first) = chars.next() else { continue };
        let is_arrow = first == '→';
        let is_alternate = first == '>' || first == '!' || first == '&';
        if !is_arrow && !is_alternate {
            continue;
        }
        let after_glyph = chars.as_str();
        if !after_glyph.is_empty() && !after_glyph.chars().next().is_some_and(char::is_whitespace) {
            continue;
        }
        let ctrl_c_head = trailing_ctrl_c_stop(line);
        let has_ctrl_c_stop = ctrl_c_head.is_some();
        let stripped = match trailing_ctrl_c_stop(after_glyph) {
            Some(end) => &after_glyph[..end],
            None => after_glyph,
        };
        let inner = swift_trim(stripped);
        if !is_arrow && !has_ctrl_c_stop && !is_idle_composer_placeholder(inner) {
            continue;
        }
        return Some((index, has_ctrl_c_stop));
    }
    None
}

/// `\s{2,}ctrl\+c to stop$` (case-insensitive): the byte offset where the whitespace begins.
fn trailing_ctrl_c_stop(line: &str) -> Option<usize> {
    const MARK: &str = "ctrl+c to stop";
    if line.len() < MARK.len() || !line.is_char_boundary(line.len() - MARK.len()) {
        return None;
    }
    let (head, tail) = line.split_at(line.len() - MARK.len());
    if !tail.eq_ignore_ascii_case(MARK) {
        return None;
    }
    let trimmed = head.trim_end_matches(|c: char| c.is_whitespace());
    (head[trimmed.len()..].chars().count() >= 2).then_some(trimmed.len())
}

fn is_idle_composer_placeholder(inner: &str) -> bool {
    let lower = inner.to_lowercase();
    let lower = lower.trim_matches(|c: char| c == '.' || c == '…' || c == ' ');
    lower == "plan, search, build anything"
        || lower == "add a follow-up"
        || lower == "add a followup"
        || lower.starts_with("add a follow-up —")
        || lower.starts_with("add a follow-up -")
        || lower == "run a command"
        || lower.starts_with("run a command —")
        || lower.starts_with("run a command -")
}

const DECISION_APPROVE_PREFIXES: &[&str] = &[
    "run (once)",
    "run outside sandbox (once)",
    "allow once",
    "allow search",
    "proceed",
    "delete",
    "fetch",
    "approve mode switch",
];

const DECISION_REJECT_HINTS: &[&str] = &["(esc or n)", "(n or esc)", "(esc or n or p)", "(p)"];

const WAITING_FOR_DECISION: &str = "Waiting for decision";
const WAITING_FOR_CONFIRMATION: &str = "Waiting for confirmation";

/// `found`, with what Cursor asks for (the command, the reason) where the dialog is on screen, in
/// place of the words that only name the wait.
fn told(found: CursorObservation, lines: &[&str]) -> CursorObservation {
    let CursorObservation::Blocked { kind: BlockedKind::Permission, ref message } = found else {
        return found;
    };
    if message != WAITING_FOR_DECISION && message != WAITING_FOR_CONFIRMATION {
        return found;
    }
    match super::permission::dialog(lines).map(|d| d.message()) {
        Some(asked) if !asked.is_empty() => blocked(BlockedKind::Permission, &asked),
        _ => found,
    }
}

fn detect_blocked(window: &[&str]) -> Option<CursorObservation> {
    for line in window {
        let lower = line.to_lowercase();
        if lower.contains("waiting for decision (y/n/p)") {
            return Some(blocked(BlockedKind::Permission, WAITING_FOR_DECISION));
        }
        if lower.contains("approve mode switch (y/n)") {
            return Some(blocked(BlockedKind::Permission, "Approve mode switch"));
        }
        if lower.contains("answer questions (enter to select/next") {
            return Some(blocked(BlockedKind::Question, "Waiting for your answer"));
        }
        if lower.contains("edit the image prompt, then press enter to generate")
            || lower.contains("edit the prompt, then press enter to generate")
        {
            return Some(blocked(BlockedKind::Permission, "Edit image prompt"));
        }
        if lower.contains("tell the agent what to do instead (enter to send") {
            return Some(blocked(BlockedKind::Question, "Waiting for instructions"));
        }
        if lower.contains("describe how to revise the plan (enter to submit") {
            return Some(blocked(BlockedKind::Question, "Waiting for plan revision"));
        }
    }

    let decision = &window[window.len().saturating_sub(12)..];
    let (mut approve, mut reject, mut ready_to_build, mut build_locally) =
        (false, false, false, false);
    let (mut enable_net, mut disable_net, mut trust_prompt, mut trust_option) =
        (false, false, false, false);
    for line in decision {
        let lower = line.to_lowercase();
        let option = strip_option_prefix(&lower);
        if option.ends_with("(y)")
            && DECISION_APPROVE_PREFIXES
                .iter()
                .any(|p| option.starts_with(p))
        {
            approve = true;
        }
        if DECISION_REJECT_HINTS.iter().any(|h| option.ends_with(h)) {
            reject = true;
        }
        if lower.ends_with("ready to build?") {
            ready_to_build = true;
        }
        if lower.contains("yes, build locally") {
            build_locally = true;
        }
        if lower.contains("enable network access in sandbox") {
            enable_net = true;
        }
        if lower.contains("disable network access in sandbox") {
            disable_net = true;
        }
        if lower.contains("do you trust the contents of this directory?") {
            trust_prompt = true;
        }
        if lower.contains("trust this workspace") {
            trust_option = true;
        }
    }
    if approve && reject {
        return Some(blocked(BlockedKind::Permission, WAITING_FOR_CONFIRMATION));
    }
    if ready_to_build && build_locally {
        return Some(blocked(BlockedKind::Permission, "Approve plan"));
    }
    if enable_net && disable_net {
        return Some(blocked(BlockedKind::Permission, "Sandbox network approval"));
    }
    if trust_prompt && trust_option {
        return Some(blocked(BlockedKind::Permission, "Trust workspace"));
    }
    None
}

fn strip_option_prefix(lower: &str) -> &str {
    lower.trim_start_matches(|c: char| "❯›>●○▸▶→*-• \t".contains(c))
}

/// Cursor's title status indicators (`display.showStatusIndicators: true`): `Chat - ⏳ …`.
fn observe_title(title: &str) -> Option<CursorObservation> {
    let (_, suffix) = title.rsplit_once(" - ")?;
    let suffix = swift_trim(suffix);
    if suffix.is_empty() {
        return None;
    }
    // 📂 is "Loading conversation" (a resume), not work (2e33637).
    let working_icons = ["⏳", "🔄", "⌨️", "🧭", "📋", "📤"];
    if working_icons.iter().any(|i| suffix.starts_with(i))
        || ["Working ···", "Working .··", "Working ..·", "Working ..."].contains(&suffix)
    {
        return Some(CursorObservation::Working);
    }
    if suffix.starts_with('❓') {
        return Some(blocked(BlockedKind::Question, "Waiting for you"));
    }
    if suffix.starts_with('🔐') {
        return Some(blocked(BlockedKind::Permission, "Waiting for confirmation"));
    }
    if suffix.starts_with('✅') {
        return Some(CursorObservation::Idle { cancelled: false });
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn spinner_lines() {
        assert!(!is_spinner_status_line("⠀⠞ Loading conversation"));
        assert!(is_spinner_status_line("⠠⠛ Running subagent  1.73k tokens"));
        assert!(is_spinner_status_line("⠰⠰ Thinking  908 tokens"));
        assert!(is_spinner_status_line("⠋ Working"));
        assert!(
            !is_spinner_status_line("⠋⠙ Working"),
            "a single-cell glyph before Braille"
        );
        assert!(
            !is_spinner_status_line("⠠⠛ running"),
            "the verb is capitalised"
        );
        for frame in SPINNER_FRAMES {
            assert!(is_spinner_status_line(&format!(
                "{frame} Running  42 tokens"
            )));
        }
    }

    #[test]
    fn footer_status_lines() {
        assert!(is_footer_status_line("Gemini 4 Argon High · 1.9%"));
        assert!(is_footer_status_line("Gemini 4 Neon 1M Extra High · MAX"));
        assert!(is_footer_status_line(
            "Composer 2.5 · 12%          Auto-review"
        ));
        assert!(is_footer_status_line(
            "Auto Balance · MAX                                   Run Everything"
        ));
        assert!(!is_footer_status_line("All tests passed"));
        assert!(!is_footer_status_line("· 12%"));
    }

    #[test]
    fn ctrl_c_stop() {
        assert!(trailing_ctrl_c_stop("→ Add a follow-up    ctrl+c to stop").is_some());
        assert!(trailing_ctrl_c_stop("→ Add a follow-up ctrl+c to stop").is_none());
        assert!(trailing_ctrl_c_stop("ctrl+c to stop").is_none());
    }

    #[test]
    fn title_fallback() {
        assert_eq!(
            observe(&[], "Chat - ⏳ Working .··"),
            CursorObservation::Working
        );
        assert_eq!(
            observe(&[], "Chat - 🔐 Waiting for confirmation"),
            blocked(BlockedKind::Permission, "Waiting for confirmation")
        );
        assert_eq!(
            observe(&[], "Chat - ✅ Ready"),
            CursorObservation::Idle { cancelled: false }
        );
        assert_eq!(observe(&[], "Cursor Agent"), CursorObservation::Unknown);
        assert_eq!(
            observe(&[], "Chat - 📂 Loading conversation"),
            CursorObservation::Unknown
        );
    }
}
