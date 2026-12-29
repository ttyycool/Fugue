//! Screen detectors over real screens: `tests/fixtures/screens/*.txt` are the screens Fugue's and
//! Deck's Swift tests hold (captured from the agents, or put together from their strings; each
//! case names its `source`), and `cases.json` says what each detector must find in them.
//!
//! `fired` is the exact list of detectors that find something (so a detector firing where it
//! must not fails too); `facts` (a subset of [`ScreenFacts`]'s JSON) and `cursor` (a subset of the
//! [`CursorObservation`]'s JSON) are checked field by field.

use fugue_agents::facts::{CursorObservation, ScreenFacts};
use fugue_agents::screen::{self, claude, cursor, interstitial, permission, ScreenConfig};
use fugue_protocol::{AgentId, BlockedKind};
use serde_json::Value;
use std::path::Path;

fn dir() -> std::path::PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/screens")
}

fn screen(name: &str) -> String {
    std::fs::read_to_string(dir().join(name)).unwrap_or_else(|e| panic!("{name}: {e}"))
}

fn lines(text: &str) -> Vec<&str> {
    screen::screen_lines(text)
}

#[test]
fn screen_fixtures() {
    let manifest: Value =
        serde_json::from_str(&std::fs::read_to_string(dir().join("cases.json")).unwrap()).unwrap();
    let cases = manifest["cases"].as_array().unwrap();
    let files = std::fs::read_dir(dir())
        .unwrap()
        .filter(|e| {
            e.as_ref()
                .is_ok_and(|e| e.path().extension().is_some_and(|x| x == "txt"))
        })
        .count();
    assert_eq!(files, cases.len(), "every screen has a case");
    assert!(cases.len() >= 40, "the ported screens: {}", cases.len());

    let mut failures = Vec::new();
    for case in cases {
        let file = case["file"].as_str().unwrap();
        let agent = AgentId::from_id(case["agent"].as_str().unwrap());
        let text = screen(file);
        let reading = screen::read_screen(&agent, &text, "", &ScreenConfig::default())
            .unwrap_or_else(|| panic!("{file}: {agent:?} has no detectors"));
        let facts = serde_json::to_value(&reading.facts).unwrap();

        let fired: Vec<String> = serde_json::from_value(case["fired"].clone()).unwrap();
        if reading.facts.fired != fired {
            failures.push(format!(
                "{file}: fired {:?}, expected {fired:?}\n    facts: {facts}\n    cursor: {:?}",
                reading.facts.fired, reading.cursor
            ));
        }
        if let Some(want) = case.get("facts").and_then(Value::as_object) {
            for (key, value) in want {
                if facts.get(key) != Some(value) {
                    failures.push(format!(
                        "{file}: facts.{key} is {:?}, expected {value}",
                        facts.get(key)
                    ));
                }
            }
        }
        if let Some(want) = case.get("cursor").and_then(Value::as_object) {
            let got = serde_json::to_value(&reading.cursor).unwrap();
            for (key, value) in want {
                if got.get(key) != Some(value) {
                    failures.push(format!(
                        "{file}: cursor.{key} is {:?}, expected {value} ({got})",
                        got.get(key)
                    ));
                }
            }
        }
    }
    assert!(
        failures.is_empty(),
        "{} failure(s):\n{}",
        failures.len(),
        failures.join("\n")
    );
    eprintln!("{} screen fixtures passed", cases.len());
}

// What the Swift tests assert beyond the fact itself: the options, the highlight, the heading.

#[test]
fn interstitials_read_their_own_options() {
    let trae = interstitial::detect(&lines(&screen("trae-trust.txt"))).unwrap();
    let labels: Vec<&str> = trae.options.iter().map(|o| o.label.as_str()).collect();
    assert_eq!(labels, ["Yes, continue", "No, quit"]);
    assert_eq!(trae.highlighted, Some(0));
    assert!(trae
        .message
        .starts_with("Do you trust the contents of this directory?"));

    let claude = interstitial::detect(&lines(&screen("claude-trust.txt"))).unwrap();
    let labels: Vec<&str> = claude.options.iter().map(|o| o.label.as_str()).collect();
    assert_eq!(labels, ["No, exit", "Yes, I trust this folder"]);
    assert_eq!(claude.highlighted, Some(0));

    let update = interstitial::detect(&lines(&screen("codex-update.txt"))).unwrap();
    let labels: Vec<&str> = update.options.iter().map(|o| o.label.as_str()).collect();
    assert_eq!(
        labels,
        [
            "Update now (runs `npm install -g @openai/codex`)",
            "Skip",
            "Skip until next version"
        ]
    );

    let hooks = interstitial::detect(&lines(&screen("codex-hooks.txt"))).unwrap();
    assert_eq!(hooks.options.len(), 3);

    let cursor = interstitial::detect(&lines(&screen("cursor-trust-deck.txt"))).unwrap();
    let keys: Vec<Option<char>> = cursor.options.iter().map(|o| o.hotkey).collect();
    assert_eq!(keys, [Some('a'), Some('q')]);
}

