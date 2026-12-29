//! Title text rules shared by every agent: spinners and dingbats agents put before a title, the
//! Codex title's `·`/`|`/`—` segments and the thread id it shows, and the one-line, length-capped
//! form a tab shows. Ported from Fugue's `AgentTitleNormalizer` (Swift) with the same behaviour.

/// Spinners and marks agents put around a title (Claude Code's `✳`, Codex's braille spinner, `·`).
const SPINNER_DINGBATS: &str = "✢✳✶✻✽◐◓◑◒·•⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏";
const CLAUDE_DINGBAT_PREFIXES: [&str; 5] = ["✳", "✢", "✶", "✻", "✽"];
/// Codex title segments that name no conversation (the product, an activity word).
const CODEX_ACTIVITY_OR_GENERIC_WORDS: &[&str] = &[
    "codex",
    "openai codex",
    "trae",
    "traex",
    "trae cli",
    "trae-cli",
    "trae-agent",
    "idle",
    "working",
    "running",
    "thinking",
    "waiting",
    "done",
    "paused",
    "ready",
    "error",
    "active",
    "busy",
];

fn is_space_or_control(c: char) -> bool {
    c.is_whitespace() || c.is_control()
}

fn is_spinner(c: char) -> bool {
    SPINNER_DINGBATS.contains(c)
}

/// Whether a title starts with one of Claude Code's dingbats (`✳ Fix the tests`, a lone `✻`).
pub fn has_claude_dingbat_prefix(text: &str) -> bool {
    let trimmed = text.trim_matches(|c: char| c == ' ' || c == '\t');
    CLAUDE_DINGBAT_PREFIXES
        .iter()
        .any(|p| trimmed == *p || trimmed.starts_with(&format!("{p} ")))
}

/// Runs of whitespace and control characters as one space, none at either end.
pub fn collapse_whitespace(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut pending_space = false;
    for c in text.chars() {
        if is_space_or_control(c) {
            if !out.is_empty() {
                pending_space = true;
            }
        } else {
            if pending_space {
                out.push(' ');
                pending_space = false;
            }
            out.push(c);
        }
    }
    out
}

/// At most `max_length` characters: longer text keeps `max_length - 1` and ends with `…`.
pub fn truncate(text: &str, max_length: usize) -> String {
    if max_length <= 1 || text.chars().count() <= max_length {
        return text.to_string();
    }
    let prefix: String = text.chars().take(max_length - 1).collect();
    format!("{}…", prefix.trim_matches(|c: char| c == ' ' || c == '\t'))
}

fn strip_leading_spinners_and_spaces(text: &str) -> &str {
    text.trim_start_matches(|c: char| is_space_or_control(c) || is_spinner(c))
}

fn strip_edge_spinners_and_spaces(text: &str) -> &str {
    text.trim_matches(|c: char| is_space_or_control(c) || is_spinner(c))
}

/// A title on one line, capped; None when it is blank.
pub fn normalized_single_line_title(raw: &str, max_length: usize) -> Option<String> {
    let single = collapse_whitespace(raw);
    if single.is_empty() {
        None
    } else {
        Some(truncate(&single, max_length))
    }
}

/// The first line of a preview that reads as a title: not a plan-review marker, markup, an
/// automation marker or a lone slash command.
pub fn normalized_preview_line(raw: &str, max_length: usize) -> Option<String> {
    for line in raw.split(['\n', '\r']) {
        let clean = collapse_whitespace(line);
        if clean.is_empty()
            || clean.starts_with("[plan review]")
            || clean.starts_with('<')
            || clean.starts_with("--NATIVE-AUTOMATION--")
            || (clean.starts_with('/') && !clean.contains(' '))
        {
            continue;
        }
        return Some(truncate(&clean, max_length));
    }
    None
}

/// Claude Code's title without its dingbat; `Claude Code` for an empty or product-only title.
pub fn sanitized_claude_title(raw: &str) -> String {
    truncate(&claude_title_text(raw), 80)
}

