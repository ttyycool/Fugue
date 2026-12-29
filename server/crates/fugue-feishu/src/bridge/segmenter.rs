//! Cleaning and slicing of a terminal capture for Feishu cards, as the Mac app does it. A port of
//! `FeishuTerminalOutputSegmenter` (Sources/FugueCodingAgents/FeishuDualTrackExtractor.swift).
//!
//! Character counts are Unicode scalar counts; Swift counts grapheme clusters. They differ only
//! for combining sequences (e.g. `⚠️`, flags), which only nudges where a page or card splits.

/// Characters of visible text per card before the segmenter starts a new one.
pub const DEFAULT_MAX_SEGMENT_CHARACTERS: usize = 8_000;
/// Raw text per card, folded tool output included. Feishu rejects card JSON over 30 KB; this
/// leaves room for Card 2.0 shell markup, escaping, and folded tool panel wrappers.
pub const DEFAULT_MAX_SEGMENT_BYTES: usize = 21_000;
pub const DEFAULT_MAX_PANELS_PER_CARD: usize = 14;

/// One card's worth of terminal text and the capture lines it came from (`SegmentSlice`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SegmentSlice {
    pub text: String,
    pub start_line: usize,
    pub end_line: usize,
}

/// The terminal's visible viewport lines and cursor geometry (`TerminalViewportCursorSnapshot`).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct TerminalViewportCursorSnapshot {
    pub viewport_lines: Vec<String>,
    pub cursor_row: i64,
    pub cursor_column: i64,
    pub cursor_visible: bool,
    pub is_scrolled_to_bottom: bool,
}

use crate::bridge::screen_chrome;
use regex::Regex;
use std::sync::OnceLock;

// MARK: - Swift string helpers

/// Swift `CharacterSet.whitespaces`: tab and the Unicode space separators (Zs).
pub fn is_hws(c: char) -> bool {
    matches!(
        c,
        '\t' | ' ' | '\u{A0}' | '\u{1680}' | '\u{2000}'..='\u{200A}' | '\u{202F}' | '\u{205F}' | '\u{3000}'
    )
}

/// Swift `CharacterSet.newlines`.
pub fn is_nl(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// Swift `trimmingCharacters(in: .whitespaces)` (horizontal whitespace only).
pub fn trim_hws(s: &str) -> &str {
    s.trim_matches(is_hws)
}

/// Swift `trimmingCharacters(in: .whitespacesAndNewlines)`.
pub fn trim_ws_nl(s: &str) -> &str {
    s.trim_matches(|c| is_hws(c) || is_nl(c))
}

fn is_blank(s: &str) -> bool {
    trim_hws(s).is_empty()
}

/// `String(s.dropFirst())`: everything after the first character.
fn drop_first(s: &str) -> &str {
    let mut chars = s.chars();
    chars.next();
    chars.as_str()
}

/// `String(s.dropLast())`.
fn drop_last(s: &str) -> &str {
    let mut chars = s.chars();
    chars.next_back();
    chars.as_str()
}

fn char_count(s: &str) -> usize {
    s.chars().count()
}

/// `FeishuTerminalOutputSegmenter.matchesRegex` for an optional regex.
pub fn matches_regex(text: &str, regex: Option<&Regex>) -> bool {
    regex.is_some_and(|r| r.is_match(text))
}

macro_rules! regex_fn {
    ($(#[$meta:meta])* $vis:vis $name:ident, $pattern:expr) => {
        $(#[$meta])*
        $vis fn $name() -> &'static Regex {
            static RE: OnceLock<Regex> = OnceLock::new();
            RE.get_or_init(|| Regex::new($pattern).expect(concat!("static regex ", stringify!($name))))
        }
    };
}

// MARK: - Regexes

regex_fn!(osc_ansi_regex, r"\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)");
regex_fn!(csi_ansi_regex, r"\x1B(?:\[[0-9;?]*[ -/]*[@-~]|[@-Z\\-_])");
regex_fn!(leading_percent_regex, r"^\d{1,3}%");
regex_fn!(
    /// A promo box's dismiss hint (`esc to dismiss`, `press enter to close`).
    pub dismissable_callout_regex,
    r"(?i)^(?:press\s+|hit\s+)?(?:esc|escape|enter|return|space|q)\s+to\s+(?:dismiss|close|hide|got\s+it)\.?$"
);
regex_fn!(pub numbered_menu_prefix_regex, r"^[0-9]+[\.\)]\s");
regex_fn!(pub thinking_header_regex, r"(?i)^(Thinking|Working|Reasoning|Compacting)\b");
regex_fn!(
    pub codex_tool_bullet_regex,
    r"^(Ran|Running|Edited|Editing|Read|Reading|Wrote|Writing|Updated|Updating|Created|Deleted|Searched|Searching|Explored|Exploring|Executed|Executing|Called|Applying patch)\b"
);
regex_fn!(pub arrow_tool_regex, r"^→\s*(Read|Edit|Write|Bash|Grep|Glob|Shell|Run)\b");
regex_fn!(pub tool_call_parens_regex, r"^[A-Za-z][A-Za-z0-9_:-]*\(");
regex_fn!(
    tool_keyword_regex,
    r"^(Read|Reading|Edit|Editing|MultiEdit|Write|Writing|Update|Updating|Bash|Run|Running|Delete|Move|Search|Searching|Grep|Glob|LS|List|Fetch|WebFetch|WebSearch|Task|Agent|Subagent|Skill|TodoWrite|TodoRead|NotebookEdit|AskUserQuestion)(\s|:|$)"
);
regex_fn!(context_used_left_regex1, r"\bcontext\s+(\d+%?\s*)?(used|left)\b");
regex_fn!(context_used_left_regex2, r"\b\d+%?\s*(tokens\s+)?context\s+(used|left)\b");
regex_fn!(slash_resume_command_regex, r"(?i)^/(?:resume|continue)(?:\s+.*)?$");
regex_fn!(slash_clear_command_regex, r"(?i)^/(?:clear|new|reset)(?:[ \t]+.*)?$");
regex_fn!(pub tree_subline_regex, r"^(?:⎿|└─*|├─*)\s*");
regex_fn!(
    approval_line_regex,
    r"(?i)^(?:needs\s+approval\b|do\s+you\s+want\s+to\s+(?:proceed|make\s+this\s+edit|run|allow|create|continue|apply)|allow\s+.+\?|approve\s+.+\?|would\s+you\s+like\s+to\s+.+\?|press\s+enter\s+to\s+continue|hit\s+enter\b)"
);
regex_fn!(yes_no_prompt_regex, r"(?i)(?:\[(?:y/n|yes/no)\]|\((?:y/n|yes/no)\))\s*$");
regex_fn!(menu_choice_line_regex, r"^\s*(?:[❯>▶*\-]\s*)?[1-9][0-9]*[\.\)]\s+.+$");
regex_fn!(
    menu_choice_approval_option_regex,
    r"(?i)^[1-9][0-9]*[\.\)]\s+(?:yes|no|allow|approve|deny|reject|cancel|always|never|ok|okay|continue|proceed|skip|retry|abort|允许|同意|拒绝|取消|继续|确认|跳过|重试)(?:\b|$|[\s,，。:：(（])"
);
regex_fn!(
    menu_choice_nav_footer_regex,
    r"(?i)(?:esc\s+to\s+(?:cancel|exit|close|dismiss)|(?:enter|return|space)\s+to\s+(?:select|confirm|submit|resume)|↑/↓|up/down|type\s+to\s+(?:search|filter))"
);
regex_fn!(
    menu_choice_picker_header_regex,
    r"(?i)^(?:resume\s+session|select\s+(?:a\s+)?(?:conversation|session)|choose\s+(?:a\s+)?(?:conversation|session)|pick\s+(?:a\s+)?(?:conversation|session))"
);
regex_fn!(cursor_welcome_headline_regex, r"(?i)^Cursor\s+(?:Cloud\s+)?Agent(?:\s+\([^)]+\)|\s+[A-Z0-9._-]{2,16})?$");
regex_fn!(
    cursor_welcome_version_regex,
    r"^v\d{4}\.\d{2}\.\d{2}(?:-[A-Za-z0-9._-]+)?$|^v\d+\.\d+\.\d+(?:-[A-Za-z0-9._-]+)?$"
);
regex_fn!(cursor_welcome_tip_regex, r"(?i)^Tip:\s+\S");
regex_fn!(dismiss_key_hint_regex, r"\besc\s+(?:go\s+back|close|cancel|dismiss|exit)\b");
regex_fn!(cursor_task_count_regex, r"^\d+\s+tasks?$");
// `AgentInteractiveQuestionParser` / `CursorAskQuestionParser` (AgentInteractiveQuestion.swift,
// CursorAskQuestion.swift).
regex_fn!(
    codex_question_header_regex,
    r"(?i)^Question\s+([1-9][0-9]*)/([1-9][0-9]*)(?:\s*\((.+)\))?\s*:?\s*(.*)$"
);
regex_fn!(cursor_question_of_regex, r"(?i)^Question\s+([1-9][0-9]*)\s+of\s+([1-9][0-9]*)$");
regex_fn!(cursor_checkbox_option_regex, r"^(?:(›|>|❯)\s*)?\[(x|X| )\]\s*(.*)$");

/// Generic composer placeholders; each agent's own are in its screen chrome.
fn empty_prompt_placeholder_regexes() -> &'static [Regex] {
    static RE: OnceLock<Vec<Regex>> = OnceLock::new();
    RE.get_or_init(|| {
        [
            r"^ask\s+anything[.…]*$",
            r"^(type|enter|send|write)\s+(a\s+|your\s+)?(message|prompt|instruction|command|follow-?up)\b.*$",
            r"^press\s+enter\s+to\b.*$",
        ]
        .iter()
        .map(|p| Regex::new(p).expect("static regex"))
        .collect()
    })
}

/// Every CLI name that launches a coding agent from a shell (`CodingAgent.allShellLaunchTokens`:
/// each agent's `shellLaunchTokens` in CodingAgentAdapters.swift, longest first).
pub const ALL_SHELL_LAUNCH_TOKENS: &[&str] = &[
    "cursor-agent",
    "antigravity",
    "trae-agent",
    "trae-cli",
    "claude",
    "codex",
    "traex",
    "trae",
    "agy",
];

fn shell_agent_launch_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        let tokens = ALL_SHELL_LAUNCH_TOKENS.iter().map(|t| regex::escape(t)).collect::<Vec<_>>().join("|");
        let pattern = format!(
            "{}{}{}",
            r#"^(?:.*[✔✓✗✘%$#➜❯λ]\s+|[❯$%]\s+)?(?:cd\s+(?:'[^']*'|"[^"]*"|\S+)\s*&&\s*)?(?:env\s+(?:-\S+\s+)*)?(?:[A-Za-z_][A-Za-z0-9_]*=(?:'[^']*'|"[^"]*"|\S+)\s+)*(?:npx\s+|bunx\s+)?(?:[\w./~-]+/)?(?:"#,
            tokens,
            r#")(?:\s+(?:-[A-Za-z0-9-]+|--[A-Za-z0-9-]+(?:=(?:'[^']*'|"[^"]*"|\S+))?|'(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*"|[~./][\w./-]*|[A-Za-z0-9_./:-]+))*\s*$"#
        );
        Regex::new(&pattern).expect("shell agent launch regex")
    })
}

regex_fn!(
    /// Cursor's short `agent` alias needs a shell prompt marker, a path, `cd … &&` or a flag.
    shell_cursor_agent_alias_launch_regex,
    r#"^(?:(?:.*[✔✓✗✘%$#➜❯λ]\s+|[❯$%]\s+)(?:cd\s+(?:'[^']*'|"[^"]*"|\S+)\s*&&\s*)?(?:env\s+(?:-\S+\s+)*)?(?:[A-Za-z_][A-Za-z0-9_]*=(?:'[^']*'|"[^"]*"|\S+)\s+)*(?:[\w./~-]+/)?agent|(?:cd\s+(?:'[^']*'|"[^"]*"|\S+)\s*&&\s*|[\w./~-]+/)agent|agent\s+(?:--[A-Za-z0-9-]+|-[A-Za-z]))(?:\s+(?:-[A-Za-z0-9-]+|--[A-Za-z0-9-]+(?:=(?:'[^']*'|"[^"]*"|\S+))?|'(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*"|[~./][\w./-]*|[A-Za-z0-9_./:-]+))*\s*$"#
);

