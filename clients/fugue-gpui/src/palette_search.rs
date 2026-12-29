//! Ranking and highlights follow Sources/Fugue/PaletteSearch.swift.
use crate::language::{search_key, Language};
use std::ops::Range;
use unicode_segmentation::UnicodeSegmentation;

pub(crate) fn title_len(text: &str) -> usize {
    text.graphemes(true).count()
}

pub fn score(title: &str, keywords: &str, query: &str) -> Option<usize> {
    score_folded(title, keywords, &search_key(query))
}

pub(crate) fn score_folded(title: &str, keywords: &str, query: &str) -> Option<usize> {
    let title = search_key(title);
    let keywords = search_key(keywords);
    let mut total = 0;
    for token in query.split_whitespace() {
        total += if title.starts_with(token) {
            0
        } else if title
            .split(|c: char| !c.is_alphanumeric())
            .any(|w| w.starts_with(token))
        {
            1
        } else if title.contains(token) {
            2
        } else if keywords.split_whitespace().any(|w| w.starts_with(token)) {
            3
        } else if keywords.contains(token) {
            4
        } else {
            let mut chars = title.graphemes(true);
            if !token.graphemes(true).all(|c| chars.any(|t| t == c)) {
                return None;
            }
            5
        };
    }
    Some(total)
}

pub fn highlights(title: &str, query: &str) -> Vec<Range<usize>> {
    let mut spans = vec![];
    if query.trim().is_empty() {
        return spans;
    }
    // GPUI consumes byte ranges in the original title. Folding may expand
    // a character or compose multiple scalars into a single accent.
    let folded = search_key(title);
    let mut edges = Vec::new();
    let mut word_start = true;
    for ((offset, grapheme), (pos, _)) in title
        .grapheme_indices(true)
        .zip(folded.grapheme_indices(true))
    {
        edges.push((pos, offset, word_start));
        word_start = !grapheme.chars().next().is_some_and(char::is_alphanumeric);
    }
    edges.push((folded.len(), title.len(), false));
    for word in search_key(query)
        .split_whitespace()
        .filter(|word| title_len(word) >= 2)
    {
        let mut best = None;
        for &(pos, start, boundary) in &edges {
            if !folded[pos..].starts_with(word) {
                continue;
            }
            let Ok(end) = edges.binary_search_by_key(&(pos + word.len()), |edge| edge.0) else {
                continue;
            };
            let range = start..edges[end].1;
            if boundary {
                best = Some(range);
                break;
            }
            best.get_or_insert(range);
        }
        if let Some(range) = best {
            spans.push(range)
        }
    }
    spans.sort_by_key(|r| r.start);
    let mut merged: Vec<Range<usize>> = vec![];
    for r in spans {
        if let Some(prev) = merged.last_mut().filter(|p| r.start <= p.end) {
            prev.end = prev.end.max(r.end);
        } else {
            merged.push(r)
        }
    }
    merged
}

#[test]
fn matches_words_aliases_and_subsequences() {
    assert_eq!(score("Split Pane Right", "", "right sp"), Some(1));
    assert_eq!(score("Change Theme", "", "theme cha"), Some(1));
    assert_eq!(score("New Tab", "shell", "tab she"), Some(4));
    assert_eq!(score("New Tab", "shell", "hell"), Some(4));
    assert_eq!(score("Add Remote Host", "", "rmt"), Some(5));
    assert_eq!(score("New Tab", "", "zq"), None);
    assert_eq!(score("更改主题", "Change Theme", "theme 更改"), Some(3));
}
#[test]
fn canonical_search_ranks_and_marks_the_original_graphemes() {
    let original = "Cafe\u{301} 🧑‍💻 Déploiement";
    assert_eq!(title_len("Cafe\u{301} 🧑‍💻"), 6);
    assert_eq!(score(original, "", "CAFÉ dépl"), Some(1));
    assert_eq!(score("Café", "", "cafe\u{301}"), Some(0));
    assert_eq!(score("New", "Café", "cafe\u{301}"), Some(3));
    assert_eq!(score("Project 🧑‍💻", "", "p💻"), None);
    let parts = highlights(original, "café de\u{301}pl");
    assert_eq!(&original[parts[0].clone()], "Cafe\u{301}");
    assert_eq!(&original[parts[1].clone()], "Dépl");
    assert!(highlights(original, "e\u{301} 🧑‍💻").is_empty());
    let expanded = "İstanbul 窗格";
    let ranges = highlights(expanded, "i\u{307}s 窗格");
    assert_eq!(&expanded[ranges[0].clone()], "İs");
    assert_eq!(&expanded[ranges[1].clone()], "窗格");
}