/// Clean title before the frontend applies its grapheme or layout limit.
pub fn claude_title_text(raw: &str) -> String {
    let single = collapse_whitespace(strip_leading_spinners_and_spaces(raw));
    let lower = single.to_lowercase();
    if single.is_empty() || lower == "claude" || lower == "claude code" {
        return "Claude Code".to_string();
    }
    single
}

/// ConPTY can announce the executable's path before the application writes
/// its first OSC title. Match the leaf, even under a directory with spaces.
/// Keep prose mentioning an executable and paths to other programs intact.
pub fn is_executable_title(raw: &str, program: &str) -> bool {
    fn leaf(value: &str) -> &str {
        value.rsplit(['/', '\\']).next().unwrap_or_default()
    }
    fn stem(name: &str) -> Option<&str> {
        let split = name.len().checked_sub(4)?;
        name.get(split..)?.eq_ignore_ascii_case(".exe").then(|| &name[..split])
    }
    let text = raw.trim();
    let path = text.strip_prefix('"').and_then(|s| s.strip_suffix('"')).unwrap_or(text);
    let Some(name) = stem(leaf(path)) else { return false };
    if name.is_empty() || path.contains(['\n', '\r', '"']) {
        return false;
    }
    if path.contains(['/', '\\']) && !path.starts_with(['/', '\\'])
        && !matches!(path.as_bytes(), [drive, b':', b'/' | b'\\', ..] if drive.is_ascii_alphabetic())
    {
        return false;
    }
    let program = leaf(program.trim().trim_matches('"'));
    name.eq_ignore_ascii_case(stem(program).unwrap_or(program))
}

/// The parts of a Codex/TRAE title: Codex joins the items of `[tui] terminal_title` (activity,
/// thread name, project, thread id, …) with " | ".
pub fn split_codex_segments(raw: &str) -> Vec<String> {
    let mut parts = vec![raw.to_string()];
    for separator in [" · ", " | ", " — "] {
        parts = parts
            .iter()
            .flat_map(|p| p.split(separator).map(String::from).collect::<Vec<_>>())
            .collect();
    }
    parts
}

fn is_hex(b: u8) -> bool {
    b.is_ascii_hexdigit()
}

fn is_uuid36_bytes(bytes: &[u8]) -> bool {
    bytes.len() == 36
        && bytes.iter().enumerate().all(|(i, &b)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                b == b'-'
            } else {
                is_hex(b)
            }
        })
}

/// A whole 36-character thread/conversation id.
pub fn is_uuid36(text: &str) -> bool {
    is_uuid36_bytes(text.as_bytes())
}

/// The first whole id in a text that is not part of a longer hex run.
pub fn extract_uuid36(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    if bytes.len() < 36 {
        return None;
    }
    for start in 0..=(bytes.len() - 36) {
        if start > 0 && is_hex(bytes[start - 1]) {
            continue;
        }
        let end = start + 36;
        if end < bytes.len() && is_hex(bytes[end]) {
            continue;
        }
        if is_uuid36_bytes(&bytes[start..end]) {
            return std::str::from_utf8(&bytes[start..end])
                .ok()
                .map(String::from);
        }
    }
    None
}

/// A thread id Codex cut short for a title (`01a24b98-088d-7c7b-84ac-56aa7...`): a new
/// conversation, not a name.
pub fn is_shortened_uuid(text: &str) -> bool {
    let body = text.trim_matches(|c| c == '.' || c == '…');
    let body_len = body.chars().count();
    if body_len < 18 || body_len >= 36 || body_len >= text.chars().count() {
        return false;
    }
    // 8-4-4, then optionally -0..4, then optionally -0..12, all hex.
    let groups: Vec<&str> = body.split('-').collect();
    let limits = [(8, 8), (4, 4), (4, 4), (0, 4), (0, 12)];
    if groups.len() < 3 || groups.len() > 5 {
        return false;
    }
    groups.iter().enumerate().all(|(i, g)| {
        let (min, max) = limits[i];
        g.len() >= min && g.len() <= max && g.bytes().all(is_hex)
    })
}