#[test]
fn claude_session_dialogs_read_heading_details_and_options() {
    let paused = claude::session_dialog(&lines(&screen("claude-session-paused.txt"))).unwrap();
    assert_eq!(paused.detail, "session_paused");
    assert_eq!(paused.heading, "Session paused");
    assert_eq!(paused.details.as_deref(), Some("[frontier_llm]"));
    assert_eq!(
        paused.options,
        ["Switch to Opus 5", "Edit prompt and retry with Opus 5.5"]
    );
    assert_eq!(paused.highlighted, Some(0));
    assert!(paused.prompt.starts_with(
        "Opus 5.5's safeguards flagged this session. You may be seeing this for the first time: Opus 5.5 is more capable and has stronger safeguards"
    ));
    assert!(!paused.prompt.contains('\n'), "the wrapped lines joined");

    let limit = claude::session_dialog(&lines(&screen("claude-usage-limit.txt"))).unwrap();
    assert_eq!(limit.detail, "choice");
    assert_eq!(limit.prompt, "What do you want to do?");
    assert_eq!(limit.details, None);
    assert_eq!(limit.options.len(), 3);

    let model = claude::session_dialog(&lines(&screen("claude-model-switch.txt"))).unwrap();
    assert_eq!(model.highlighted, Some(1));
}

/// `DeckClaudeSessionDialogTests.testTheInputBoxAndNumberedRepliesAreNotDialogs`.
#[test]
fn the_input_box_and_numbered_replies_are_not_dialogs() {
    let screens = [
        "⏺ Done.\n\n────────────────────\n❯ \n────────────────────\n  ? for shortcuts",
        "⏺ Two ways to fix it:\n  1. Retry the request\n  2. Switch models\n\n────────────────────────────────────────\n❯ 1. retry it\n────────────────────────────────────────\n  ⏵⏵ bypass permissions on (shift+tab to cycle)",
        "────────────────────\n❯ 1. first\n  2. second\n────────────────────\n  ? for shortcuts",
        "────────────────────\nSteps\n  1. Build\n  2. Test\n",
        "Pick one\n❯ 1. Alpha\n  2. Beta\n",
    ];
    for s in screens {
        assert_eq!(claude::session_dialog(&lines(s)), None, "{s}");
        let reading =
            screen::read_screen(&AgentId::Claude, s, "", &ScreenConfig::default()).unwrap();
        assert_eq!(reading.facts, ScreenFacts::default(), "{s}");
    }
}

/// `DeckBackgroundWorkTests.testTheScreenSaysWhenItWaitsOnSubagents`.
#[test]
fn waiting_for_background_agents_is_only_the_spinner_line() {
    assert_eq!(
        claude::waiting_for_background_agents(&["✢ Waiting for 1 background agent to finish"]),
        Some(1)
    );
    assert_eq!(
        claude::waiting_for_background_agents(&[
            "  · Waiting for 1 background agent and 2 dynamic workflows to finish"
        ]),
        Some(1)
    );
    for quoted in [
        "  Issue: \"Waiting for 1 background agent to finish\", or a shell",
        "✻ Waiting for permission",
        "✻ Thinking… (esc to interrupt)",
    ] {
        assert_eq!(
            claude::waiting_for_background_agents(&[quoted]),
            None,
            "{quoted}"
        );
    }
}