/// Every agent's startup banner headline (`AgentScreenChrome.startupBanners`).
pub fn startup_banner_headline_regex() -> Option<&'static Regex> {
    screen_chrome::shared().startup_banner.as_ref()
}

/// Whether `lowered` is an idle composer's placeholder text.
pub fn is_composer_placeholder(lowered: &str) -> bool {
    empty_prompt_placeholder_regexes().iter().any(|r| r.is_match(lowered))
        || screen_chrome::shared().is_composer_placeholder(lowered)
}

fn is_invisible_status_scalar(c: char) -> bool {
    matches!(c, '\u{200B}' | '\u{200C}' | '\u{200D}' | '\u{FEFF}' | '\u{2060}' | '\u{FE0E}' | '\u{FE0F}')
}

// MARK: - Prompts and menus

/// A row that starts with any Unicode Braille pattern (U+2800–U+28FF: 6-dot `⠋⠙⠹`, 8-dot `⣾⣽⣻⢿`,
/// Cursor's 2-cell spinner frames) followed by whitespace, or the bare glyph.
pub fn is_braille_spinner_status_line(trimmed: &str) -> bool {
    let filtered: String = trimmed.chars().filter(|c| !is_invisible_status_scalar(*c)).collect();
    if fugue_agents::screen::cursor::is_spinner_status_line(&filtered) {
        return true;
    }
    let mut chars = filtered.chars();
    let Some(first) = chars.next() else { return false };
    if !('\u{2800}'..='\u{28FF}').contains(&first) {
        return false;
    }
    match chars.next() {
        None => true,
        Some(second) => is_hws(second),
    }
}

pub fn is_interactive_approval_header(trimmed: &str) -> bool {
    let inner = extract_boxed_callout_inner(trimmed).unwrap_or_else(|| trimmed.to_string());
    approval_line_regex().is_match(&inner) || yes_no_prompt_regex().is_match(&inner)
}

/// `CursorAskQuestionParser.stripBoxBorders`.
fn strip_question_box_borders(line: &str) -> &str {
    let mut s = trim_hws(line);
    while s.starts_with(['│', '┃', '║']) {
        s = trim_hws(drop_first(s));
    }
    while s.ends_with(['│', '┃', '║']) {
        s = trim_hws(drop_last(s));
    }
    s
}

/// `AgentInteractiveQuestionParser.isAgentQuestionLine`: a row of any agent's live Q&A picker.
fn is_agent_question_line(trimmed: &str) -> bool {
    // `CursorAskQuestionParser.isCursorQuestionLine`
    let inner = strip_question_box_borders(trimmed);
    let lower_inner = inner.to_lowercase();
    if lower_inner.contains("answer questions (enter to select/next") {
        return true;
    }
    if lower_inner.contains("↑/↓ option") && (lower_inner.contains("space select") || lower_inner.contains("enter next/submit")) {
        return true;
    }
    if cursor_question_of_regex().is_match(inner) || cursor_checkbox_option_regex().is_match(inner) {
        return true;
    }
    let lower = trimmed.to_lowercase();
    if lower.contains("esc to cancel") && (lower.contains("enter to select") || lower.contains("space to toggle")) {
        return true;
    }
    if lower.contains("type something.") || lower.contains("type something else") || lower.contains("chat about this") {
        return true;
    }
    if lower.contains("none of the above") || lower.contains("optionally, add details in notes") {
        return true;
    }
    if lower.contains("以上都不是") || lower.contains("submit with unanswered") {
        return true;
    }
    codex_question_header_regex().is_match(trimmed)
}

pub fn is_interactive_prompt_line(trimmed: &str) -> bool {
    if is_interactive_approval_header(trimmed) || is_agent_question_line(trimmed) {
        return true;
    }
    let inner = extract_boxed_callout_inner(trimmed).unwrap_or_else(|| trimmed.to_string());
    menu_choice_line_regex().is_match(&inner)
        && (inner.contains("(esc)") || inner.contains("(enter)") || inner.starts_with("❯ "))
}

/// Context-aware interactive prompt check: user prompts that start with a list number
/// (`> 1. Fix A and 2. Fix B`) are not numbered TUI menus, real approval/resume choices are.
pub fn is_interactive_prompt_line_at(lines: &[String], index: usize) -> bool {
    let Some(line) = lines.get(index) else { return false };
    let trimmed = trim_hws(line);
    if is_interactive_approval_header(trimmed) || is_agent_question_line(trimmed) {
        return true;
    }
    is_numbered_menu_choice(lines, index)
}

/// Whether `lines[index]` is a numbered TUI menu option (approval menu or session resume picker)
/// rather than a user prompt beginning with `1. ` or a Markdown numbered list in a reply.
pub fn is_numbered_menu_choice(lines: &[String], index: usize) -> bool {
    let Some(raw) = lines.get(index) else { return false };
    let trimmed = trim_hws(raw);
    let inner = extract_boxed_callout_inner(trimmed).unwrap_or_else(|| trimmed.to_string());
    let has_heavy_cursor = inner.starts_with("❯ ") || inner.starts_with("▶ ");
    let rest = if has_heavy_cursor || inner.starts_with("> ") || inner.starts_with("› ") {
        trim_hws(drop_first(&inner)).to_string()
    } else {
        inner.clone()
    };
    if !numbered_menu_prefix_regex().is_match(&rest) {
        return false;
    }

    // 1. Explicit keycap hint on the choice itself (`2. No (esc)`, `1. Yes (enter)`).
    let lower_rest = rest.to_lowercase();
    if lower_rest.contains("(esc)") || lower_rest.contains("(enter)") {
        return true;
    }
    // 2. Heavy selection cursor with an approval verb (`❯ 1. Yes`).
    if has_heavy_cursor && menu_choice_approval_option_regex().is_match(&rest) {
        return true;
    }

    // 3. Nearby preceding lines: walk past sibling choices to a header or a cursor-carrying sibling.
    let mut scanned_above_siblings = 0;
    let mut contiguous_prev_choices = true;
    let mut saw_prev_sibling_choice = false;
    let mut saw_sibling_heavy_cursor = false;
    let mut probe = index as isize - 1;
    let mut steps = 0;
    while probe >= 0 && steps < 12 && scanned_above_siblings < 3 {
        let p_trimmed = trim_hws(&lines[probe as usize]);
        probe -= 1;
        if p_trimmed.is_empty() || is_horizontal_border_line(p_trimmed) {
            continue;
        }
        steps += 1;
        let p_inner = extract_boxed_callout_inner(p_trimmed).unwrap_or_else(|| p_trimmed.to_string());
        if is_interactive_approval_header(&p_inner) || menu_choice_picker_header_regex().is_match(&p_inner) {
            return true;
        }
        if contiguous_prev_choices && menu_choice_line_regex().is_match(&p_inner) {
            saw_prev_sibling_choice = true;
            if p_inner.starts_with("❯ ") || p_inner.starts_with("▶ ") {
                saw_sibling_heavy_cursor = true;
            }
            let p_lower = p_inner.to_lowercase();
            if p_lower.contains("(esc)") || p_lower.contains("(enter)") {
                return true;
            }
        } else {
            contiguous_prev_choices = false;
            scanned_above_siblings += 1;
        }
    }
    if saw_sibling_heavy_cursor {
        return true;
    }

    // 4. Nearby following lines: a navigation footer, a keycap hint, or a cursor-carrying sibling.
    let mut scanned_below_siblings = 0;
    let mut contiguous_next_choices = true;
    let mut saw_next_sibling_choice = false;
    let mut probe = index + 1;
    let mut steps = 0;
    while probe < lines.len() && steps < 12 && scanned_below_siblings < 4 {
        let n_trimmed = trim_hws(&lines[probe]);
        probe += 1;
        if n_trimmed.is_empty() || is_horizontal_border_line(n_trimmed) {
            continue;
        }
        steps += 1;
        let n_inner = extract_boxed_callout_inner(n_trimmed).unwrap_or_else(|| n_trimmed.to_string());
        let n_lower = n_inner.to_lowercase();
        if n_lower.contains("(esc)") || n_lower.contains("(enter)") {
            return true;
        }
        if contiguous_next_choices && menu_choice_line_regex().is_match(&n_inner) {
            saw_next_sibling_choice = true;
            if n_inner.starts_with("❯ ") || n_inner.starts_with("▶ ") {
                saw_sibling_heavy_cursor = true;
            }
        } else {
            contiguous_next_choices = false;
            scanned_below_siblings += 1;
            if menu_choice_nav_footer_regex().is_match(&n_inner) {
                return true;
            }
        }
    }

    saw_sibling_heavy_cursor || (has_heavy_cursor && (saw_prev_sibling_choice || saw_next_sibling_choice))
}

// MARK: - ANSI, private-use glyphs, mascots

fn normalize_line_endings(raw: &str) -> String {
    if !raw.contains('\r') {
        return raw.to_string();
    }
    raw.replace("\r\n", "\n").replace('\r', "\n")
}

/// Strips ANSI CSI/OSC escape sequences.
pub fn strip_ansi(raw: &str) -> String {
    if !raw.contains('\x1B') {
        return raw.to_string();
    }
    let current = osc_ansi_regex().replace_all(raw, "").into_owned();
    if !current.contains('\x1B') {
        return current;
    }
    csi_ansi_regex().replace_all(&current, "").into_owned()
}

fn is_private_use_scalar(c: char) -> bool {
    let v = c as u32;
    (0xE000..=0xF8FF).contains(&v) || (0xF0000..=0xFFFFD).contains(&v) || (0x100000..=0x10FFFD).contains(&v)
}

fn is_block_art_scalar(c: char) -> bool {
    ('\u{2580}'..='\u{259F}').contains(&c)
}

/// Strips Private Use Area scalars (Nerd Font / Powerline icons) that render as boxes in Feishu.
pub fn strip_private_use_glyphs(raw: &str) -> String {
    if !raw.chars().any(is_private_use_scalar) {
        return raw.to_string();
    }
    let started_with_space = raw.starts_with(' ') || raw.starts_with('\t');
    let mut scalars: Vec<char> = Vec::with_capacity(raw.len());
    let mut removed_adjacent = false;
    for c in raw.chars() {
        if is_private_use_scalar(c) {
            removed_adjacent = true;
            continue;
        }
        if removed_adjacent && ('\u{FE00}'..='\u{FE0F}').contains(&c) {
            continue;
        }
        if c == ' ' && removed_adjacent && scalars.last() == Some(&' ') {
            continue;
        }
        scalars.push(c);
        if c != ' ' {
            removed_adjacent = false;
        }
    }
    let result: String = scalars.into_iter().collect();
    if started_with_space {
        result
    } else {
        result.trim_start_matches(' ').to_string()
    }
}

/// Strips 2-column TUI pixel-art mascots (`▄▀▀▄ … Antigravity CLI`, `▐▛███▜▌ Claude Code`).
/// None when the whole line was block art or a lone `~` mascot-leg echo.
pub fn strip_block_art_mascot_line(line: &str) -> Option<String> {
    if !line.chars().any(is_block_art_scalar) {
        return Some(line.to_string());
    }
    let mut saw_block_art = false;
    let mut trailing_spaces_after_art = 0;
    let mut rest_start = line.len();
    for (i, ch) in line.char_indices() {
        if ch == ' ' || ch == '\t' {
            if saw_block_art {
                trailing_spaces_after_art += if ch == '\t' { 4 } else { 1 };
            }
        } else if is_block_art_scalar(ch) {
            saw_block_art = true;
            trailing_spaces_after_art = 0;
        } else {
            rest_start = i;
            break;
        }
    }
    if !saw_block_art {
        return Some(line.to_string());
    }
    let remainder = trim_hws(&line[rest_start..]);
    if remainder.is_empty() {
        return None;
    }
    // Keep genuine progress bars such as `████████░░ 80%` intact.
    if leading_percent_regex().is_match(remainder) || trailing_spaces_after_art < 2 {
        return Some(line.to_string());
    }
    if remainder == "~" {
        return None;
    }
    Some(remainder.to_string())
}

fn right_trim_horizontal_whitespace(line: &str) -> &str {
    line.trim_end_matches([' ', '\t'])
}

