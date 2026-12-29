//! A screen an agent shows before it takes a prompt, and that only the user can answer: "trust
//! this folder", hooks to review, an update to install (port of Deck's
//! `DeckAgentInterstitial.locate`). Until it is answered the agent reads no prompt.

use super::trim;

/// How far up from the bottom of the screen such a screen is looked for.
pub const SCREEN_LINES: usize = 32;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Interstitial {
    /// `folder_trust`, `hooks_review` or `update_available`.
    pub detail: &'static str,
    /// The line that names it ("Do you trust the contents of this directory? …").
    pub message: String,
    pub options: Vec<InterstitialOption>,
    pub highlighted: Option<usize>,
}

impl Interstitial {
    /// The option of a `folder_trust` screen that trusts the folder, and no more than that where
    /// there is a choice: Cursor's "Trust this workspace" also turns on the folder's MCP servers.
    pub fn trusting_option(&self) -> Option<usize> {
        if self.detail != "folder_trust" {
            return None;
        }
        TRUSTING_LABELS.iter().find_map(|label| self.options.iter().position(|o| o.label.eq_ignore_ascii_case(label)))
    }
}

/// The options that trust a folder, the narrowest first.
const TRUSTING_LABELS: &[&str] = &[
    "trust this workspace, but don't enable all mcp servers",
    "trust this workspace",
    "yes, i trust this folder",
    "trust and continue",
    "yes, proceed",
    "yes, continue",
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InterstitialOption {
    pub label: String,
    /// A key that picks it at once (Cursor's `a` / `q`).
    pub hotkey: Option<char>,
}

/// The phrases that name each screen, lowercased, as the agents print them:
/// - Codex 0.174 "Trust this folder? Codex can read, edit, and run files here…"; TRAE 0.219 "Do
///   you trust the contents of this directory? …"
/// - Claude Code 2.1 "Quick safety check: Is this a project you created or one you trust?",
///   earlier "Do you trust the files in this folder?"
/// - Antigravity (agy) "Trust this folder?" / "Do you trust the contents of this project?"
/// - Cursor Agent "Workspace Trust Required" … "Do you trust the contents of this directory?"
/// - Codex / TRAE hooks: "1 hook is new or changed." "Hooks need review"
/// - Codex / TRAE update: "✨ Update available! 0.173.0 -> 0.174.0"
const PHRASES: &[(&str, &[&str])] = &[
    ("update_available", &["update available!"]),
    (
        "hooks_review",
        &[
            "hooks need review",
            "hook is new or changed",
            "hooks are new or changed",
        ],
    ),
    (
        "folder_trust",
        &[
            "do you trust the contents of this directory",
            "do you trust the contents of this project",
            "trust this folder?",
            "is this a project you created or one you trust",
            "do you trust the files in this folder",
            "workspace trust required",
        ],
    ),
];

/// Options as these screens label them, lowercased: lines with these words are options even
/// without a number or a highlight in front.
const KNOWN_LABELS: &[&str] = &[
    "yes, i trust this folder",
    "no, exit",
    "yes, proceed",
    "yes, continue",
    "no, quit",
    "trust and continue",
    "open restricted",
    "quit",
    "trust this workspace",
    "trust this workspace, but don't enable all mcp servers",
    "review hooks",
    "trust all and continue",
    "continue without trusting (hooks won't run)",
    "skip",
    "skip until next version",
];

const HIGHLIGHT_MARKERS: &[char] = &['›', '❯', '>', '▶', '▸', '→'];

/// (label, highlighted, hotkey) of an option line.
fn parse_option(raw: &str) -> Option<(String, bool, Option<char>)> {
    let mut text = trim(raw);
    let mut highlighted = false;
    if let Some(first) = text.chars().next() {
        if HIGHLIGHT_MARKERS.contains(&first) {
            highlighted = true;
            text = text[first.len_utf8()..].trim_start_matches(' ');
        }
    }
    let mut numbered = false;
    {
        let mut chars = text.chars();
        if let (Some(d), Some(p)) = (chars.next(), chars.next()) {
            if d.is_ascii_digit() && (p == '.' || p == ')') {
                numbered = true;
                text = chars.as_str().trim_start_matches(' ');
            }
        }
    }
    let mut hotkey = None;
    // "[a] Trust this workspace" / "(a) Trust this workspace"
    {
        let chars: Vec<char> = text.chars().take(3).collect();
        if text.chars().count() > 4 && chars.len() == 3 {
            let (open, key, close) = (chars[0], chars[1], chars[2]);
            let matching = (open == '[' && close == ']') || (open == '(' && close == ')');
            if matching && key.is_alphabetic() {
                hotkey = key.to_lowercase().next();
                let skip: usize = chars.iter().map(|c| c.len_utf8()).sum();
                text = text[skip..].trim_start_matches(' ');
            }
        }
    }
    let label = trim(text);
    if label.is_empty() || label.chars().count() > 90 {
        return None;
    }
    let key = label.to_lowercase();
    let known = KNOWN_LABELS.contains(&key.as_str()) || key.starts_with("update now");
    if !(known || (numbered && (highlighted || label.chars().count() <= 60))) {
        return None;
    }
    Some((label.to_string(), highlighted, hotkey))
}

/// The interstitial at the bottom of `lines`, if one is up: its phrase, then 2–6 options that end
/// the screen (a hint line or two may follow). Prose mentioning the words, or a conversation that
/// quotes such a screen with the agent's input box below, is not one.
pub fn detect(lines: &[&str]) -> Option<Interstitial> {
    let start = lines.len().saturating_sub(SCREEN_LINES);
    let lines = &lines[start..];
    let lowered: Vec<String> = lines.iter().map(|l| l.to_lowercase()).collect();

    let (detail, phrase_line) = PHRASES.iter().find_map(|(detail, words)| {
        lowered
            .iter()
            .position(|line| words.iter().any(|w| line.contains(w)))
            .map(|i| (*detail, i))
    })?;
    // The words in the conversation above a question about something else.
    if super::permission::dialog(lines).is_some_and(|d| d.first_line > phrase_line) {
        return None;
    }

    let is_cursor = lowered
        .iter()
        .any(|l| l.contains("workspace trust required"));
    let mut options = Vec::new();
    let mut option_lines = Vec::new();
    let mut highlighted = None;
    for (index, line) in lines.iter().enumerate().skip(phrase_line) {
        if let Some((label, is_highlighted, hotkey)) = parse_option(line) {
            let key = label.to_lowercase();
            let hotkey = if is_cursor {
                hotkey.or(match key.as_str() {
                    "trust this workspace" => Some('a'),
                    "trust this workspace, but don't enable all mcp servers" => Some('w'),
                    "quit" => Some('q'),
                    _ => None,
                })
            } else {
                hotkey
            };
            options.push(InterstitialOption { label, hotkey });
            option_lines.push(index);
            if is_highlighted {
                highlighted = Some(options.len() - 1);
            }
        }
    }
    if !(2..=6).contains(&options.len()) {
        return None;
    }
    let last = *option_lines.last()?;
    if lines.len() - 1 - last > 6 {
        return None;
    }
    Some(Interstitial {
        detail,
        message: trim(lines[phrase_line])
            .trim_start_matches(|c: char| !c.is_alphanumeric())
            .to_string(),
        options,
        highlighted,
    })
}