/// The thread id Codex shows in its title, whole or cut short
/// (`… | build-tools-platform | 01a25e98-f090-7c9c-bb16-d264e...`), lowercased: the start of the
/// id of the conversation this Codex runs. None when the title shows none.
pub fn codex_thread_id_prefix(title: &str) -> Option<String> {
    if let Some(full) = extract_uuid36(title) {
        return Some(full.to_lowercase());
    }
    for segment in split_codex_segments(title) {
        let clean = collapse_whitespace(strip_edge_spinners_and_spaces(&segment));
        if is_shortened_uuid(&clean) {
            return Some(clean.trim_matches(|c| c == '.' || c == '…').to_lowercase());
        }
    }
    None
}

/// Whether a thread found by correlating the Codex process with the threads its app-server holds
/// can be this Codex's: its id must start as the title shows. The app-server holds the threads of
/// every Codex in the folder, and a new conversation with nothing written yet otherwise matched
/// another tab's busy thread and took its title (Fugue 22cc2a6).
pub fn codex_title_admits_thread(thread_id: &str, osc_title: &str) -> bool {
    match codex_thread_id_prefix(osc_title) {
        Some(prefix) => thread_id.to_lowercase().starts_with(&prefix),
        None => true,
    }
}

/// `path` with the home folder as `~`.
pub fn abbreviated_path(path: &str, home: &str) -> String {
    if !home.is_empty() && home != "/" {
        if path == home {
            return "~".to_string();
        }
        if let Some(rest) = path.strip_prefix(home) {
            if rest.starts_with('/') || rest.starts_with('\\') {
                return format!("~{rest}");
            }
        }
    }
    path.to_string()
}

fn last_path_component(path: &str) -> &str {
    let trimmed = path.trim_end_matches(['/', '\\']);
    if trimmed.is_empty() {
        return if path.is_empty() { "" } else { "/" };
    }
    trimmed.rsplit(['/', '\\']).next().unwrap_or(trimmed)
}

/// The conversation name in a Codex/TRAE title: the first segment that is not a spinner, an id,
/// an activity word, the folder's name or path. `fallback` when none is.
pub fn sanitized_codex_osc_title(raw: &str, cwd: &str, home: &str, fallback: &str) -> String {
    codex_title_text(raw, cwd, &abbreviated_path(cwd, home))
        .map_or_else(|| fallback.to_owned(), |title| truncate(&title, 80))
}

/// Extract the conversation text without truncating it. A remote client
/// can supply the directory as abbreviated using the host's home aliases.
pub fn codex_title_text(raw: &str, cwd: &str, abbreviated: &str) -> Option<String> {
    let project = last_path_component(cwd);
    for segment in split_codex_segments(raw) {
        let clean = collapse_whitespace(strip_edge_spinners_and_spaces(&segment));
        if clean.is_empty() || is_uuid36(&clean) || is_shortened_uuid(&clean) {
            continue;
        }
        let key = clean.trim_matches(|c| c == '.' || c == '…').to_lowercase();
        if CODEX_ACTIVITY_OR_GENERIC_WORDS.contains(&key.as_str()) {
            continue;
        }
        if !project.is_empty() && project != "/" && clean.to_lowercase() == project.to_lowercase() {
            continue;
        }
        if clean == abbreviated || clean == cwd {
            continue;
        }
        return Some(clean);
    }
    None
}

/// Whether Antigravity's title is only its product name.
pub fn is_generic_antigravity_title(value: &str) -> bool {
    let lower = value.trim().to_lowercase();
    lower.is_empty() || lower == "agy" || lower == "antigravity"
}