/// `DeckClaudeSessionDialogTests.testReadsClaudesRetryLine`: a reply quoting the words is not
/// Claude's status line.
#[test]
fn a_quoted_retry_line_is_not_one() {
    let quoted = "⏺ Done.\nWaiting for API response · will retry in 3s is what it printed\n❯ \n";
    assert_eq!(claude::api_retry(&lines(quoted)), None);
    assert_eq!(
        claude::api_retry(&lines("✻ Thinking… (esc to interrupt)\n❯ \n")),
        None
    );
}

#[test]
fn compacting_is_read_off_the_bottom() {
    let s = "⏺ Long session.\n\n✻ Compacting conversation… (esc to interrupt)\n\n────\n❯ \n────";
    assert!(claude::compacting(&lines(s)));
    let reading = screen::read_screen(&AgentId::Claude, s, "", &ScreenConfig::default()).unwrap();
    assert!(reading.facts.compacting);
    assert_eq!(reading.facts.fired, ["compacting"]);
}

/// `DeckQuotesAndPermissionsTests`: other confirmations keep the generic card; a generic phrase
/// above the agent's input box is conversation, not a question.
#[test]
fn generic_confirmations() {
    let codex = screen::read_screen(
        &AgentId::Codex,
        "Do you trust the files in this folder?\nEnter to confirm",
        "",
        &ScreenConfig::default(),
    )
    .unwrap();
    assert_eq!(
        codex.facts.approval_prompt.as_deref(),
        Some("Do you trust the files in this folder?")
    );
    let yn = screen::read_screen(
        &AgentId::Grok,
        "Run `rm -rf build`?\nApprove? [y/n]",
        "",
        &ScreenConfig::default(),
    )
    .unwrap();
    assert_eq!(yn.facts.approval_prompt.as_deref(), Some("Run `rm -rf build`?\nApprove? [y/n]"));
    // Claude reports natively: its loose phrases are not read, only its numbered dialog.
    let claude = screen::read_screen(
        &AgentId::Claude,
        "Do you trust the files in this folder?\nEnter to confirm",
        "",
        &ScreenConfig::default(),
    )
    .unwrap();
    assert_eq!(claude.facts.approval_prompt, None);
}

#[test]
fn generic_busy_words_for_agents_without_native_reports() {
    let busy = screen::read_screen(
        &AgentId::Grok,
        "> fix it\n\n⠋ Thinking… (esc to interrupt)\n",
        "",
        &ScreenConfig::default(),
    )
    .unwrap();
    assert!(busy.facts.generic_busy);
    let idle = screen::read_screen(
        &AgentId::Grok,
        "> fix it\n\nDone.\n",
        "",
        &ScreenConfig::default(),
    )
    .unwrap();
    assert!(!idle.facts.generic_busy);
    // Agents that report natively do not read busy words.
    let claude = screen::read_screen(
        &AgentId::Claude,
        "✻ Thinking… (esc to interrupt)",
        "",
        &ScreenConfig::default(),
    )
    .unwrap();
    assert!(!claude.facts.generic_busy);
}

/// `CursorAgentTests.testResumeLoadingSpinnerIsNotATurn` and the title fallback.
#[test]
fn cursor_probe_details() {
    assert_eq!(
        cursor::observe(&lines(&screen("cursor-blocked-approval.txt")), ""),
        CursorObservation::Blocked {
            kind: BlockedKind::Permission,
            message: "$ rm -rf /tmp/demo".into()
        }
    );
    assert_eq!(
        cursor::observe(&[], "Chat - ⏳ Working .··"),
        CursorObservation::Working
    );
    assert!(!cursor::is_spinner_status_line("⠀⠞ Loading conversation"));
}

/// A dialog's choices as on screen: what a client offers, and which one is highlighted.
#[test]
fn permission_dialogs_read_their_own_options() {
    let dialog = |name: &str| permission::dialog(&lines(&screen(name))).unwrap_or_else(|| panic!("{name}"));

    let codex = dialog("codex-approve-command.txt");
    assert_eq!(codex.question.as_deref(), Some("Would you like to run the following command?"));
    assert_eq!(
        codex.options,
        [
            "Yes, proceed (y)",
            "Yes, and don't ask again for commands that start with `make fetch` (p)",
            "No, and tell Codex what to do differently (esc)",
        ]
    );
    assert_eq!(codex.highlighted, 0);
    assert!(codex.asks_permission);

    let narrow = dialog("claude-edit-narrow.txt");
    assert_eq!(narrow.question.as_deref(), Some("Do you want to make this edit to settings.rs?"));
    assert_eq!(narrow.options[1], "Yes, allow all edits during this session (shift+tab)");
    assert_eq!(narrow.about.len(), 6, "{:?}", narrow.about);

    let cursor = dialog("cursor-run-command.txt");
    assert_eq!(cursor.options.len(), 4);
    assert_eq!(cursor.options[3], "Skip & tell the agent what to do instead (esc or n)");

    // The user moved the highlight in the terminal.
    let moved = screen("codex-approve-command.txt").replace("› 1.", "  1.").replace("  3. No", "› 3. No");
    assert_eq!(permission::dialog(&lines(&moved)).unwrap().highlighted, 2);
}