/// ANSI, private-use glyphs and mascots removed, trailing blanks right-trimmed, runs of blank
/// lines collapsed: `(cleaned, non_empty_lines)`.
pub fn preprocess_normalized_lines(raw_capture: &str) -> (Vec<String>, Vec<String>) {
    let normalized = normalize_line_endings(&strip_ansi(raw_capture));
    let mut cleaned: Vec<String> = Vec::new();
    let mut non_empty: Vec<String> = Vec::new();
    let mut previous_blank = false;
    for raw_line in normalized.split('\n') {
        let de_pua = strip_private_use_glyphs(raw_line);
        let Some(mascot_cleaned) = strip_block_art_mascot_line(&de_pua) else { continue };
        let right_trimmed = right_trim_horizontal_whitespace(&mascot_cleaned);
        if is_blank(right_trimmed) {
            if !previous_blank && !cleaned.is_empty() {
                cleaned.push(String::new());
                previous_blank = true;
            }
        } else {
            cleaned.push(right_trimmed.to_string());
            non_empty.push(right_trimmed.to_string());
            previous_blank = false;
        }
    }
    (cleaned, non_empty)
}

/// The capture's non-empty lines with bottom status and prompt chrome kept, for activity detection.
pub fn raw_activity_lines(raw_capture: &str) -> Vec<String> {
    preprocess_normalized_lines(raw_capture).1
}

/// A capture as card lines: pre-agent shell history, welcome blocks, promo boxes, full-screen
/// panels, the bottom composer and footer chrome removed.
pub fn clean_terminal_lines(raw_capture: &str, viewport: Option<&TerminalViewportCursorSnapshot>) -> Vec<String> {
    extract_clean_and_activity_tail_lines(raw_capture, viewport, 0).1
}

/// `(raw_activity_lines, clean_lines)` in one pass: the last `max_activity_lines` non-empty lines
/// and the cleaned lines.
pub fn extract_clean_and_activity_tail_lines(
    raw_capture: &str,
    viewport: Option<&TerminalViewportCursorSnapshot>,
    max_activity_lines: usize,
) -> (Vec<String>, Vec<String>) {
    let (mut cleaned, non_empty) = preprocess_normalized_lines(raw_capture);
    let activity_tail = if max_activity_lines > 0 {
        non_empty[non_empty.len().saturating_sub(max_activity_lines)..].to_vec()
    } else {
        Vec::new()
    };
    trim_leading_and_trailing_blanks(&mut cleaned);
    strip_leading_shell_launch_lines(&mut cleaned);
    strip_cursor_startup_welcome_block(&mut cleaned);
    strip_dismissable_callout_blocks(&mut cleaned);
    strip_full_screen_composer_panel(&mut cleaned, viewport);
    strip_bottom_composer_by_cursor_geometry(&mut cleaned, viewport);
    strip_bottom_idle_chrome(&mut cleaned);
    // Codex/TRAE's working line sits above the composer and ticks every second; never content.
    cleaned.retain(|l| !is_codex_working_line(l));
    collapse_consecutive_blanks(&mut cleaned);
    (activity_tail, cleaned)
}

fn trim_leading_and_trailing_blanks(lines: &mut Vec<String>) {
    let start = lines.iter().position(|l| !is_blank(l)).unwrap_or(lines.len());
    lines.drain(..start);
    while lines.last().is_some_and(|l| is_blank(l)) {
        lines.pop();
    }
}

fn collapse_consecutive_blanks(lines: &mut Vec<String>) {
    trim_leading_and_trailing_blanks(lines);
    if lines.len() <= 1 {
        return;
    }
    let mut compact = Vec::with_capacity(lines.len());
    let mut prev_blank = false;
    for line in lines.drain(..) {
        if is_blank(&line) {
            if !prev_blank {
                compact.push(String::new());
                prev_blank = true;
            }
        } else {
            compact.push(line);
            prev_blank = false;
        }
    }
    *lines = compact;
}

// MARK: - Pre-agent shell history and Cursor welcome

/// Leading lines of pre-agent shell history (`cd`, `ls`, prompts, and the `agy`/`claude`/`codex`
/// launch line itself) before the agent TUI starts.
pub fn pre_agent_shell_prefix_count(lines: &[String]) -> usize {
    let mut in_code_fence = false;
    let mut seen_tui_conversation = false;
    let mut last_launch_cut = 0;
    let mut last_banner_start: Option<usize> = None;

    for (idx, line) in lines.iter().enumerate() {
        let trimmed = trim_hws(line);
        if trimmed.is_empty() {
            continue;
        }
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            in_code_fence = !in_code_fence;
            continue;
        }
        if in_code_fence {
            continue;
        }

        if is_shell_agent_launch_command(line) {
            let accept_launch = if trimmed.starts_with("❯ ") {
                let prev_trimmed = if idx > 0 { trim_hws(&lines[idx - 1]) } else { "" };
                let has_two_line_prompt_header =
                    idx > 0 && !prev_trimmed.is_empty() && !is_horizontal_border_line(prev_trimmed);
                idx == 0 || has_two_line_prompt_header || (!seen_tui_conversation && last_banner_start.is_none())
            } else {
                true
            };
            if accept_launch {
                last_launch_cut = idx + 1;
                last_banner_start = None;
                seen_tui_conversation = false;
                continue;
            }
        }

        if !seen_tui_conversation && matches_regex(trimmed, startup_banner_headline_regex()) {
            if last_banner_start.is_none() {
                last_banner_start = Some(idx);
            }
            continue;
        }

        if !line.starts_with(' ')
            && !line.starts_with('\t')
            && (line.starts_with("> ") || line.starts_with("❯ ") || line.starts_with("› "))
        {
            let rest = trim_hws(drop_first(line));
            if !rest.is_empty() && !is_numbered_menu_choice(lines, idx) {
                seen_tui_conversation = true;
            }
        } else if line.starts_with('⏺') || line.starts_with('●') {
            seen_tui_conversation = true;
        }
    }

    let mut cut = last_launch_cut.max(last_banner_start.unwrap_or(0));
    if cut > 0 {
        while cut < lines.len() && is_blank(&lines[cut]) {
            cut += 1;
        }
    }
    cut
}

fn strip_leading_shell_launch_lines(lines: &mut Vec<String>) {
    let cut = pre_agent_shell_prefix_count(lines);
    if cut == 0 {
        return;
    }
    lines.drain(..cut.min(lines.len()));
    trim_leading_and_trailing_blanks(lines);
}

/// Whether `line` launches a coding agent from a shell prompt (`~/repo ✔ claude --model sonnet`).
pub fn is_shell_agent_launch_command(line: &str) -> bool {
    let trimmed = trim_hws(line);
    if trimmed.is_empty() || char_count(trimmed) > 320 {
        return false;
    }
    // Never treat TUI user prompts (`> ...`, `› ...`) as shell launch lines.
    if trimmed.starts_with("> ") || trimmed.starts_with("› ") {
        return false;
    }
    let has_launch_token = ALL_SHELL_LAUNCH_TOKENS.iter().any(|t| trimmed.contains(t));
    let has_cursor_agent_alias = trimmed.contains("agent");
    if !has_launch_token && !has_cursor_agent_alias {
        return false;
    }
    if has_launch_token && shell_agent_launch_regex().is_match(trimmed) {
        return true;
    }
    has_cursor_agent_alias && shell_cursor_agent_alias_launch_regex().is_match(trimmed)
}

fn unwrap_header_line(raw: &str) -> &str {
    let mut s = trim_hws(raw);
    while s.starts_with(['│', '┃']) {
        s = trim_hws(drop_first(s));
    }
    s
}

fn is_cursor_splash_art(text: &str) -> bool {
    !text.is_empty() && text.chars().filter(|c| is_block_art_scalar(*c)).count() >= 8
}

fn is_cursor_welcome_meta(text: &str) -> bool {
    if cursor_welcome_version_regex().is_match(text) || cursor_welcome_tip_regex().is_match(text) || is_cursor_splash_art(text) {
        return true;
    }
    let lower = text.to_lowercase();
    lower == "persistent session active"
        || lower == "this chat keeps running if your terminal or ssh connection closes."
        || lower.starts_with("detach: /detach")
}

/// Exclusive end of a Cursor CLI welcome block starting at `from` (`Cursor Agent`, version,
/// `Tip: …`, persistent-session notice, splash art), or None. With `require_metadata` (redraw
/// duplicates mid-scrollback) a version or persistent-session row must follow the headline.
pub fn cursor_startup_welcome_block_end(lines: &[String], from: usize, require_metadata: bool) -> Option<usize> {
    let count = lines.len();
    let mut idx = from;
    while idx < count && is_blank(&lines[idx]) {
        idx += 1;
    }
    if idx >= count {
        return None;
    }

    let mut cursor = idx;
    let mut saw_headline = false;
    if unwrap_header_line(&lines[cursor]).starts_with("DEBUG MODE") {
        let mut next = cursor + 1;
        while next < count && is_blank(&lines[next]) {
            next += 1;
        }
        if next < count && cursor_welcome_headline_regex().is_match(unwrap_header_line(&lines[next])) {
            cursor = next;
        }
    }

    while cursor < count && is_cursor_splash_art(unwrap_header_line(&lines[cursor])) {
        saw_headline = true;
        cursor += 1;
    }
    if cursor < count && cursor_welcome_headline_regex().is_match(unwrap_header_line(&lines[cursor])) {
        saw_headline = true;
        cursor += 1;
    }
    if !saw_headline {
        return None;
    }

    let mut meta_rows = 0;
    let mut saw_version_or_session_meta = false;
    let mut last_consumed = cursor;
    while cursor < count && meta_rows < 6 {
        let unwrapped = unwrap_header_line(&lines[cursor]);
        if unwrapped.is_empty() {
            cursor += 1;
            continue;
        }
        if !is_cursor_welcome_meta(unwrapped) {
            break;
        }
        if cursor_welcome_version_regex().is_match(unwrapped) || unwrapped.to_lowercase() == "persistent session active" {
            saw_version_or_session_meta = true;
        }
        meta_rows += 1;
        cursor += 1;
        last_consumed = cursor;
    }

    if require_metadata && !saw_version_or_session_meta {
        return None;
    }
    while last_consumed < count && is_blank(&lines[last_consumed]) {
        last_consumed += 1;
    }
    Some(last_consumed)
}

/// Lines of a Cursor welcome block at `starting_at` (0 when there is none).
pub fn cursor_startup_welcome_prefix_count(lines: &[String], starting_at: usize) -> usize {
    cursor_startup_welcome_block_end(lines, starting_at, false).map_or(0, |end| end - starting_at)
}

fn strip_cursor_startup_welcome_block(lines: &mut Vec<String>) {
    let cut = cursor_startup_welcome_prefix_count(lines, 0);
    if cut > 0 {
        lines.drain(..cut.min(lines.len()));
    }
    let mut idx = 0;
    let mut in_code_fence = false;
    while idx < lines.len() {
        let trimmed = trim_hws(&lines[idx]);
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            in_code_fence = !in_code_fence;
            idx += 1;
            continue;
        }
        if !in_code_fence && !trimmed.is_empty() {
            if let Some(end) = cursor_startup_welcome_block_end(lines, idx, true) {
                lines.drain(idx..end);
                continue;
            }
        }
        idx += 1;
    }
    trim_leading_and_trailing_blanks(lines);
}

/// Exclusive end when `lines[from]` opens Cursor CLI's queued follow-ups box (`┌─ follow-ups ─┐`).
pub fn cursor_follow_up_box_end(lines: &[String], from: usize) -> Option<usize> {
    let header = trim_hws(lines.get(from)?);
    if !((header.starts_with("┌─ follow-ups ") && header.ends_with('┐'))
        || (header.starts_with("╭─ follow-ups ") && header.ends_with('╮')))
    {
        return None;
    }
    let limit = lines.len().min(from + 16);
    let mut end = from + 1;
    while end < limit {
        let trimmed = trim_hws(&lines[end]);
        if is_horizontal_border_line(trimmed) && (trimmed.starts_with('└') || trimmed.starts_with('╰')) {
            return Some(end + 1);
        }
        extract_boxed_callout_inner(trimmed)?;
        end += 1;
    }
    None
}