/// Whether a title names only the agent (its id, product name or command), not a conversation.
pub fn is_generic_agent_title(value: &str, agent: &str) -> bool {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return true;
    }
    let lower = trimmed.to_lowercase();
    if lower == agent {
        return true;
    }
    match agent {
        "claude" => sanitized_claude_title(trimmed).eq_ignore_ascii_case("Claude Code"),
        "codex" => lower == "codex" || lower == "openai codex",
        "traex" => {
            ["trae", "traex", "trae cli", "trae-cli", "trae-agent"].contains(&lower.as_str())
        }
        "agy" => is_generic_antigravity_title(trimmed),
        "cursor" => [
            "cursor",
            "cursor-agent",
            "cursor cli",
            "cursor agent",
            "agent",
            // Cursor's CLI titles itself "Grok Build".
            "grok build",
        ]
        .contains(&lower.as_str()),
        "gemini" => lower == "gemini" || lower == "gemini cli",
        "grok" => lower == "grok",
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn claude_titles_lose_their_dingbat_and_product_only_titles_read_claude_code() {
        assert_eq!(
            sanitized_claude_title("✳ 移动端首页加载优化"),
            "移动端首页加载优化"
        );
        assert_eq!(
            sanitized_claude_title("✢ 移动端首页加载优化"),
            "移动端首页加载优化"
        );
        assert_eq!(
            sanitized_claude_title("✻  Fix\n the   tests"),
            "Fix the tests"
        );
        assert_eq!(sanitized_claude_title("✳ Claude Code"), "Claude Code");
        assert_eq!(sanitized_claude_title(""), "Claude Code");
        assert!(has_claude_dingbat_prefix("✳ Fix"));
        assert!(has_claude_dingbat_prefix("✻"));
        assert!(!has_claude_dingbat_prefix("✳Fix"));
        let long = "x".repeat(100);
        let cut = sanitized_claude_title(&long);
        assert_eq!(cut.chars().count(), 80);
        assert!(cut.ends_with('…'));
    }

    #[test]
    fn conpty_executable_titles_match_the_program_only() {
        for raw in [r"C:\Program Files\OpenAI\Codex.EXE", r#""D:\开发 工具\codex.exe""#,
                    r"\\host\bin\codex.exe", "C:/bin/codex.exe", "codex.exe"] {
            assert!(is_executable_title(raw, "codex"), "{raw}");
            assert!(is_executable_title(raw, r"C:\Tools\CODEX.exe"));
        }
        for raw in [r"Inspect C:\Tools\codex.exe", r"C:\bin\other.exe", "Review codex.exe",
                    "Codex — tests", "中文标题", "codex.exe | bug fix", "C:/src/codex"] {
            assert!(!is_executable_title(raw, "codex"), "{raw}");
        }
    }

    #[test]
    fn codex_titles_skip_spinners_ids_activity_words_and_the_folder() {
        let home = "/Users/u";
        assert_eq!(
            sanitized_codex_osc_title(
                "⠼ 分析 build 脚本并配置默认模型 | build-tools-platform | 01a25e90-e1ef-76d4-a517-06ba8...",
                "/Users/u/repos/build-tools-platform",
                home,
                "Codex"
            ),
            "分析 build 脚本并配置默认模型"
        );
        assert_eq!(
            sanitized_codex_osc_title(
                "Working · ~/repos/x · Fix login",
                "/Users/u/repos/x",
                home,
                "Codex"
            ),
            "Fix login"
        );
        assert_eq!(
            sanitized_codex_osc_title(
                "build-tools-platform | 01a25e98-f090-7c9c-bb16-d264e...",
                "/tmp/build-tools-platform",
                home,
                "Codex"
            ),
            "Codex"
        );
        assert_eq!(
            sanitized_codex_osc_title("TRAE CLI", "/tmp/a", home, "TRAE"),
            "TRAE"
        );
        assert_eq!(
            sanitized_codex_osc_title(
                "Codex | 01A25E98-F090-7C9C-BB16-D264E1234567",
                "/tmp/a",
                home,
                "Codex"
            ),
            "Codex"
        );
    }

    /// Fugue 22cc2a6: two Codex tabs in one folder; the new conversation must not take the busy
    /// tab's thread, so a correlated thread has to start with the id the title shows.
    #[test]
    fn codex_title_thread_id_prefix_rejects_another_tabs_thread() {
        let new_tab = "build-tools-platform | 01a25e98-f090-7c9c-bb16-d264e...";
        let busy_tab =
            "⠼ 分析 build 脚本并配置默认模型 | build-tools-platform | 01a25e90-e1ef-76d4-a517-06ba8...";
        assert_eq!(
            codex_thread_id_prefix(new_tab).as_deref(),
            Some("01a25e98-f090-7c9c-bb16-d264e")
        );
        assert_eq!(
            codex_thread_id_prefix(busy_tab).as_deref(),
            Some("01a25e90-e1ef-76d4-a517-06ba8")
        );
        assert_eq!(
            codex_thread_id_prefix("Codex | 01A25E98-F090-7C9C-BB16-D264E1234567").as_deref(),
            Some("01a25e98-f090-7c9c-bb16-d264e1234567")
        );
        assert_eq!(
            codex_thread_id_prefix("分析 build 脚本 | build-tools-platform"),
            None
        );

        let busy_thread = "01a25e90-e1ef-76d4-a517-06ba8aaaaaaa";
        let new_thread = "01a25e98-f090-7c9c-bb16-d264ebbbbbbb";
        // A different thread sharing the first group is still another thread.
        let sibling = "01a25e98-7247-7000-8000-000000000000";
        assert!(!codex_title_admits_thread(busy_thread, new_tab));
        assert!(!codex_title_admits_thread(sibling, new_tab));
        assert!(codex_title_admits_thread(new_thread, new_tab));
        assert!(codex_title_admits_thread(
            &new_thread.to_uppercase(),
            new_tab
        ));
        assert!(codex_title_admits_thread(
            busy_thread,
            "分析 build 脚本 | build-tools-platform"
        ));
    }

    #[test]
    fn shortened_and_whole_ids() {
        assert!(is_shortened_uuid("01a24b98-088d-7c7b-84ac-56aa7..."));
        assert!(is_shortened_uuid("01a24b98-088d-7c7b…"));
        assert!(
            !is_shortened_uuid("01a24b98-088d-7c7b-84ac-56aa7"),
            "no ellipsis: not cut"
        );
        assert!(!is_shortened_uuid("01a24b98-088d..."), "too short");
        assert!(!is_shortened_uuid("hello-world-this-is..."));
        assert!(is_uuid36("01a25e98-f090-7c9c-bb16-d264e1234567"));
        assert_eq!(
            extract_uuid36("x 01a25e98-f090-7c9c-bb16-d264e1234567 y").as_deref(),
            Some("01a25e98-f090-7c9c-bb16-d264e1234567")
        );
        assert_eq!(
            extract_uuid36("a01a25e98-f090-7c9c-bb16-d264e1234567"),
            None
        );
    }

    #[test]
    fn previews_and_generic_titles() {
        assert_eq!(
            normalized_preview_line("<context>\n/clear\n  Fix   the bug \nmore", 48).as_deref(),
            Some("Fix the bug")
        );
        assert_eq!(normalized_single_line_title("  \n ", 80), None);
        assert!(is_generic_agent_title("✳ Claude Code", "claude"));
        assert!(is_generic_agent_title("OpenAI Codex", "codex"));
        assert!(is_generic_agent_title("TRAE CLI", "traex"));
        assert!(is_generic_agent_title("agy", "agy"));
        assert!(is_generic_agent_title("Grok Build", "cursor"), "Cursor's CLI calls itself Grok Build");
        assert!(!is_generic_agent_title("Grok Build", "grok"));
        assert!(!is_generic_agent_title("Fix the tests", "claude"));
    }
}