/// Choices that ask nothing: a list the user opened, an answer, a prompt being written.
#[test]
fn lists_and_drafts_are_not_permission_dialogs() {
    let rule = "─".repeat(40);
    let screens = [
        screen("trae-model-picker.txt"),
        screen("codex-model-picker.txt"),
        // /permissions: choices that start with other words.
        "  Update Model Permissions\n\n› 1. Read Only (current)  Can read files\n  2. Full Access          Can edit files\n\n  Press enter to confirm or esc to go back\n".into(),
        "• Do you want me to go on?\n  1. Yes, with the tests\n  2. No, stop here\n\n› \n\n  ? for shortcuts\n".into(),
        "• Which way?\n\n› yes, do the first\n  no need for the second\n\n  100% context left\n".into(),
        "• Which way?\n\n› 1. yes, do the first\n  2. no need for the second\n\n  100% context left\n".into(),
        format!("● Do you want to proceed?\n{rule}\n❯ 1. yes\n  2. no\n{rule}\n  ? for shortcuts\n"),
        // An answer that names the options, the agent's input box under it.
        format!("● It asks:\n  Would you like to run the following command?\n  ❯ 1. Yes, proceed\n    2. No\n{rule}\n❯ \n{rule}\n  ? for shortcuts\n"),
    ];
    for s in screens {
        assert_eq!(permission::dialog(&lines(&s)), None, "{s}");
    }
}

/// The one option of each agent's trust screen that trusts the folder.
#[test]
fn a_trust_screen_names_the_option_that_trusts() {
    for (name, label) in [
        ("claude-trust.txt", "Yes, I trust this folder"),
        ("claude-launch-trust.txt", "Yes, I trust this folder"),
        ("codex-trust.txt", "Trust and continue"),
        ("trae-trust.txt", "Yes, continue"),
        ("agy-trust.txt", "Yes, I trust this folder"),
        ("cursor-trust-deck.txt", "Trust this workspace"),
    ] {
        let s = interstitial::detect(&lines(&screen(name))).unwrap_or_else(|| panic!("{name}"));
        let at = s.trusting_option().unwrap_or_else(|| panic!("{name}: {:?}", s.options));
        assert_eq!(s.options[at].label, label, "{name}");
        assert!(s.options[at].hotkey.is_some() || s.highlighted.is_some(), "{name}: it can be picked");
    }
    let update = interstitial::detect(&lines(&screen("codex-update.txt"))).unwrap();
    assert_eq!(update.trusting_option(), None);
}

/// The trust words higher up are not what a permission dialog asks.
#[test]
fn a_permission_dialog_under_quoted_trust_words() {
    let text = format!("• Codex asks \"Trust this folder?\" first.\n\n{}", screen("codex-approve-network.txt"));
    assert_eq!(interstitial::detect(&lines(&text)), None);
    let reading = screen::read_screen(&AgentId::Codex, &text, "", &ScreenConfig::default()).unwrap();
    assert_eq!(reading.facts.fired, ["approval"]);
}

/// A long command keeps its first and last rows.
#[test]
fn a_long_request_is_shortened_in_its_middle() {
    let body: String = (1..=30).map(|n| format!("  $ step {n}\n")).collect();
    let text = format!("  Would you like to run the following command?\n\n{body}\n› 1. Yes, proceed (y)\n  2. No (esc)\n");
    let d = permission::dialog(&lines(&text)).unwrap();
    assert_eq!(d.about.len(), 14);
    assert_eq!((d.about[0].as_str(), d.about[8].as_str(), d.about[13].as_str()), ("$ step 1", "…", "$ step 30"));
}