#[test]
fn highlights_word_starts_and_merges_matches() {
    assert_eq!(highlights("Change Theme", "Change T"), vec![0..6]);
    assert_eq!(
        highlights("Change Theme", "the cha ange"),
        vec![0..6, 7..10]
    );
    assert_eq!(highlights("reset set", "set"), vec![6..9]);
    assert_eq!(highlights("更改字体", "字体 更改"), vec![0..12]);
}

/// The individual aliases in CommandPaletteView are translated separately
/// from the pin's shared PaletteKeywords entry.
pub(crate) fn aliases(
    command: crate::chrome::AppCommand,
    title: &str,
    language: Language,
) -> String {
    use crate::chrome::AppCommand::*;
    let extra: &[&str] = match command {
        RenameSession => &["Rename Workspace"],
        NewSessionOnHost => &[
            "new", "session", "create", "add", "host", "remote", "server", "machine", "choose",
            "新建", "会话", "远程", "主机", "ssh",
        ],
        NewLocalSession => &["new", "session", "local", "this pc", "本机", "本地"],
        AddRemoteHost => &[
            "host", "remote", "add", "server", "machine", "url", "http", "https", "ssh", "connect",
        ],
        EditRemoteHost => &[
            "edit",
            "rename",
            "host",
            "remote",
            "server",
            "machine",
            "label",
            "name",
            "编辑",
            "改名",
            "重命名",
            "远程主机",
        ],
        ServerSettings => &["Server", "Settings"],
        ManageRemoteHosts => &["Remote Hosts", "SSH", "Settings"],
        AgentRelay => &[
            "handoff",
            "relay",
            "t3code",
            "claude",
            "codex",
            "traex",
            "trae",
            "agy",
            "antigravity",
            "cursor",
            "agent",
            "fusion",
        ],
        MigrateGhosttyTheme => &["ghostty", "import"],
        _ => &[],
    };
    let mut aliases = String::new();
    let chinese = language.is_chinese();
    for word in extra
        .iter()
        .copied()
        .chain([keywords(command)])
        .filter(|w| !w.is_empty())
    {
        aliases.push_str(word);
        aliases.push(' ');
        if chinese {
            let translated = language.text(word);
            if translated != word {
                aliases.push_str(translated);
                aliases.push(' ');
            }
        }
    }
    if chinese {
        aliases.push_str(title);
    }
    aliases
}

pub fn keywords(command: crate::chrome::AppCommand) -> &'static str {
    use crate::chrome::AppCommand::*;
    use std::{collections::HashMap, sync::LazyLock};
    // Use the same pin-keyed catalog as the AppKit client.
    static TABLE: LazyLock<HashMap<&str, &str>> = LazyLock::new(|| {
        include_str!("../../../Sources/Fugue/PaletteKeywords.swift")
            .lines()
            .filter_map(|line| {
                line.trim()
                    .trim_end_matches(',')
                    .strip_prefix('"')?
                    .strip_suffix('"')?
                    .split_once("\": \"")
            })
            .collect()
    });
    if matches!(
        command,
        Preference(crate::palette_options::Setting::AppIconVisibility)
    ) {
        return "show app icon dock menu bar status item hide taskbar tray 任务栏 托盘";
    }
    TABLE.get(pin_key(command)).copied().unwrap_or("")
}