/// Strips dismissable promo boxes (`┃ Introducing … ┃ esc to dismiss`) and Cursor's follow-ups box,
/// keeping interactive confirmation prompts.
fn strip_dismissable_callout_blocks(lines: &mut Vec<String>) {
    let mut idx = 0;
    while idx < lines.len() {
        if let Some(follow_up_end) = cursor_follow_up_box_end(lines, idx) {
            lines.drain(idx..follow_up_end);
            continue;
        }
        let Some(first_inner) = extract_boxed_callout_inner(&lines[idx]) else {
            idx += 1;
            continue;
        };
        let mut end = idx + 1;
        let mut inners = vec![first_inner];
        while end < lines.len() && (end - idx) < 8 {
            let Some(next_inner) = extract_boxed_callout_inner(&lines[end]) else { break };
            inners.push(next_inner);
            end += 1;
        }
        if inners.iter().any(|inner| dismissable_callout_regex().is_match(inner)) {
            let mut remove_start = idx;
            let mut remove_end = end;
            if remove_start > 0 && is_horizontal_border_line(&lines[remove_start - 1]) {
                remove_start -= 1;
            }
            if remove_end < lines.len() && is_horizontal_border_line(&lines[remove_end]) {
                remove_end += 1;
            }
            lines.drain(remove_start..remove_end);
            idx = remove_start;
        } else {
            idx = end;
        }
    }
}

/// The text inside a `│ … │` / `┃ …` boxed row, or None when the row is not boxed.
pub fn extract_boxed_callout_inner(line: &str) -> Option<String> {
    let trimmed = trim_hws(line);
    if !trimmed.starts_with(['│', '┃']) {
        return None;
    }
    let mut inner = trim_hws(drop_first(trimmed));
    if inner.ends_with(['│', '┃']) {
        inner = trim_hws(drop_last(inner));
    }
    Some(inner.to_string())
}

// MARK: - Bottom composer

/// Agent-agnostic bottom composer slicer: when the live cursor sits in a bottom prompt composer
/// (`>`, `❯`, `›`: on placeholder ghost text or an unsubmitted draft), the start of what to hide
/// from that composer down.
pub fn bottom_composer_cursor_cut_start(
    lines: &[String],
    viewport: Option<&TerminalViewportCursorSnapshot>,
) -> Option<usize> {
    let snapshot = viewport?;
    if lines.is_empty()
        || !snapshot.is_scrolled_to_bottom
        || snapshot.cursor_row < 0
        || snapshot.cursor_row as usize >= snapshot.viewport_lines.len()
    {
        return None;
    }
    let cursor_row = snapshot.cursor_row as usize;
    let last_non_empty_row = snapshot.viewport_lines.iter().rposition(|l| !is_blank(l))?;
    if cursor_row > last_non_empty_row || last_non_empty_row - cursor_row > 8 {
        return None;
    }

    let cursor_line = right_trim_horizontal_whitespace(&strip_ansi(&snapshot.viewport_lines[cursor_row])).to_string();
    let search_floor = lines.len().saturating_sub(12);
    let match_idx = (search_floor..lines.len()).rev().find(|&i| lines[i] == cursor_line)?;

    let prompt_line_idx = match parse_prompt_composer_line(&cursor_line) {
        Some(parsed) if snapshot.cursor_visible && snapshot.cursor_column >= parsed.glyph_col as i64 => match_idx,
        _ if snapshot.cursor_visible => find_enclosing_bottom_draft_prompt_start(
            lines,
            match_idx,
            &snapshot.viewport_lines,
            cursor_row,
            last_non_empty_row,
        )?,
        _ => return None,
    };

    let mut cut_start = prompt_line_idx;
    let mut probe = prompt_line_idx as isize - 1;
    while probe >= 0 && is_blank(&lines[probe as usize]) {
        probe -= 1;
    }
    if probe >= 0 && is_horizontal_border_line(&lines[probe as usize]) {
        cut_start = probe as usize;
    }
    Some(cut_start)
}

/// A slash-command panel that takes the whole viewport (agy's `/changelog`, `/diff`) leaves no
/// composer to anchor on: when the viewport holds only such a panel (ending in key-hint rows that
/// offer `esc`, no composer, no approval question), its lines leave the end of the capture.
fn strip_full_screen_composer_panel(lines: &mut Vec<String>, viewport: Option<&TerminalViewportCursorSnapshot>) {
    let Some(snapshot) = viewport else { return };
    if !snapshot.is_scrolled_to_bottom {
        return;
    }
    let chrome = screen_chrome::shared();
    let viewport: Vec<String> = snapshot
        .viewport_lines
        .iter()
        .map(|l| right_trim_horizontal_whitespace(&strip_private_use_glyphs(l)).to_string())
        .collect();
    let Some(last) = viewport.iter().rposition(|l| !is_blank(l)) else { return };
    let mut tail = last as isize;
    let mut footer_rows = 0;
    while tail >= 0
        && footer_rows < 2
        && is_bottom_footer_hint_line(&viewport[tail as usize])
        && !chrome.is_composer_picker_hint(trim_hws(&viewport[tail as usize]))
    {
        footer_rows += 1;
        tail -= 1;
        while tail >= 0 && is_blank(&viewport[tail as usize]) {
            tail -= 1;
        }
    }
    let mut hint_top = tail;
    while hint_top >= 0 && chrome.is_composer_picker_hint(trim_hws(&viewport[hint_top as usize])) {
        hint_top -= 1;
    }
    if tail < 0 || hint_top >= tail {
        return;
    }
    let tail = tail as usize;
    let hint_rows = &viewport[(hint_top + 1) as usize..=tail];
    if !hint_rows.iter().any(|r| dismiss_key_hint_regex().is_match(&r.to_lowercase()))
        || composer_picker_cut_start(&viewport, tail).is_some()
        || viewport.iter().any(|l| parse_prompt_composer_line(l).is_some() || is_empty_prompt_box_line(l))
        || viewport.iter().any(|l| is_interactive_prompt_line(trim_hws(l)))
    {
        return;
    }
    let Some(panel_top) = viewport.iter().position(|l| !is_blank(l)) else { return };
    // The capture ends with the viewport: find the panel's first row among its last rows.
    let first_row = &viewport[panel_top];
    let floor = lines.len().saturating_sub(viewport.len() + 2);
    let Some(cut) = (floor..lines.len()).rev().find(|&i| &lines[i] == first_row) else { return };
    lines.truncate(cut);
    trim_leading_and_trailing_blanks(lines);
}

fn strip_bottom_composer_by_cursor_geometry(lines: &mut Vec<String>, viewport: Option<&TerminalViewportCursorSnapshot>) {
    let Some(cut_start) = bottom_composer_cursor_cut_start(lines, viewport) else { return };
    lines.truncate(cut_start);
    while lines.last().is_some_and(|l| is_blank(l)) {
        lines.pop();
    }
}

struct ParsedPromptComposerLine {
    glyph_col: usize,
}

fn parse_prompt_composer_line(line: &str) -> Option<ParsedPromptComposerLine> {
    let chrome = screen_chrome::shared();
    let chars: Vec<char> = line.chars().collect();
    let mut col = 0;
    let mut idx = 0;
    while idx < chars.len() && chars[idx] == ' ' {
        col += 1;
        idx += 1;
    }
    if idx < chars.len() && matches!(chars[idx], '│' | '┃' | '|') {
        col += 1;
        idx += 1;
        while idx < chars.len() && chars[idx] == ' ' {
            col += 1;
            idx += 1;
        }
    }
    let glyph = *chars.get(idx)?;
    if !(matches!(glyph, '>' | '❯' | '›') || chrome.composer_glyphs.contains(&glyph)) {
        return None;
    }
    let glyph_col = col;
    idx += 1;

    let after_glyph: String = chars[idx..].iter().collect();
    let mut tail = trim_hws(&after_glyph).to_string();
    for border in ['│', '┃', '|'] {
        if tail.ends_with(border) {
            tail = trim_hws(drop_last(&tail)).to_string();
        }
    }
    let stripped_trailing_hint = chrome.stripping_trailing_hint(&tail);
    let had_trailing_hint = stripped_trailing_hint != tail;
    tail = stripped_trailing_hint;
    if tail.is_empty() {
        return Some(ParsedPromptComposerLine { glyph_col });
    }

    // Text after the glyph needs a separating space (excludes `>_ OpenAI Codex`).
    if chars.get(idx) != Some(&' ') {
        return None;
    }
    // Arrow tool rows (`→ Read foo.swift`) are no composer unless Cursor's trailing hint
    // (`ctrl+c to stop`) is on the same row.
    if glyph == '→' && !had_trailing_hint && arrow_tool_regex().is_match(trim_hws(line)) {
        return None;
    }
    // Numbered approval menus (`❯ 1. Yes`) and Y/N prompts are no draft.
    if numbered_menu_prefix_regex().is_match(&tail) || is_interactive_prompt_line(&tail) {
        return None;
    }
    Some(ParsedPromptComposerLine { glyph_col })
}

fn is_draft_continuation_line(line: &str) -> bool {
    let mut trimmed = trim_hws(line);
    for border in ['│', '┃', '|'] {
        if trimmed.starts_with(border) {
            trimmed = trim_hws(drop_first(trimmed));
        }
        if trimmed.ends_with(border) {
            trimmed = trim_hws(drop_last(trimmed));
        }
    }
    if trimmed.is_empty()
        || is_horizontal_border_line(line)
        || is_bottom_footer_hint_line(trimmed)
        || numbered_menu_prefix_regex().is_match(trimmed)
        || is_interactive_prompt_line(trimmed)
    {
        return false;
    }
    !["⏺", "●", "• ", "⎿", "└", "├", "```", "~~~", "# ", ">", "❯", "›", "→"]
        .iter()
        .any(|p| trimmed.starts_with(p))
}

fn find_enclosing_bottom_draft_prompt_start(
    lines: &[String],
    cursor_match_idx: usize,
    viewport_lines: &[String],
    cursor_row: usize,
    last_non_empty_row: usize,
) -> Option<usize> {
    if !is_draft_continuation_line(&lines[cursor_match_idx]) {
        return None;
    }
    // Everything below the cursor row must be continuation, border or footer chrome.
    let mut saw_bottom_border = false;
    for row_text in &viewport_lines[cursor_row + 1..=last_non_empty_row] {
        let stripped = strip_ansi(row_text);
        let trimmed = trim_hws(right_trim_horizontal_whitespace(&stripped));
        if trimmed.is_empty() {
            continue;
        }
        if is_horizontal_border_line(trimmed) {
            saw_bottom_border = true;
            continue;
        }
        if is_bottom_footer_hint_line(trimmed) || (!saw_bottom_border && is_draft_continuation_line(trimmed)) {
            continue;
        }
        return None;
    }
    if !saw_bottom_border {
        return None;
    }

    let floor = cursor_match_idx as isize - 5;
    let floor = floor.max(0);
    let mut probe = cursor_match_idx as isize - 1;
    while probe >= floor {
        let candidate = &lines[probe as usize];
        if is_blank(candidate) {
            probe -= 1;
            continue;
        }
        if parse_prompt_composer_line(candidate).is_some() {
            let mut above = probe - 1;
            while above >= 0 && is_blank(&lines[above as usize]) {
                above -= 1;
            }
            let has_top_border = above >= 0 && is_horizontal_border_line(&lines[above as usize]);
            return has_top_border.then_some(probe as usize);
        }
        if !is_draft_continuation_line(candidate) {
            return None;
        }
        probe -= 1;
    }
    None
}

// MARK: - Slash commands, resume pickers, prompts

pub fn is_slash_resume_command(text: &str) -> bool {
    let trimmed = trim_ws_nl(text);
    trimmed.starts_with('/') && slash_resume_command_regex().is_match(trimmed)
}

pub fn is_slash_clear_command(text: &str) -> bool {
    let trimmed = trim_ws_nl(text);
    trimmed.starts_with('/') && slash_clear_command_regex().is_match(trimmed)
}

fn top_level_prompt_rest(line: &str) -> Option<&str> {
    if line.starts_with(' ') || line.starts_with('\t') {
        return None;
    }
    (line.starts_with("> ") || line.starts_with("❯ ") || line.starts_with("› ")).then(|| trim_hws(drop_first(line)))
}

pub fn contains_slash_resume_prompt(lines: &[String]) -> bool {
    let mut in_code_fence = false;
    for line in lines {
        let trimmed = trim_hws(line);
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            in_code_fence = !in_code_fence;
            continue;
        }
        if in_code_fence {
            continue;
        }
        if top_level_prompt_rest(line).is_some_and(is_slash_resume_command) {
            return true;
        }
    }
    false
}

pub fn is_interactive_resume_picker_screen(lines: &[String]) -> bool {
    if lines.is_empty() {
        return false;
    }
    let tail = &lines[lines.len().saturating_sub(45)..];
    let mut has_picker_header = false;
    let mut has_resume_footer_verb = false;
    let mut has_cancel_or_nav_hint = false;
    let mut has_search_hint = false;
    let mut numbered_or_choice_count = 0;

    for line in tail {
        let mut clean = trim_hws(line);
        if clean.is_empty() {
            continue;
        }
        if clean.starts_with(['│', '┃']) {
            clean = trim_hws(drop_first(clean));
            if clean.ends_with(['│', '┃']) {
                clean = trim_hws(drop_last(clean));
            }
        }
        let lower = clean.to_lowercase();
        if lower.starts_with("resume session")
            || lower.starts_with("resume a previous session")
            || lower.starts_with("select a session")
            || lower.starts_with("select a conversation")
            || lower.starts_with("choose a session")
        {
            has_picker_header = true;
        }
        if lower.contains("enter to resume") || lower.contains("enter to select") || lower.contains("to resume") {
            has_resume_footer_verb = true;
        }
        if lower.contains("esc to cancel")
            || lower.contains("esc to exit")
            || lower.contains("esc to close")
            || lower.contains("↑/↓")
            || lower.contains("up/down")
        {
            has_cancel_or_nav_hint = true;
        }
        if lower.contains("type to search") || lower.contains("type to filter") {
            has_search_hint = true;
        }
        let stripped_cursor = if clean.starts_with("❯ ") || clean.starts_with("> ") || clean.starts_with("› ") {
            trim_hws(drop_first(drop_first(clean)))
        } else {
            clean
        };
        if numbered_menu_prefix_regex().is_match(stripped_cursor) || clean.starts_with("❯ ") {
            numbered_or_choice_count += 1;
        }
    }

    (has_picker_header && (has_resume_footer_verb || has_cancel_or_nav_hint || has_search_hint || numbered_or_choice_count >= 1))
        || (has_resume_footer_verb && (has_cancel_or_nav_hint || has_search_hint))
}

fn top_level_user_prompt_indices(lines: &[String]) -> Vec<usize> {
    let mut in_code_fence = false;
    let mut out = Vec::new();
    for (idx, line) in lines.iter().enumerate() {
        let trimmed = trim_hws(line);
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            in_code_fence = !in_code_fence;
            continue;
        }
        if in_code_fence {
            continue;
        }
        if let Some(rest) = top_level_prompt_rest(line) {
            if !rest.is_empty() && !is_numbered_menu_choice(lines, idx) && !is_slash_resume_command(rest) {
                out.push(idx);
            }
        }
    }
    out
}

pub fn count_top_level_user_prompts(lines: &[String]) -> usize {
    top_level_user_prompt_indices(lines).len()
}

pub fn last_top_level_user_prompt_index(lines: &[String]) -> Option<usize> {
    top_level_user_prompt_indices(lines).last().copied()
}

// MARK: - Segmenting

/// Splits cleaned lines into card texts (`segment`; the record-bullet hint is unused, as in the
/// Swift).
pub fn segment(lines: &[String], max_characters: usize, uses_record_bullet_hint: bool) -> Vec<String> {
    segment_with_line_ranges(lines, max_characters, uses_record_bullet_hint)
        .into_iter()
        .map(|s| s.text)
        .collect()
}

/// `segmentWithLineRanges`: `FeishuOutputClassifier.segmentForFeishuCards` with `max_characters`.
pub fn segment_with_line_ranges(lines: &[String], max_characters: usize, _uses_record_bullet_hint: bool) -> Vec<SegmentSlice> {
    let options = crate::bridge::classifier::SegmentOptions { max_characters, ..Default::default() };
    crate::bridge::classifier::segment_for_feishu_cards(lines, &options)
}

/// Splits long text at paragraph or line boundaries looking only at the first `max_characters`
/// of each page, so earlier pages never change while the tail keeps streaming.
pub fn paginate_deterministically(text: &str, max_characters: usize) -> Vec<String> {
    let safe_max = max_characters.max(1);
    let chars: Vec<char> = text.chars().collect();
    let mut start = 0;
    let mut end = chars.len();
    while start < end && is_nl(chars[start]) {
        start += 1;
    }
    while end > start && is_nl(chars[end - 1]) {
        end -= 1;
    }
    if start >= end {
        return Vec::new();
    }
    if start + safe_max >= end {
        return vec![chars[start..end].iter().collect()];
    }

    let mut pages = Vec::new();
    let paragraph_floor = (safe_max * 6 / 10).max(1);
    let line_floor = (safe_max / 2).max(1);
    let mut cursor = start;

    while cursor + safe_max < end {
        let window_end = cursor + safe_max;
        let mut chosen_split: Option<usize> = None;
        // Last `\n\n` inside the window at or past the paragraph floor.
        if let Some(p) = (cursor..window_end.saturating_sub(1)).rev().find(|&p| chars[p] == '\n' && chars[p + 1] == '\n') {
            if p >= cursor + paragraph_floor {
                chosen_split = Some(p);
            }
        }
        if chosen_split.is_none() {
            if let Some(nl) = (cursor..window_end).rev().find(|&p| chars[p] == '\n') {
                if nl >= cursor + line_floor {
                    chosen_split = Some(nl);
                }
            }
        }
        let split_idx = chosen_split.unwrap_or(window_end);
        let mut head_end = split_idx;
        while head_end > cursor && is_nl(chars[head_end - 1]) {
            head_end -= 1;
        }
        if cursor < head_end {
            pages.push(chars[cursor..head_end].iter().collect());
        }
        cursor = split_idx;
        while cursor < end && is_nl(chars[cursor]) {
            cursor += 1;
        }
    }
    if cursor < end {
        pages.push(chars[cursor..end].iter().collect());
    }
    pages
}

/// Whether the text after a `⏺`/`●` marker is a tool call header (`Read(…)`, `Bash …`).
pub fn is_tool_header_body(rest: &str) -> bool {
    tool_call_parens_regex().is_match(rest) || tool_keyword_regex().is_match(rest)
}

// MARK: - Bottom idle chrome

fn pop_trailing_blanks(lines: &mut Vec<String>) {
    while lines.last().is_some_and(|l| is_blank(l)) {
        lines.pop();
    }
}

fn strip_bottom_idle_chrome(lines: &mut Vec<String>) {
    if lines.is_empty() {
        return;
    }
    let mut candidate = lines.clone();
    pop_trailing_blanks(&mut candidate);

    // Cursor CLI docks the workspace path (` · <git-branch>`) under its model/status row.
    let mut stripped_cursor_footer = false;
    if candidate.last().is_some_and(|l| is_bare_workspace_path_line(l)) {
        let above_idx = candidate[..candidate.len() - 1].iter().rposition(|l| !is_blank(l));
        if let Some(above_idx) = above_idx {
            let above = candidate[above_idx].clone();
            if is_agent_status_line(&above) {
                candidate.pop();
                pop_trailing_blanks(&mut candidate);
                stripped_cursor_footer = true;
            } else if is_cursor_allowlist_model_line(&above) && has_cursor_composer_above(&candidate, above_idx) {
                candidate.truncate(above_idx);
                pop_trailing_blanks(&mut candidate);
                stripped_cursor_footer = true;
            }
        }
    }

    // 1. Trailing status/shortcut/context hints (up to 4) and any background-task rows.
    let mut hints_removed = 0;
    let mut bottom_rows_removed = 0;
    while let Some(last) = candidate.last() {
        if !(is_background_task_status_row(last) || (hints_removed < 4 && is_bottom_footer_hint_line(last))) {
            break;
        }
        if is_agent_status_line(last) || is_cursor_task_count_row(last) {
            stripped_cursor_footer = true;
        }
        if !is_background_task_status_row(last) {
            hints_removed += 1;
        }
        candidate.pop();
        bottom_rows_removed += 1;
        pop_trailing_blanks(&mut candidate);
    }

    // A list open under the composer (agy's `/model` picker, slash typeahead) goes with it.
    if !candidate.is_empty() {
        if let Some(cut_start) = composer_picker_cut_start(&candidate, candidate.len() - 1) {
            candidate.truncate(cut_start);
            pop_trailing_blanks(&mut candidate);
            *lines = candidate;
            return;
        }
    }

    // 2. The trailing prompt composer, bordered or borderless.
    let mut stripped_composer = false;
    if !candidate.is_empty() {
        let tail = candidate.len() - 1;
        if let Some(cut_start) =
            bottom_composer_box_cut_start(&candidate, tail, bottom_rows_removed, stripped_cursor_footer)
        {
            candidate.truncate(cut_start);
            pop_trailing_blanks(&mut candidate);
            stripped_composer = true;
        }
    }

    // 3. Cursor's live `topStatus` spinner row and its `Tip: …` line right above the composer.
    if (stripped_composer || stripped_cursor_footer) && candidate.last().is_some_and(|l| is_cursor_tip_line(l)) {
        let prev_non_empty = candidate[..candidate.len() - 1].iter().rev().find(|l| !is_blank(l));
        if prev_non_empty.is_some_and(|p| fugue_agents::screen::cursor::is_spinner_status_line(trim_hws(p))) {
            candidate.pop();
            pop_trailing_blanks(&mut candidate);
        }
    }
    while candidate.last().is_some_and(|l| fugue_agents::screen::cursor::is_spinner_status_line(trim_hws(l))) {
        candidate.pop();
        pop_trailing_blanks(&mut candidate);
    }
    *lines = candidate;
}

/// Rows an agent docks under its composer (agy's background tasks, Cursor's task count).
pub fn is_background_task_status_row(line: &str) -> bool {
    screen_chrome::shared().is_docked_row(trim_hws(line))
}

/// An agent's status row under its composer (Cursor's model, context and approval mode).
pub fn is_agent_status_line(line: &str) -> bool {
    screen_chrome::shared().is_status_line(trim_hws(line))
}

pub fn is_bare_workspace_path_line(line: &str) -> bool {
    let trimmed = trim_hws(line);
    if !(trimmed.starts_with('/') || trimmed.starts_with("~/") || trimmed == "~") {
        return false;
    }
    if !trimmed.contains(' ') {
        return true;
    }
    // Cursor CLI appends ` · <git-branch>` after the workspace path inside git repositories.
    if let Some(sep) = trimmed.find(" · ") {
        let path_part = &trimmed[..sep];
        let branch_part = trim_hws(&trimmed[sep + " · ".len()..]);
        return !path_part.contains(' ') && !branch_part.is_empty() && char_count(branch_part) <= 120;
    }
    false
}

pub fn is_cursor_task_count_row(line: &str) -> bool {
    cursor_task_count_regex().is_match(trim_hws(line))
}

pub fn is_cursor_tip_line(line: &str) -> bool {
    cursor_welcome_tip_regex().is_match(trim_hws(line))
}

pub fn is_cursor_allowlist_model_line(line: &str) -> bool {
    let trimmed = trim_hws(line);
    !trimmed.is_empty()
        && char_count(trimmed) <= 80
        && !trimmed.contains(". ")
        && !trimmed.contains('。')
        && !trimmed.starts_with('→')
        && !trimmed.starts_with('>')
        && !trimmed.starts_with('$')
}

/// `→` followed by nothing or whitespace (Cursor's composer row).
fn is_bare_arrow_row(trimmed: &str) -> bool {
    trimmed.starts_with('→') && drop_first(trimmed).chars().next().is_none_or(char::is_whitespace)
}

pub fn has_cursor_composer_above(lines: &[String], before: usize) -> bool {
    let mut probe = before as isize - 1;
    let mut checked = 0;
    while probe >= 0 && checked < 3 {
        let trimmed = trim_hws(&lines[probe as usize]);
        if trimmed.is_empty() {
            probe -= 1;
            continue;
        }
        if is_cursor_task_count_row(trimmed) {
            probe -= 1;
            checked += 1;
            continue;
        }
        return is_bare_arrow_row(trimmed);
    }
    false
}