pub fn pin_key(command: crate::chrome::AppCommand) -> &'static str {
    use crate::chrome::AppCommand::*;
    match command {
        OpenOnboarding => "openOnboarding",
        GrantPermissions => "grantPermissions",
        InstallAgents => "installAgents",
        ShowActivityBySession => "showActivityBySession",
        ShowActivityByPriority => "showActivityByPriority",
        WebShell(crate::chrome::WebCommand::Copy) => "copyWebShellURL",
        WebShell(crate::chrome::WebCommand::CopyTab) => "copyWebShellTabLink",
        WebShell(crate::chrome::WebCommand::Browser) => "openWebShellInBrowser",
        WebShell(crate::chrome::WebCommand::Settings) => "openWebShellSettings",
        WebShell(crate::chrome::WebCommand::Rotate) => "rotateWebShellURL",
        WebShell(crate::chrome::WebCommand::SetEnabled(_)) => "toggleWebShell",
        Preference(page) => page.pin(),
        TogglePreference(item) => item.pin(),
        AddRemoteHost => "addRemoteHost",
        EditRemoteHost => "editRemoteHost",
        ServerSettings => "serverSettings",
        ManageRemoteHosts => "manageRemoteHosts",
        NewLocalSession => "newLocalSession",
        MoveTabTo => "moveTabTo",
        TabStyleLeft => "tabStyle.left",
        TabStyleRight => "tabStyle.right",
        TabStyleAbove => "tabStyle.above",
        FocusTabFilter => "filterSidebar",
        CheckForUpdates => "checkForUpdates",
        UpdateServer => "updateServer",
        AboutFugue => "aboutFugue",
        TogglePaneBorder => "toggleActiveBorder",
        ToggleFocusFollowsMouse => "toggleFocusFollowsMouse",
        ToggleAutobalance => "autobalanceSplits",
        TogglePreserveWidth => "togglePreserveWidth",
        ToggleKeepRunning => "toggleKeepRunningAfterLastWindowClosed",
        ToggleShowWindowOnLaunch => "toggleShowWindowOnLaunch",
        JumpPrompt(true) => "jumpToPreviousPrompt",
        JumpPrompt(false) => "jumpToNextPrompt",
        ScrollPage(true) => "scrollFocusedPageUp",
        ScrollPage(false) => "scrollFocusedPageDown",
        ToggleSmoothResizing => "toggleSmoothResizing",
        InsertPath => "insertPath",
        ToggleRestoreSessions => "toggleRestoreSessions",
        ToggleRecentPaths => "toggleRecentPaths",
        ToggleGeneratedTitles => "toggleGeneratedTitles",
        ToggleKeyHints => "toggleKeyHints",
        ToggleSmoothScrolling => "toggleSmoothScrolling",
        ToggleCopyAnimation => "toggleCopyAnimation",
        SelectAll => "selectAllInPane",
        ToggleTrackpadGestures => "toggleTrackpadGestures",
        ToggleMatchBackgrounds => "toggleMatchBackgrounds",
        TogglePaneHeaders => "toggleSplitHeaders",
        ToggleCursorShaders => "toggleCursorShaders",
        ToggleTextContrast => "toggleTextContrast",
        ComfortablePanes => "paneStyle.comfortable",
        CompactPanes => "paneStyle.compact",
        MigrateGhosttyTheme => "migrateGhosttyTheme",
        ImportThemeFile => "importThemeFile",
        SetColorScheme(None) => "colorScheme.auto",
        SetColorScheme(Some(false)) => "colorScheme.light",
        SetColorScheme(Some(true)) => "colorScheme.dark",
        ChangeTheme => "subpage.theme",
        ChangeThemeFor(true) => "choice.darkTheme",
        ChangeThemeFor(false) => "choice.lightTheme",
        CursorBlink => "choice.blinkInterval",
        SetFontSize => "choice.fontSize",
        CopyConfigurationPath => "copyConfigurationPath",
        ReloadConfiguration => "reloadConfiguration",
        ChangeShortcut => "changeShortcut",
        RenameSession => "renameWorkspace",
        RenameTab => "renameTab",
        RenamePane => "renamePane",
        ChangeStatus(status) => match status {
            crate::notifications::Status::Working => "status.working",
            crate::notifications::Status::Blocked => "status.blocked",
            crate::notifications::Status::Error => "status.error",
            crate::notifications::Status::Done => "status.done",
        },
        _ => crate::shortcuts::ACTIONS
            .iter()
            .find(|a| a.command == command)
            .map_or("", |a| a.id),
    }
}