/// Start of a trailing bottom composer box ending at `tail` (blanks and footer hints already
/// skipped). Bordered boxes go with a placeholder or a typed draft; borderless rows only when
/// empty or a placeholder, unless a Cursor footer sat right under a `→ …` draft.
pub fn bottom_composer_box_cut_start(
    lines: &[String],
    tail: usize,
    hints_removed: usize,
    allow_borderless_arrow_draft: bool,
) -> Option<usize> {
    if tail >= lines.len() {
        return None;
    }
    let line = |i: isize| lines[i as usize].as_str();
    let mut probe = tail as isize;
    let mut consumed_bottom_rule = false;
    if is_horizontal_border_line(line(probe)) {
        consumed_bottom_rule = true;
        probe -= 1;
        while probe >= 0 && is_blank(line(probe)) {
            probe -= 1;
        }
    }

    if probe >= 0 && is_empty_prompt_box_line(line(probe)) {
        let mut cut_start = probe;
        let mut top_probe = probe - 1;
        while top_probe >= 0 && is_blank(line(top_probe)) {
            top_probe -= 1;
        }
        if top_probe >= 0 && is_horizontal_border_line(line(top_probe)) {
            cut_start = top_probe;
        }
        return Some(cut_start as usize);
    }

    // Borderless Cursor `→ …` composer holding a draft right above Cursor's own footer (Ink hides
    // the VT cursor, so cursor geometry cannot catch it).
    if !consumed_bottom_rule && allow_borderless_arrow_draft && probe >= 0 {
        let floor = (probe - 6).max(0);
        let mut scan = probe;
        let mut non_blank_inner: Vec<&str> = Vec::new();
        while scan >= floor {
            let raw = line(scan);
            let trimmed = trim_hws(raw);
            if trimmed.is_empty() {
                scan -= 1;
                continue;
            }
            if is_bare_arrow_row(trimmed) && !arrow_tool_regex().is_match(trimmed) {
                let after_arrow = trim_hws(drop_first(trimmed));
                let lower_after = after_arrow.to_lowercase();
                let is_cursor_waiting_prompt = lower_after.contains("answer questions (enter")
                    || lower_after.contains("waiting for decision (y/n/p)")
                    || lower_after.contains("approve mode switch (y/n)")
                    || lower_after.contains("tell the agent what to do instead")
                    || lower_after.contains("describe how to revise the plan")
                    || lower_after.contains("edit the image prompt, then press enter");
                if !is_cursor_waiting_prompt
                    && !is_interactive_prompt_line(after_arrow)
                    && non_blank_inner.iter().all(|l| is_draft_continuation_line(l))
                {
                    return Some(scan as usize);
                }
                break;
            }
            if !is_draft_continuation_line(raw) {
                break;
            }
            non_blank_inner.push(raw);
            scan -= 1;
        }
    }

    // Bordered bottom composer holding a typed draft (single or wrapped multi-line).
    if consumed_bottom_rule && probe >= 0 {
        let floor = (probe - 6).max(0);
        let mut scan = probe;
        let mut non_blank_inner: Vec<&str> = Vec::new();
        while scan >= floor {
            let raw = line(scan);
            if is_blank(raw) {
                scan -= 1;
                continue;
            }
            if is_horizontal_border_line(raw) {
                if let Some(first) = non_blank_inner.last() {
                    if parse_prompt_composer_line(first).is_some()
                        && non_blank_inner[..non_blank_inner.len() - 1].iter().all(|l| is_draft_continuation_line(l))
                    {
                        return Some(scan as usize);
                    }
                }
                break;
            }
            non_blank_inner.push(raw);
            scan -= 1;
        }
    }

    // A rule right above `? for shortcuts` with nothing below it.
    (consumed_bottom_rule && hints_removed > 0).then_some(tail)
}

/// Start of a panel the agent opened under its composer and closed with a key-hint row at `tail`
/// (agy's `/model`, `/config`, `/changelog`, the slash typeahead), with the composer box above
/// it. Needs a bordered composer row right above the panel and no approval question in it.
pub fn composer_picker_cut_start(lines: &[String], tail: usize) -> Option<usize> {
    let chrome = screen_chrome::shared();
    if tail >= lines.len() || !chrome.is_composer_picker_hint(trim_hws(&lines[tail])) {
        return None;
    }
    let previous_non_blank = |index: usize| -> Option<usize> { (0..index).rev().find(|&i| !is_blank(&lines[i])) };
    let mut probe = tail as isize - 1;
    // Hint rows can stack; a hint above the panel's content belongs to another panel.
    let mut in_hint_rows = true;
    while probe >= 0 {
        let p = probe as usize;
        let trimmed = trim_hws(&lines[p]);
        if is_interactive_prompt_line(trimmed) {
            return None;
        }
        if chrome.is_composer_picker_hint(trimmed) {
            if !in_hint_rows {
                return None;
            }
            probe -= 1;
            continue;
        }
        if !trimmed.is_empty() {
            in_hint_rows = false;
        }
        // The picker's own rules are not the composer: keep looking up.
        if is_horizontal_border_line(&lines[p]) {
            if let Some(row) = previous_non_blank(p) {
                if parse_prompt_composer_line(&lines[row]).is_some() {
                    if let Some(top) = previous_non_blank(row) {
                        if is_horizontal_border_line(&lines[top]) {
                            return Some(top);
                        }
                    }
                    return Some(row);
                }
            }
        }
        probe -= 1;
    }
    None
}

fn is_horizontal_border_char(c: char) -> bool {
    "─━═┄┈╴╶╭╮╰╯┌┐└┘├┤┬┴┼-".contains(c)
}

/// A row of at least 12 box-drawing rule characters.
pub fn is_horizontal_border_line(line: &str) -> bool {
    let trimmed = trim_hws(line);
    char_count(trimmed) >= 12 && trimmed.chars().all(is_horizontal_border_char)
}

/// An empty or placeholder composer row (`│ > │`, `› Ask Codex to do anything`).
pub fn is_empty_prompt_box_line(line: &str) -> bool {
    let chrome = screen_chrome::shared();
    let mut inner = trim_hws(line);
    if inner.is_empty() {
        return false;
    }
    for border in ['│', '┃', '|'] {
        if inner.starts_with(border) {
            inner = trim_hws(drop_first(inner));
        }
        if inner.ends_with(border) {
            inner = trim_hws(drop_last(inner));
        }
    }
    let inner = chrome.stripping_trailing_hint(inner);
    let Some(first) = inner.chars().next() else { return false };
    if !(matches!(first, '>' | '❯' | '›') || chrome.composer_glyphs.contains(&first)) {
        return false;
    }
    let after_glyph = drop_first(&inner);
    if is_blank(after_glyph) {
        return true;
    }
    // Whitespace after the glyph, so logos like `>_ OpenAI Codex` never match.
    if !after_glyph.chars().next().is_some_and(char::is_whitespace) {
        return false;
    }
    is_composer_placeholder(&trim_hws(after_glyph).to_lowercase())
}

regex_fn!(
    codex_working_line_regex,
    r"^[•◦]\s+\S[^()]*\(\s*(?:\d+\s*[hms]\s*)+(?:[•·]\s*)?esc to interrupt\s*\)\s*$"
);

/// Codex/TRAE's status row while a turn runs: "• Working (1m 02s • esc to interrupt)".
pub fn is_codex_working_line(line: &str) -> bool {
    codex_working_line_regex().is_match(trim_hws(line))
}

/// A footer hint row under the composer (`? for shortcuts`, `Context 2% used`, `⏵⏵ accept edits`).
pub fn is_bottom_footer_hint_line(line: &str) -> bool {
    let trimmed = trim_hws(line);
    if trimmed.is_empty() || char_count(trimmed) > 320 {
        return false;
    }
    // Codex/TRAE's working line, "• Working (57s • esc to interrupt)": it starts with a bullet like
    // an answer but ticks every second, and each tick looked like new output (a new Feishu card).
    if is_codex_working_line(trimmed) {
        return true;
    }
    if trimmed.starts_with('⏺') || trimmed.starts_with('●') || trimmed.starts_with('•') {
        return false;
    }
    if trimmed.starts_with("> ") || trimmed.starts_with("❯ ") || trimmed.starts_with("› ") {
        return false;
    }
    let lower = trimmed.to_lowercase();
    if lower.contains("← for agents")
        || lower.contains("f2 to view")
        || screen_chrome::shared().footer_hints.iter().any(|h| lower.contains(h.as_str()))
    {
        return true;
    }
    if is_agent_status_line(trimmed) {
        return true;
    }
    if lower.starts_with("esc to cancel")
        || lower.starts_with("esc to interrupt")
        || lower.contains("· esc to interrupt")
        || lower.contains("ctrl+c to exit")
    {
        return true;
    }
    if lower.contains("context") {
        if context_used_left_regex1().is_match(&lower) || context_used_left_regex2().is_match(&lower) {
            return true;
        }
        if lower.contains("context left") && (lower.contains('%') || lower.contains("tokens")) {
            return true;
        }
    }
    if trimmed.split(" · ").count() >= 3 && (trimmed.contains("~/") || lower.contains("context ")) {
        return true;
    }
    if trimmed.starts_with("⏵⏵") || trimmed.starts_with('⏸') {
        return true;
    }
    lower.contains("shift+tab to") && (lower.contains("plan") || lower.contains("accept") || lower.contains("mode"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lines(v: &[&str]) -> Vec<String> {
        v.iter().map(|s| s.to_string()).collect()
    }

    fn clean(raw: &str) -> Vec<String> {
        clean_terminal_lines(raw, None)
    }

    fn snapshot(viewport: &[&str], cursor_row: i64, cursor_column: i64, cursor_visible: bool) -> TerminalViewportCursorSnapshot {
        TerminalViewportCursorSnapshot {
            viewport_lines: lines(viewport),
            cursor_row,
            cursor_column,
            cursor_visible,
            is_scrolled_to_bottom: true,
        }
    }

    #[test]
    fn codexs_working_line_with_bullets_is_chrome() {
        // Codex 0.17x: "• Working (57s • esc to interrupt)", bullets on both sides.
        for line in ["• Working (57s • esc to interrupt)", "• Working (1m 02s • esc to interrupt)", "◦ Thinking (3s • esc to interrupt)"] {
            assert!(is_bottom_footer_hint_line(line), "{line}");
        }
        assert!(!is_bottom_footer_hint_line("• I will look at the inputs first."));
        assert!(!is_bottom_footer_hint_line("• Press esc to interrupt the build if it hangs."));
        let raw = "› Design the Deck icon\n\n• I will look at the inputs first.\n\n• Working (57s • esc to interrupt)\n\n› Ask Codex to do anything";
        let cleaned = clean(raw);
        assert!(!cleaned.iter().any(|l| l.contains("esc to interrupt")), "{cleaned:?}");
        assert!(cleaned.iter().any(|l| l.contains("I will look at the inputs first.")), "{cleaned:?}");
    }

    // AgentAdapterTests (testCursorAdapter…, testPerformanceGuards…), CursorAgentTests.testScreenChromeIsStripped
    #[test]
    fn shell_launch_lines_are_recognized_and_prose_is_not() {
        for launch in [
            "cursor-agent --model sonnet",
            "~/repo $ cursor-agent",
            "claude --model sonnet",
            "~/repos ✔ agy --dangerously-skip-permissions",
            "FOO=bar npx codex --full-auto",
            "~/repos/Fugue ✔ cursor-agent --yolo",
            "~/repos/Fugue ✔ agent --yolo",
            "cd /tmp && cursor-agent",
        ] {
            assert!(is_shell_agent_launch_command(launch), "{launch}");
        }
        for prose in [
            "> claude --model sonnet",
            "This is ordinary terminal output with no CLI launch",
            "agent finished the migration cleanly",
        ] {
            assert!(!is_shell_agent_launch_command(prose), "{prose}");
        }
        assert!(ALL_SHELL_LAUNCH_TOKENS.contains(&"cursor-agent"));
        assert_eq!(strip_ansi("\u{1B}[31mred\u{1B}[0m"), "red");
    }

    // CursorAskQuestionFeishuTests
    #[test]
    fn cursor_ask_question_rows_are_interactive_prompt_lines() {
        assert!(is_interactive_prompt_line("│ Question 1 of 2 │"));
        assert!(is_interactive_prompt_line("│   › [ ] FugueDeck │"));
        assert!(is_interactive_prompt_line("→ Answer questions (Enter to select/next, Esc to skip)"));
    }

    // FeishuBridgeFlatGroupTests.testSlashClearCommandRecognitionAndSessionMetadataHelpers
    #[test]
    fn slash_clear_commands_are_recognized() {
        for valid in ["/clear", "/CLEAR", "  /clear  ", "/new", "/NEW", "/reset", "/Reset", "/new fix tests"] {
            assert!(is_slash_clear_command(valid), "{valid}");
        }
        for invalid in ["/clear-cache", "/newline", "/reset-db", "/resume", "/resume abc", "clear", "please /clear", "/clear\nnext line"] {
            assert!(!is_slash_clear_command(invalid), "{invalid}");
        }
        assert!(is_slash_resume_command(" /resume abc "));
        assert!(contains_slash_resume_prompt(&lines(&["> /resume"])));
    }

    // CursorAgentTests.testScreenChromeIsStripped
    #[test]
    fn cursor_screen_chrome_is_stripped() {
        let idle = [
            "  Cursor Agent",
            "  v2026.11.13-eacade1",
            "  Tip: Use /skills to give Cursor specialized knowledge for tasks.",
            "  Run these three shell commands one at a time.",
            "  正在执行第一条命令。",
            "  $ sleep 4; echo one 22s",
            "    one",
            "  所有三条命令均已依次执行完毕。 FINISHED",
            "  → Add a follow-up",
            "  Gemini 4 Argon High · 1.9%                                            Run Everything",
            "  /private/tmp/cursor-probe",
        ]
        .join("\n");
        let idle_lines = clean(&idle);
        assert_eq!(trim_hws(idle_lines.first().unwrap()), "Run these three shell commands one at a time.");
        assert_eq!(trim_hws(idle_lines.last().unwrap()), "所有三条命令均已依次执行完毕。 FINISHED");
        assert!(!idle_lines.iter().any(|l| ["Cursor Agent", "v2026.11.13", "Tip: Use /skills", "Add a follow-up", "Run Everything", "cursor-probe"]
            .iter()
            .any(|n| l.contains(n))));

        let running = [
            "  正在执行第一条命令。",
            "  $ sleep 4; echo one 0ms",
            " ┌─ follow-ups ────────────────────────────────────────────────────────────────────┐",
            " │ ○ 顺便修一下卡片                                                                  │",
            " │ enter steer · ↑ select/edit · esc cancel                                        │",
            " └─────────────────────────────────────────────────────────────────────────────────┘",
            "",
            " ⠠⠛ Running  174.01k tokens",
            "    Tip: Use /mcp to connect Cursor to your tools and data sources.",
            "",
            "  → 帮我看看测试",
            "    还有第二行草稿",
            "",
            "  2 tasks",
            "  Gemini 4 Neon 1M Extra High · MAX · 25.7%                             Run Everything",
            "  ~/repos/Fugue · fix/session-restore-last-window",
        ]
        .join("\n");
        assert_eq!(clean(&running), lines(&["  正在执行第一条命令。", "  $ sleep 4; echo one 0ms"]));
        assert!(is_agent_status_line("Gemini 4 Argon High · 1.9%"), "Allowlist mode has no label");
        assert!(is_agent_status_line("Gemini 4 Neon 1M Extra High · MAX"));
        assert!(is_agent_status_line("Composer 2.5 · 12%          Auto-review"));
        assert!(!is_agent_status_line("All tests passed"));

        let fresh_git_repo = [
            "\u{E0B6}\u{F0035} ~/repos/Fugue \u{E0B0} \u{F418} fix/session-restore-last-window !? \u{E0B4} ✔ agent --yolo",
            "",
            "  Cursor Agent",
            "  v2026.11.22-e9042b2",
            "  Tip: Use /skills to give Cursor specialized knowledge for tasks.",
            "",
            "  → Plan, search, build anything",
            "",
            "  Gemini 4 Neon 1M Extra High · MAX                                     Run Everything",
            "  ~/repos/Fugue · fix/session-restore-last-window",
        ]
        .join("\n");
        assert_eq!(clean(&fresh_git_repo), Vec::<String>::new());

        let fresh_persistent_allowlist = [
            "  Cursor Agent",
            "  v2026.11.22-e9042b2",
            "  Persistent session active",
            "  This chat keeps running if your terminal or SSH connection closes.",
            "  Detach: /detach · Reconnect: agent persist list",
            "",
            "  → Plan, search, build anything",
            "",
            "  Gemini 4 Argon High",
            "  ~/repos/Fugue · main",
        ]
        .join("\n");
        assert_eq!(clean(&fresh_persistent_allowlist), Vec::<String>::new());

        let post_trust_fresh = [
            "  ~/repos/Fugue ✔ cd /tmp/work && cursor-agent",
            "  ╭──────────────────────────────────────────────╮",
            "  │ ⚠ Workspace Trust Required                   │",
            "  │ Do you trust the contents of this directory? │",
            "  │ [a] Trust this workspace                     │",
            "  │ [q] Quit                                     │",
            "  │ ⏳ Trusting workspace...                      │",
            "  ╰──────────────────────────────────────────────╯",
            "",
            "  Cursor Agent",
            "  v2026.11.22-e9042b2",
            "  Tip: Hit shift+tab to enable Plan Mode for large or complex changes.",
            "",
            "  → Plan, search, build anything",
            "",
            "  Gemini 4 Neon 1M Extra High · MAX                                     Run Everything",
            "  /private/tmp/work",
        ]
        .join("\n");
        assert_eq!(clean(&post_trust_fresh), Vec::<String>::new());

        let duplicated_welcome = [
            "  Cursor Agent",
            "  v2026.11.22-e9042b2",
            "  Tip: Type ? in the prompt bar to show in-app hints.",
            "",
            "  修一下状态点",
            "",
            "  Cursor Agent",
            "  v2026.11.22-e9042b2",
            "  Tip: Use /plan to plan execution and reach the right outcome faster.",
            "",
            "  已定位并修复完成。",
        ]
        .join("\n");
        let dedup = clean(&duplicated_welcome);
        assert!(!dedup.iter().any(|l| l.contains("Cursor Agent") || l.contains("v2026.11.22") || l.contains("Tip:")));
        assert!(dedup.iter().any(|l| l.contains("已定位并修复完成。")));
    }

    fn claude_turn_capture() -> String {
        [
            "Claude Code v2.1.0 ~/repos/Fugue",
            "",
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
            "",
            "────────────────────────────────────────",
            ">",
            "────────────────────────────────────────",
            "  ? for shortcuts",
        ]
        .join("\n")
    }

    // FeishuBridgeTests.testTerminalOutputSegmenterStripsIdleChromeSplitsLogicalSegmentsAndPaginates
    #[test]
    fn idle_claude_composer_and_footer_are_stripped_and_approval_menus_kept() {
        let cleaned = clean(&claude_turn_capture());
        let joined = cleaned.join("\n");
        assert!(!joined.contains("? for shortcuts"), "Idle footer shortcut bar must be stripped");
        assert!(!joined.ends_with('>'), "Empty bottom TUI input box must be stripped");
        assert!(joined.ends_with("  ```"));

        let confirm = [
            "⏺ Edit(Sources/Fugue/WorkspaceWindow.swift)",
            "  Do you want to make this edit to WorkspaceWindow.swift?",
            "  ❯ 1. Yes",
            "    2. No (esc)",
        ]
        .join("\n");
        assert!(clean(&confirm).join("\n").contains("❯ 1. Yes"));
    }

    // Same Swift test, its segmenting half: runs through the classifier.
    #[test]
    fn one_claude_turn_under_the_card_limit_stays_on_one_segment() {
        let segments = segment(&clean(&claude_turn_capture()), DEFAULT_MAX_SEGMENT_CHARACTERS, false);
        assert_eq!(segments.len(), 1, "{segments:?}");
        for needle in [
            "Analyze FocusTests.swift",
            "⏺ Let me inspect FocusTests.swift",
            "⏺ Read(Tests/FugueTests/FocusTests.swift)",
            "⏺ Grep(makeFirstResponder)",
            "⏺ Here is the root cause:",
            "window.makeFirstResponder(surfaceView)",
        ] {
            assert!(segments[0].contains(needle), "{needle}: {}", segments[0]);
        }
    }

    // Same Swift test, its pagination part.
    #[test]
    fn completed_pages_stay_identical_while_the_tail_grows() {
        let paragraph_chunk = (1..=25)
            .map(|i| format!("Line {i}: Detailed terminal log output with diagnostics."))
            .collect::<Vec<_>>()
            .join("\n");
        let longer = format!(
            "{paragraph_chunk}\n\n{}",
            (26..=45).map(|i| format!("Line {i}: Additional streaming continuation.")).collect::<Vec<_>>().join("\n")
        );
        let before = paginate_deterministically(&paragraph_chunk, 600);
        let after = paginate_deterministically(&longer, 600);
        assert!(before.len() >= 2);
        assert!(after.len() > before.len());
        assert_eq!(before[0], after[0], "Completed pagination pages must remain immutable as tail grows");
        // No characters are lost apart from the newlines at page breaks.
        let squash = |s: &str| s.replace('\n', "");
        assert_eq!(squash(&after.concat()), squash(&longer));
        assert_eq!(paginate_deterministically("\n\nshort\n", 600), vec!["short".to_string()]);
        assert!(paginate_deterministically("\n\n", 600).is_empty());
    }

    // FeishuBridgeTests.testAllFeishuCard20BuildersConformStrictlyToSchemaAndZeroFormPolicy (cleaning parts)
    #[test]
    fn wide_footers_and_docked_codex_and_trae_composers_are_stripped() {
        let rule = "─".repeat(141);
        let agy_banner = [
            "      ▄▀▀▄        Antigravity CLI 1.5.5",
            "     ▀▀▀▀▀▀       demo.account@example.com (Google AI Ultra)",
            "    ▀▀▀▀▀▀▀▀      Gemini 4 Carbon (High)",
            &rule,
            ">",
            &rule,
            &format!("? for shortcuts{}Gemini 4 Carbon · high", " ".repeat(104)),
        ]
        .join("\n");
        let banner_lines = clean(&agy_banner);
        assert!(!banner_lines.join("\n").contains("? for shortcuts"), "Wide-window footer must be stripped");
        assert_eq!(banner_lines.len(), 3, "{banner_lines:?}");

        let mut codex = vec![
            "",
            "  >_ OpenAI Codex (v0.167.1)",
            "     ~/repos/Fugue",
            "  permissions: YOLO mode",
            "",
            "",
            "› test",
            "",
            "",
            "• 收到，工作正常。",
            "",
            "  Worked for 5s • 3:38 PM",
        ];
        codex.extend(std::iter::repeat_n("", 35));
        let footer = format!(
            "  ← for agents · ? for shortcuts{}⚠ 1 warning · f2 to view",
            " ".repeat(84)
        );
        codex.extend([
            "› Ask Codex to do anything",
            "",
            "  GPT-6.1-Sol high · ~/repos/Fugue · feat/feishu-bridge-and-agent-relay · +10971 -20 · Context 2% used",
            &footer,
        ]);
        let codex_lines = clean(&codex.join("\n"));
        let codex_joined = codex_lines.join("\n");
        assert!(!codex_joined.contains("Ask Codex to do anything"));
        assert!(!codex_joined.contains("Context 2% used"));
        assert!(!codex_joined.contains("? for shortcuts"));
        assert_eq!(codex_lines.last().unwrap(), "  Worked for 5s • 3:38 PM");

        let traex = [
            "",
            "  >_ TRAE CLI (v0.214.1)",
            "     ~/repos/Fugue",
            "",
            "› 你好",
            "",
            "• 收到，TRAE CLI 正常。",
            "",
            "› Ask TRAE CLI to do anything",
            "  Seed-Evolving medium · ~/repos/Fugue · main · ? for shortcuts",
        ]
        .join("\n");
        let traex_lines = clean(&traex);
        assert!(!traex_lines.join("\n").contains("Ask TRAE CLI to do anything"));
        assert_eq!(traex_lines.last().unwrap(), "• 收到，TRAE CLI 正常。");
    }

    // FeishuBridgeTests.testCardDisplaySanitizesNerdFontPUABlockArtMascotsDismissableToastsAndTypography (cleaning part)
    #[test]
    fn nerd_font_glyphs_mascots_promo_boxes_and_the_launch_echo_are_stripped() {
        let rule = "─".repeat(50);
        let capture = [
            "\u{E0B6}\u{F0035} ~ \u{E0B4} ✔ agy --dangerously-skip-permissions",
            "",
            "      ▄▀▀▄        Antigravity CLI 1.5.6",
            "     ▀▀▀▀▀▀       demo.account@example.com (Google AI Ultra)",
            "    ▀▀▀▀▀▀▀▀      Gemini 4 Carbon (High)",
            "   ▄▀▀    ▀▀▄     ~",
            "  ▄▀▀      ▀▀▄",
            "",
            " ┃ Introducing Gemini 4 Carbon",
            " ┃ Our most advanced model yet!",
            " ┃ esc to dismiss",
            &rule,
            "> ",
            &rule,
            "? for shortcuts                     Gemini 4 Carbon · high",
        ]
        .join("\n");
        assert_eq!(
            clean(&capture),
            lines(&["Antigravity CLI 1.5.6", "demo.account@example.com (Google AI Ultra)", "Gemini 4 Carbon (High)"])
        );
        assert_eq!(strip_block_art_mascot_line("████████░░ 80%").as_deref(), Some("████████░░ 80%"));
        assert_eq!(strip_private_use_glyphs("\u{E0B6} a \u{E0B4}  b"), "a b");
    }

    // FeishuBridgeSyncTests.testMultiStepSpinnerFlickerAndPostCompletionOutputNeverRepeatedlyWithdrawCards (part 1)
    #[test]
    fn activity_lines_keep_the_footer_that_clean_lines_drop() {
        let raw = [
            "Here is some output",
            "────────────────────────",
            "> ",
            "────────────────────────",
            "  ? for shortcuts · esc to interrupt",
        ]
        .join("\n");
        assert!(!clean(&raw).iter().any(|l| l.contains("esc to interrupt")));
        assert!(raw_activity_lines(&raw).iter().any(|l| l.contains("esc to interrupt")));
        let (tail, cleaned) = extract_clean_and_activity_tail_lines(&raw, None, 2);
        assert_eq!(tail, lines(&["────────────────────────", "  ? for shortcuts · esc to interrupt"]));
        assert_eq!(cleaned, lines(&["Here is some output"]));
    }

    // FeishuBridgeTests.testAgentAgnosticCursorGeometryStripsArbitraryUnknownAgentComposerAndCustomStatusline,
    // with the VT screen the Swift test renders written out as a viewport snapshot.
    #[test]
    fn cursor_geometry_strips_an_unknown_agents_composer_and_status_bar() {
        let rule = "─".repeat(44);
        let mut viewport = vec![""; 24];
        viewport[0] = "❯ 检查当前服务状态";
        viewport[2] = "• 服务运行正常，监听端口 8080。";
        viewport[18] = &rule;
        viewport[19] = "❯ 随便输入任何需求（按 Tab 切换模式）";
        viewport[20] = &rule;
        viewport[21] = "[CustomStatusPlugin] 余额 ¥99.20 | 延迟 42ms | 节点 cn-north";
        let snap = snapshot(&viewport, 19, 2, true);
        let cleaned = clean_terminal_lines(&viewport.join("\n"), Some(&snap));
        let joined = cleaned.join("\n");
        assert!(!joined.contains("随便输入任何需求"));
        assert!(!joined.contains("CustomStatusPlugin"));
        assert_eq!(cleaned.last().unwrap(), "• 服务运行正常，监听端口 8080。");

        // Numbered approval choices are never stripped, even with the cursor on them.
        let menu = ["• 准备执行数据库迁移脚本：", "  ❯ 1. 允许执行", "    2. 取消操作"];
        let menu_clean = clean_terminal_lines(&menu.join("\n"), Some(&snapshot(&menu, 1, 4, true)));
        assert!(menu_clean.join("\n").contains("❯ 1. 允许执行"));

        // An unsubmitted draft in a borderless composer under the cursor is hidden.
        let mut draft = vec![""; 24];
        draft[0] = "❯ 检查当前服务状态";
        draft[1] = "• 服务运行正常，监听端口 8080。";
        draft[20] = "› 正在终端里打字还没提交";
        draft[21] = "? for shortcuts";
        let draft_clean = clean_terminal_lines(&draft.join("\n"), Some(&snapshot(&draft, 20, 14, true))).join("\n");
        assert!(draft_clean.contains("❯ 检查当前服务状态"));
        assert!(draft_clean.contains("• 服务运行正常，监听端口 8080。"));
        assert!(!draft_clean.contains("正在终端里打字还没提交"));

        // A reply streaming right under a submitted prompt is no draft.
        let reply = [
            "❯ 检查当前服务状态",
            "The tracker file reflects Feishu table data and migration statuses. The `lark-cli` tool directly updates the Feishu table. Analyzing",
        ];
        let reply_clean = clean_terminal_lines(&reply.join("\n"), Some(&snapshot(&reply, 1, 130, true))).join("\n");
        assert!(reply_clean.contains("The tracker file reflects Feishu table data and migration statuses."));
        assert!(reply_clean.contains("Analyzing"));
    }

    fn agy_banner() -> Vec<String> {
        lines(&["  Antigravity CLI 1.5.10", "  user@example.com (Google AI Ultra)", "  Orchestrator (Carbon)", "  ~/work/demo", ""])
    }

    fn agy_status() -> String {
        format!("{}auto · Orchestrator (Carbon)", " ".repeat(80))
    }

    // FeishuOutputClassifierTests.testAgyFullScreenPanelIsCutUsingTheViewport
    #[test]
    fn a_full_screen_agy_panel_is_cut_using_the_viewport() {
        let mut scrollback = agy_banner();
        scrollback.extend(lines(&["> 这个项目是做什么的？", "● 这是一个演示项目。", ""]));
        let mut viewport = lines(&[
            "   Antigravity CLI Changelog",
            "",
            "  ## 1.5.10",
            "  • Added accept-edits mode to remote sessions.",
            "  (1–56 of 2855 lines)",
            "  ↑/↓ Navigate · esc Cancel",
        ]);
        viewport.push(agy_status());
        viewport.extend(lines(&["", "", ""]));
        let snap = TerminalViewportCursorSnapshot {
            viewport_lines: viewport.clone(),
            cursor_row: 0,
            cursor_column: 0,
            cursor_visible: false,
            is_scrolled_to_bottom: true,
        };
        let capture = [scrollback, viewport].concat().join("\n");
        let cleaned = clean_terminal_lines(&capture, Some(&snap));
        assert!(cleaned.contains(&"● 这是一个演示项目。".to_string()), "{cleaned:?}");
        assert!(
            !cleaned.iter().any(|l| l.contains("Changelog") || l.contains("accept-edits") || l.contains("Navigate")),
            "{cleaned:?}"
        );

        // The folder-trust question takes the whole viewport too, but must be answered: it stays.
        let mut trust = lines(&[
            "Accessing workspace:",
            "~/work/demo",
            "",
            "Do you trust the contents of this project?",
            "> Yes, I trust this folder",
            "  No, exit",
            "  ↑/↓ Navigate · enter Confirm",
        ]);
        trust.push(agy_status());
        let trust_snap = TerminalViewportCursorSnapshot {
            viewport_lines: trust.clone(),
            cursor_row: 0,
            cursor_column: 0,
            cursor_visible: false,
            is_scrolled_to_bottom: true,
        };
        let trust_clean = clean_terminal_lines(&trust.join("\n"), Some(&trust_snap));
        assert!(trust_clean.contains(&"Do you trust the contents of this project?".to_string()), "{trust_clean:?}");
    }

    // FeishuOutputClassifierTests.testAgyModelPickerAndSlashTypeaheadNeverReachCards (the cleaning step)
    #[test]
    fn an_agy_model_picker_under_the_composer_is_cut_with_the_composer() {
        let rule = "─".repeat(100);
        let mut screen = agy_banner();
        screen.extend(lines(&["> 这个项目是做什么的？", "● 这是一个演示项目。", ""]));
        screen.extend(lines(&[
            &rule,
            ">",
            &rule,
            "Switch Model",
            "",
            "  Search:",
            &format!("          {}", "─".repeat(20)),
            "",
            "  Gemini 4 Carbon",
            "  Gemini 4 Argon",
            "> Orchestrator          (current)",
            "  Claude Opus 5.5",
            "",
            "  Planner   [Carbon]   Argon",
            "",
            "Keyboard: ↑/↓ Navigate  ←/→/tab Planner  enter Select  esc Go Back",
            "",
        ]));
        screen.push(agy_status());
        let cleaned = clean(&screen.join("\n"));
        assert_eq!(cleaned.last().unwrap(), "● 这是一个演示项目。", "{cleaned:?}");
    }

    // FeishuOutputClassifierTests.testNumberedUserPromptsStartNewTurnCardsWithoutBreakingInteractiveMenus
    // (prompt counting; the Swift renders its lines from an agy transcript, here they are written out)
    #[test]
    fn numbered_user_prompts_count_and_resume_picker_choices_do_not() {
        let track_a = lines(&[
            "> 继续",
            "",
            "● 「都做」全量收工啦！",
            "",
            "> 1. 不用 2. 建立MR合并到main并跳过approve直接合入",
            "",
            "● 稳稳合入 main 啦！",
        ]);
        assert_eq!(count_top_level_user_prompts(&track_a), 2);
        let last = last_top_level_user_prompt_index(&track_a).unwrap();
        assert_eq!(track_a[last], "> 1. 不用 2. 建立MR合并到main并跳过approve直接合入");

        let resume = lines(&["Resume Session", "❯ 1. Previous task", "Enter to select · Esc to cancel"]);
        assert_eq!(count_top_level_user_prompts(&resume), 0);
        assert_eq!(last_top_level_user_prompt_index(&resume), None);
        assert!(is_interactive_resume_picker_screen(&resume));
        assert!(!is_interactive_resume_picker_screen(&track_a));
    }

    #[test]
    fn numbered_menus_need_a_cursor_a_header_or_a_keycap_hint() {
        let approval = lines(&["Do you want to proceed?", "  1. Yes", "  2. No"]);
        assert!(is_numbered_menu_choice(&approval, 1));
        assert!(is_numbered_menu_choice(&approval, 2));
        let markdown_list = lines(&["Steps:", "  1. Build the app", "  2. Run the tests"]);
        assert!(!is_numbered_menu_choice(&markdown_list, 1));
        assert!(is_numbered_menu_choice(&lines(&["❯ 1. Yes"]), 0));
        assert!(is_numbered_menu_choice(&lines(&["2. No (esc)"]), 0));
        assert!(is_interactive_prompt_line_at(&approval, 0));
        assert!(is_interactive_prompt_line("Proceed? [y/n]"));
    }

    #[test]
    fn border_rows_boxed_callouts_and_spinner_rows_are_recognized() {
        assert!(is_horizontal_border_line("  ╭──────────╮  "));
        assert!(!is_horizontal_border_line("─────"));
        assert_eq!(extract_boxed_callout_inner("│ hi │").as_deref(), Some("hi"));
        assert_eq!(extract_boxed_callout_inner("┃ hi"), Some("hi".to_string()));
        assert_eq!(extract_boxed_callout_inner("hi"), None);
        assert!(is_braille_spinner_status_line("⣟  Running command..."));
        assert!(is_braille_spinner_status_line("⢿"));
        assert!(is_braille_spinner_status_line("⠠⠛ Running  174.01k tokens"));
        assert!(!is_braille_spinner_status_line("⠿⠿⠿ art"));
        assert!(is_tool_header_body("Read(foo.swift)"));
        assert!(is_tool_header_body("Bash ls"));
        assert!(!is_tool_header_body("Here is the root cause"));
        assert!(is_bare_workspace_path_line("~/repos/Fugue · main"));
        assert!(!is_bare_workspace_path_line("/ not a path"));
        assert!(is_cursor_task_count_row(" 2 tasks"));
        assert!(is_empty_prompt_box_line("│ > │"));
        assert!(is_empty_prompt_box_line("› Ask Codex to do anything"));
        assert!(!is_empty_prompt_box_line(">_ OpenAI Codex"));
        assert!(is_bottom_footer_hint_line("  ⏵⏵ accept edits on (shift+tab to cycle)"));
        assert!(is_bottom_footer_hint_line("Context 2% used"));
        assert!(!is_bottom_footer_hint_line("• Context 2% used"));
    }
}
