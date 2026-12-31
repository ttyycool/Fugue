//! Tests for the relay packet builder, ported from `apps/macos/Tests/FugueTests/AgentRelayTests.swift`
//! (the packet parts; the pane/palette/Feishu-topic tests are the app's UI) plus the
//! `AgentRelayHarness` checks in `CursorAgentTests` and `AgentAdapterTests`.

use super::*;
use crate::dual_track::{AgentActivityState, TimelineStep};
use chrono::TimeZone;
use std::sync::atomic::{AtomicUsize, Ordering};

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let dir = std::env::temp_dir().join(format!("fugue-relay-{}", Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }

    fn path_str(&self) -> String {
        self.0.to_string_lossy().into_owned()
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// A git that is not there: every query fails.
fn no_git(_: &[&str], _: &Path) -> Option<String> {
    None
}

/// A fake git answering the three queries and counting calls.
struct FakeGit {
    branch: Option<String>,
    status: Option<String>,
    diff: Option<String>,
    calls: AtomicUsize,
}

impl FakeGit {
    fn new(branch: Option<&str>, status: Option<&str>, diff: Option<&str>) -> Self {
        Self {
            branch: branch.map(str::to_string),
            status: status.map(str::to_string),
            diff: diff.map(str::to_string),
            calls: AtomicUsize::new(0),
        }
    }
}

impl GitRunner for FakeGit {
    fn run(&self, args: &[&str], _directory: &Path) -> Option<String> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        match args {
            ["rev-parse", "--abbrev-ref", "HEAD"] => self.branch.clone(),
            ["status", "--short"] => self.status.clone(),
            ["diff", "--stat"] => self.diff.clone(),
            other => panic!("unexpected git query {other:?}"),
        }
    }
}

fn request(target: AgentRelayHarness, role: AgentRelayRolePreset, note: &str) -> AgentRelayRequest {
    AgentRelayRequest {
        target,
        disposition: AgentRelayDisposition::SplitRight,
        role,
        custom_instruction: note.to_string(),
    }
}

fn claude_source(cwd: &str, terminal: &str) -> AgentRelaySource {
    // The app's tests run `/usr/bin/tail` titled `claude`: the program is `tail`.
    AgentRelaySource {
        workspace_name: "project".into(),
        block_id: "block:1".into(),
        agent: None,
        program_name: "tail".into(),
        title: "claude".into(),
        label: None,
        cwd: cwd.into(),
        terminal_text: Some(terminal.into()),
        transcript: None,
    }
}

fn fixed_time() -> DateTime<Utc> {
    Utc.with_ymd_and_hms(2026, 12, 10, 8, 30, 5).unwrap()
}

fn fixed_id() -> Uuid {
    Uuid::parse_str("3F2504E0-4F89-11D3-9A0C-0305E82C3301").unwrap()
}

fn bare_packet(cwd: &str) -> AgentRelayPacket {
    AgentRelayPacket {
        id: fixed_id(),
        created_at: fixed_time(),
        workspace_name: "project".into(),
        source_block_id: "block:7".into(),
        source_title: "claude".into(),
        source_program: "claude".into(),
        source_agent: None,
        cwd: cwd.into(),
        target_harness: AgentRelayHarness::Codex,
        disposition: AgentRelayDisposition::SplitRight,
        role: AgentRelayRolePreset::ImplementPlan,
        custom_instruction: String::new(),
        track_a: None,
        track_b: None,
        git_context: None,
        saved_file_path: None,
        saved_archive_relative_path: None,
    }
}

fn turn(id: &str, kind: TranscriptTurnKind, text: &str) -> TranscriptTurn {
    TranscriptTurn {
        id: id.into(),
        kind,
        text: text.into(),
        thinking: None,
        tools: Vec::new(),
        steps: Vec::new(),
        images: Vec::new(),
    }
}

fn tool(name: &str, detail: &str) -> ToolSummary {
    ToolSummary { name: name.into(), detail: detail.into() }
}

// MARK: - Preferences and harness (testPreferencesPersistenceAndPartnerSuggestion)

#[test]
fn preferences_default_to_codex_split_right_continue_task_and_survive_a_json_round_trip() {
    let mut prefs = AgentRelayPreferences::from_json(None);
    assert_eq!(prefs, AgentRelayPreferences::standard());
    assert_eq!(prefs.default_target, AgentRelayHarness::Codex);
    assert_eq!(prefs.default_disposition, AgentRelayDisposition::SplitRight);
    assert_eq!(prefs.default_role, AgentRelayRolePreset::ContinueTask);
    assert!(prefs.include_git_context && prefs.include_viewport && prefs.auto_sync_feishu_on_relay);

    prefs.default_target = AgentRelayHarness::Claude;
    prefs.default_disposition = AgentRelayDisposition::NewTab;
    prefs.default_role = AgentRelayRolePreset::ImplementPlan;
    prefs.include_git_context = false;
    let json = prefs.to_json().unwrap();
    assert_eq!(
        String::from_utf8(json.clone()).unwrap(),
        r#"{"format":"fugue-agent-relay-v1","defaultTarget":"claude","defaultDisposition":"newTab","defaultRole":"implementPlan","includeGitContext":false,"includeViewport":true,"autoSyncFeishuOnRelay":true}"#
    );
    assert_eq!(AgentRelayPreferences::from_json(Some(&json)), prefs);
}

#[test]
fn preferences_fall_back_to_the_defaults_for_another_format_or_unreadable_json() {
    let mut other = AgentRelayPreferences::standard();
    other.format = "fugue-agent-relay-v0".into();
    other.default_target = AgentRelayHarness::Codex;
    assert_eq!(other.to_json(), None, "save refuses a foreign format");
    let foreign = serde_json::to_vec(&other).unwrap();
    assert_eq!(AgentRelayPreferences::from_json(Some(&foreign)), AgentRelayPreferences::standard());
    assert_eq!(AgentRelayPreferences::from_json(Some(b"{not json")), AgentRelayPreferences::standard());
    assert_eq!(AgentRelayPreferences::from_json(Some(br#"{"format":"fugue-agent-relay-v1"}"#)), AgentRelayPreferences::standard());
}

#[test]
fn suggested_target_flips_to_the_other_agent_when_the_source_already_runs_the_preferred_one() {
    assert_eq!(
        AgentRelayHarness::suggested_target("tail", &["claude"], AgentRelayHarness::Claude),
        AgentRelayHarness::Codex
    );
    assert_eq!(
        AgentRelayHarness::suggested_target("tail", &["codex"], AgentRelayHarness::Claude),
        AgentRelayHarness::Claude
    );
    assert_eq!(
        AgentRelayHarness::suggested_target("zsh", &["zsh"], AgentRelayHarness::Traex),
        AgentRelayHarness::Traex
    );
    assert_eq!(
        AgentRelayHarness::suggested_target("codex", &[], AgentRelayHarness::Codex),
        AgentRelayHarness::Claude
    );
}

#[test]
fn harness_parses_agent_aliases_and_names_its_label_and_executable() {
    assert_eq!(AgentRelayHarness::parse("traex"), Some(AgentRelayHarness::Traex));
    assert_eq!(AgentRelayHarness::parse("trae-cli"), Some(AgentRelayHarness::Traex));
    assert_eq!(AgentRelayHarness::parse("trae"), Some(AgentRelayHarness::Traex));
    assert_eq!(AgentRelayHarness::parse(" Cursor-Agent \n"), Some(AgentRelayHarness::Cursor));
    assert_eq!(AgentRelayHarness::parse("antigravity"), Some(AgentRelayHarness::Antigravity));
    assert_eq!(AgentRelayHarness::parse("Claude Code"), None);
    assert_eq!(AgentRelayHarness::from_agent_name("Claude Code"), Some(AgentRelayHarness::Claude));
    assert_eq!(AgentRelayHarness::Traex.label(), "TRAE");
    assert_eq!(AgentRelayHarness::Traex.executable(), "traex");
    assert_eq!(AgentRelayHarness::Cursor.executable(), "cursor-agent");
    for harness in AgentRelayHarness::ALL {
        // AgentAdapterTests: harness → agent → harness is the identity.
        assert_eq!(AgentRelayHarness::parse(harness.agent_id()), Some(harness));
        assert_eq!(serde_json::to_value(harness).unwrap(), serde_json::json!(harness.raw()));
    }
}

#[test]
fn harness_detection_trusts_the_program_and_falls_back_to_titles() {
    assert_eq!(AgentRelayHarness::detect("/usr/local/bin/claude", &["zsh"]), Some(AgentRelayHarness::Claude));
    assert_eq!(AgentRelayHarness::detect("-codex", &[]), Some(AgentRelayHarness::Codex));
    assert_eq!(AgentRelayHarness::detect("node", &["", "codex · fixing tests"]), Some(AgentRelayHarness::Codex));
    assert_eq!(AgentRelayHarness::detect("zsh", &["trae · plan"]), Some(AgentRelayHarness::Traex));
    assert_eq!(AgentRelayHarness::detect("zsh", &["Antigravity session"]), Some(AgentRelayHarness::Antigravity));
    assert_eq!(AgentRelayHarness::detect("zsh", &["zsh", "~/src"]), None);
    assert_eq!(AgentRelayHarness::detect("zsh", &["api server"]), None);
}

// MARK: - Packet building (testRelayPacketBuilderWritesMarkdownAndFormatsKickoffPrompt)

#[test]
fn build_packet_writes_latest_archive_and_gitignore_and_formats_the_kickoff_prompt() {
    let dir = TempDir::new();
    let packet = build_packet(
        claude_source(&dir.path_str(), "build error: missing return in Sources/Foo.swift:42\r\n"),
        &AgentRelayPreferences::standard(),
        &request(AgentRelayHarness::Codex, AgentRelayRolePreset::ImplementPlan, "Implement the parser and add unit tests"),
        &no_git,
    );

    let saved = packet.saved_file_path.clone().unwrap();
    assert!(Path::new(&saved).ends_with(".fugue/relay/latest.md"));
    assert!(Path::new(&saved).exists());
    assert_eq!(std::fs::read_to_string(dir.0.join(".fugue/.gitignore")).unwrap(), "*\n");
    let archive_rel = packet.saved_archive_relative_path.clone().unwrap();
    assert!(archive_rel.starts_with(".fugue/relay/handoff-"));
    assert!(dir.0.join(&archive_rel).exists());
    assert_eq!(packet.preferred_relative_packet_path(), Some(archive_rel.clone()));

    let markdown = std::fs::read_to_string(&saved).unwrap();
    assert_eq!(markdown, std::fs::read_to_string(dir.0.join(&archive_rel)).unwrap());
    assert!(markdown.contains("# Fugue Multi-Agent Relay Packet"));
    assert!(markdown.contains("Claude Code"));
    assert!(markdown.contains("Codex"));
    assert!(markdown.contains("Implement Plan (`Plan → Code`)"));
    assert!(markdown.contains("Implement the parser and add unit tests"));
    assert!(markdown.contains("missing return in Sources/Foo.swift:42"));
    assert!(!markdown.contains("## 3. Git Workspace State"), "no git, no git section");

    let kickoff = packet.build_kickoff_prompt(Some(LATEST_RELATIVE_PACKET_PATH));
    assert!(kickoff.contains(".fugue/relay/latest.md"));
    assert!(kickoff.contains("Plan → Code"));
    assert!(kickoff.contains("Implement the parser and add unit tests"));
}

#[test]
fn invalid_relay_directory_never_reports_a_saved_handoff() {
    let dir = TempDir::new();
    std::fs::create_dir(dir.0.join(".fugue")).unwrap();
    std::fs::write(dir.0.join(".fugue/relay"), "reserved").unwrap();
    let packet = bare_packet(&dir.path_str());
    assert!(packet.write_to_workspace_directory().is_err());
    assert_eq!(std::fs::read_to_string(dir.0.join(".fugue/relay")).unwrap(), "reserved");
    assert!(!dir.0.join(".fugue/.gitignore").exists());
}

#[test]
fn an_existing_gitignore_is_left_alone_and_latest_is_overwritten() {
    let dir = TempDir::new();
    std::fs::create_dir_all(dir.0.join(".fugue")).unwrap();
    std::fs::write(dir.0.join(".fugue/.gitignore"), "relay/\n").unwrap();
    let mut first = bare_packet(&dir.path_str());
    first.custom_instruction = "first".into();
    first.write_to_workspace_directory().unwrap();
    let mut second = bare_packet(&dir.path_str());
    second.id = Uuid::new_v4();
    second.custom_instruction = "second".into();
    let latest = second.write_to_workspace_directory().unwrap();

    assert_eq!(std::fs::read_to_string(dir.0.join(".fugue/.gitignore")).unwrap(), "relay/\n");
    assert!(std::fs::read_to_string(&latest).unwrap().contains("second"));
    let first_archive = dir.0.join(".fugue/relay").join(first.archive_file_name());
    assert!(std::fs::read_to_string(first_archive).unwrap().contains("first"));
    let leftovers: Vec<_> = std::fs::read_dir(dir.0.join(".fugue/relay"))
        .unwrap()
        .filter_map(|e| e.ok())
        .filter(|e| e.file_name().to_string_lossy().contains(".tmp-"))
        .collect();
    assert!(leftovers.is_empty(), "atomic writes leave no temp files");
}

#[test]
fn a_packet_that_cannot_be_written_keeps_no_saved_paths() {
    let dir = TempDir::new();
    let file = dir.0.join("not-a-dir");
    std::fs::write(&file, "x").unwrap();
    let snapshot = AgentRelaySourceSnapshot::capture(
        claude_source(&file.to_string_lossy(), ""),
        &AgentRelayPreferences::standard(),
    );
    let packet = assemble_packet(
        &snapshot,
        &request(AgentRelayHarness::Codex, AgentRelayRolePreset::ContinueTask, ""),
        None,
        &no_git,
    );
    assert_eq!(packet.saved_file_path, None);
    assert_eq!(packet.saved_archive_relative_path, None);
    assert_eq!(packet.preferred_relative_packet_path(), None);
}

// MARK: - Parallel relays (testReturnFindingsToPartner…, testPerformParallelAgentComparisonAsync…)

#[test]
fn parallel_relays_share_one_captured_context_and_write_distinct_archives() {
    let dir = TempDir::new();
    let snapshot = AgentRelaySourceSnapshot::capture(
        AgentRelaySource { program_name: "zsh".into(), title: "zsh".into(), ..claude_source(&dir.path_str(), "") },
        &AgentRelayPreferences::standard(),
    );
    let git = FakeGit::new(Some("never"), None, None);
    let shared = AgentRelayCapturedContext {
        track_a: None,
        track_b: Some(AgentRelayViewport { viewport_tail: "shared viewport line".into(), interactive_prompt_hint: None }),
        git_context: Some(AgentRelayGitContext {
            branch: "main".into(),
            status_short: "M Foo.swift".into(),
            diff_stat: "Foo.swift | 2 +-".into(),
        }),
    };
    let first = assemble_packet(
        &snapshot,
        &request(AgentRelayHarness::Claude, AgentRelayRolePreset::ImplementPlan, "Compare async implementations"),
        Some(shared.clone()),
        &git,
    );
    let second = assemble_packet(
        &snapshot,
        &request(AgentRelayHarness::Codex, AgentRelayRolePreset::ImplementPlan, "Compare async implementations"),
        Some(shared),
        &git,
    );

    assert_eq!(git.calls.load(Ordering::SeqCst), 0, "a precomputed context skips the capture");
    assert_eq!(first.git_context.as_ref().unwrap().branch, "main");
    assert_eq!(second.git_context.as_ref().unwrap().branch, "main");
    let first_path = first.preferred_relative_packet_path().unwrap();
    let second_path = second.preferred_relative_packet_path().unwrap();
    assert_ne!(first_path, second_path, "parallel relays must not race on latest.md");
    let first_md = std::fs::read_to_string(dir.0.join(first_path)).unwrap();
    let second_md = std::fs::read_to_string(dir.0.join(second_path)).unwrap();
    assert!(first_md.contains("**To Agent**: Claude Code"));
    assert!(second_md.contains("**To Agent**: Codex"));
    assert!(first_md.contains("shared viewport line"));
    assert!(second_md.contains("shared viewport line"));
}

// MARK: - Git context (testBuildPacketAsyncRunsOffMainAndCapturesParallelGitContext)

#[test]
fn the_packet_carries_the_git_branch_status_and_diff_of_the_source_cwd() {
    let dir = TempDir::new();
    let git = FakeGit::new(
        Some("feature/relay-async\n"),
        Some(" M hello.txt\n?? extra.txt"),
        Some(" hello.txt | 1 +\n 1 file changed, 1 insertion(+)"),
    );
    let packet = build_packet(
        claude_source(&dir.path_str(), "async relay diagnostic line\r\n"),
        &AgentRelayPreferences::standard(),
        &request(AgentRelayHarness::Codex, AgentRelayRolePreset::ReviewAndTest, "Verify async relay packet"),
        &git,
    );
    assert_eq!(git.calls.load(Ordering::SeqCst), 3);
    let context = packet.git_context.clone().unwrap();
    assert_eq!(context.branch, "feature/relay-async");
    assert!(context.status_short.contains("hello.txt"));
    assert!(context.status_short.contains("extra.txt"));
    assert!(context.diff_stat.contains("hello.txt"));

    let markdown = std::fs::read_to_string(packet.saved_file_path.unwrap()).unwrap();
    assert!(markdown.contains("feature/relay-async"));
    assert!(markdown.contains("async relay diagnostic line"));
    assert!(markdown.contains("Verify async relay packet"));
}

#[test]
fn git_context_keeps_25_status_lines_and_20_diff_lines() {
    let dir = TempDir::new();
    let status: Vec<String> = (1..=40).map(|i| format!("?? file{i}.txt")).collect();
    let diff: Vec<String> = (1..=30).map(|i| format!(" file{i}.txt | 1 +")).collect();
    let git = FakeGit::new(Some("main"), Some(&status.join("\n")), Some(&diff.join("\r\n")));
    let context = AgentRelayGitContext::capture(&dir.path_str(), &git).unwrap();
    assert_eq!(context.status_short.lines().count(), 25);
    assert!(context.status_short.ends_with("file25.txt"));
    // `components(separatedBy: .newlines)` splits CRLF twice, so 20 pieces hold 10 lines (the
    // last piece, empty, goes with the trim).
    assert_eq!(context.diff_stat.split('\n').count(), 19);
    assert!(context.diff_stat.ends_with("file10.txt | 1 +"));
    assert!(context.diff_stat.starts_with("file1.txt"), "the result is trimmed");
}

#[test]
fn git_context_is_none_without_a_branch_or_a_directory() {
    let dir = TempDir::new();
    let no_branch = FakeGit::new(None, Some("?? a"), Some("a | 1 +"));
    assert_eq!(AgentRelayGitContext::capture(&dir.path_str(), &no_branch), None);
    let empty_branch = FakeGit::new(Some(""), Some("?? a"), None);
    assert_eq!(AgentRelayGitContext::capture(&dir.path_str(), &empty_branch), None);
    let git = FakeGit::new(Some("main"), None, None);
    assert_eq!(AgentRelayGitContext::capture("", &git), None);
    assert_eq!(AgentRelayGitContext::capture(&dir.0.join("missing").to_string_lossy(), &git), None);
    assert_eq!(git.calls.load(Ordering::SeqCst), 0);
    // Failing list queries still give the branch.
    let only_branch = AgentRelayGitContext::capture(&dir.path_str(), &git).unwrap();
    assert_eq!(only_branch, AgentRelayGitContext { branch: "main".into(), ..Default::default() });
}

fn git_available() -> bool {
    Command::new(if cfg!(windows) { "git.exe" } else { "git" })
        .arg("--version")
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

fn run_git(dir: &Path, args: &[&str]) {
    let status = Command::new(if cfg!(windows) { "git.exe" } else { "git" })
        .args(args)
        .current_dir(dir)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .unwrap();
    assert!(status.success(), "git {args:?} failed");
}

#[test]
fn system_git_reads_a_real_repository_and_gives_nothing_outside_one() {
    if !git_available() {
        eprintln!("git not on PATH; skipped");
        return;
    }
    let dir = TempDir::new();
    let git = SystemGit { timeout: Duration::from_secs(10) };
    assert_eq!(AgentRelayGitContext::capture(&dir.path_str(), &git), None, "not a repository");

    run_git(&dir.0, &["init", "-q"]);
    run_git(&dir.0, &["checkout", "-q", "-b", "feature/relay-async"]);
    run_git(&dir.0, &["config", "user.email", "test@fugue.local"]);
    run_git(&dir.0, &["config", "user.name", "Fugue Test"]);
    run_git(&dir.0, &["config", "commit.gpgsign", "false"]);
    std::fs::write(dir.0.join("hello.txt"), "initial line\n").unwrap();
    run_git(&dir.0, &["add", "hello.txt"]);
    run_git(&dir.0, &["commit", "-q", "-m", "initial"]);
    std::fs::write(dir.0.join("hello.txt"), "initial line\nmodified line\n").unwrap();
    std::fs::write(dir.0.join("extra.txt"), "untracked\n").unwrap();

    let context = AgentRelayGitContext::capture(&dir.path_str(), &git).unwrap();
    assert_eq!(context.branch, "feature/relay-async");
    assert!(context.status_short.contains("hello.txt"));
    assert!(context.status_short.contains("extra.txt"));
    assert!(context.diff_stat.contains("hello.txt"));
}

#[test]
fn capture_context_honours_the_viewport_and_git_preferences() {
    let dir = TempDir::new();
    let git = FakeGit::new(Some("main"), None, None);
    let mut prefs = AgentRelayPreferences::standard();
    prefs.include_viewport = false;
    prefs.include_git_context = false;
    let transcript = AgentRelayTranscript { user_prompt: Some("do it".into()), ..Default::default() };
    let snapshot = AgentRelaySourceSnapshot::capture(
        AgentRelaySource { transcript: Some(transcript.clone()), ..claude_source(&dir.path_str(), "line") },
        &prefs,
    );
    assert_eq!(snapshot.raw_viewport_capture, None);
    let context = capture_context(&snapshot, &git);
    assert_eq!(context, AgentRelayCapturedContext { track_a: Some(transcript), track_b: None, git_context: None });
    assert_eq!(git.calls.load(Ordering::SeqCst), 0);

    let snapshot = AgentRelaySourceSnapshot::capture(claude_source(&dir.path_str(), "line"), &AgentRelayPreferences::standard());
    let context = capture_context(&snapshot, &git);
    assert_eq!(context.track_b.unwrap().viewport_tail, "line");
    assert_eq!(context.git_context.unwrap().branch, "main");
}

#[test]
fn the_source_snapshot_uses_the_label_as_title_and_the_title_as_missing_program() {
    let prefs = AgentRelayPreferences::standard();
    let snapshot = AgentRelaySourceSnapshot::capture(
        AgentRelaySource {
            program_name: String::new(),
            title: "codex".into(),
            label: Some("Reviewer".into()),
            terminal_text: None,
            ..claude_source("/repo", "")
        },
        &prefs,
    );
    assert_eq!(snapshot.source_program, "codex");
    assert_eq!(snapshot.source_title, "Reviewer");
    assert_eq!(snapshot.raw_viewport_capture, Some(String::new()));
    let snapshot = AgentRelaySourceSnapshot::capture(
        AgentRelaySource { label: Some(String::new()), ..claude_source("/repo", "") },
        &prefs,
    );
    assert_eq!(snapshot.source_title, "claude");
}

// MARK: - Markdown and kickoff prompt texts

#[test]
fn the_markdown_matches_the_apps_byte_for_byte() {
    let mut packet = bare_packet("/repo");
    packet.custom_instruction = "  Implement the parser \n".into();
    packet.track_a = Some(AgentRelayTranscript {
        user_prompt: Some("Design a parser".into()),
        assistant_markdown: Some("Plan: tokenize then parse.".into()),
        thinking_preview: None,
        recent_tools: vec![tool("Read", "Sources/Parser.swift")],
        narration_steps: vec![],
    });
    packet.git_context = Some(AgentRelayGitContext {
        branch: "main".into(),
        status_short: " M Sources/Parser.swift".into(),
        diff_stat: " Sources/Parser.swift | 2 +-".into(),
    });
    packet.track_b = Some(AgentRelayViewport {
        viewport_tail: "build ok\nDo you want to proceed?".into(),
        interactive_prompt_hint: Some("Do you want to proceed?".into()),
    });
    let expected = "# Fugue Multi-Agent Relay Packet

- **Session**: `project`
- **From Agent / Pane**: Claude Code (`block:7`)
- **To Agent**: Codex
- **Relay Mode**: Implement Plan (`Plan → Code`) · Split Right
- **Working Directory**: `/repo`
- **Created At**: `2026-12-10T08:30:05Z`

## 1. Handoff Objective

Implement the architecture/plan produced by the previous agent. Write clean, production-ready code and run targeted verification.

### User Relay Instruction
Implement the parser

## 2. Structured Agent Transcript (Track A — Claude Code)

### Original User Request
Design a parser

### Previous Agent Output / Plan / Findings
Plan: tokenize then parse.

### Recent Tool Trajectory
- `Read`: Sources/Parser.swift

## 3. Git Workspace State
- **Branch**: `main`

### `git status --short`
```text
 M Sources/Parser.swift
```

### `git diff --stat`
```text
 Sources/Parser.swift | 2 +-
```

## 4. Terminal Viewport Snapshot (Track B)
- **Active Prompt / Blocker**: Do you want to proceed?
```text
build ok
Do you want to proceed?
```
";
    assert_eq!(packet.render_markdown(), expected);
}

#[test]
fn the_markdown_leaves_out_empty_sections() {
    let mut packet = bare_packet("/repo");
    packet.role = AgentRelayRolePreset::DebugFailure;
    packet.disposition = AgentRelayDisposition::SiblingPane;
    packet.custom_instruction = " \n ".into();
    // A transcript with only a thinking preview is not empty: its heading stays, alone.
    packet.track_a = Some(AgentRelayTranscript { thinking_preview: Some("hmm".into()), ..Default::default() });
    packet.git_context = Some(AgentRelayGitContext::default());
    packet.track_b = Some(AgentRelayViewport { viewport_tail: " \n".into(), interactive_prompt_hint: Some("x".into()) });
    let expected = "# Fugue Multi-Agent Relay Packet

- **Session**: `project`
- **From Agent / Pane**: Claude Code (`block:7`)
- **To Agent**: Codex
- **Relay Mode**: Diagnose & Fix (`Debug → Fix`) · Sibling Pane
- **Working Directory**: `/repo`
- **Created At**: `2026-12-10T08:30:05Z`

## 1. Handoff Objective

Diagnose the error or blocker captured in the handoff context and terminal viewport, identify the root cause, and apply a minimal fix.

## 2. Structured Agent Transcript (Track A — Claude Code)
";
    assert_eq!(packet.render_markdown(), expected);
}

#[test]
fn the_kickoff_prompt_names_the_packet_file_or_carries_the_context_inline() {
    let mut packet = bare_packet("/repo");
    packet.custom_instruction = " Fix edge case ".into();
    assert_eq!(
        packet.build_kickoff_prompt(Some(LATEST_RELATIVE_PACKET_PATH)),
        "[Fugue Agent Relay from Claude Code (block:7) · Plan → Code] Read `.fugue/relay/latest.md` first for the full handoff packet (original user request, previous agent output, tool trajectory, git status, and terminal viewport). Implement the architecture/plan produced by the previous agent. Write clean, production-ready code and run targeted verification. Handoff instruction: Fix edge case"
    );

    // No file: the previous output inline, on one line and cut to 320 characters.
    packet.custom_instruction.clear();
    packet.role = AgentRelayRolePreset::ContinueTask;
    packet.track_a = Some(AgentRelayTranscript {
        assistant_markdown: Some(format!("Done.\n\n{}", "x".repeat(400))),
        ..Default::default()
    });
    packet.track_b = Some(AgentRelayViewport { viewport_tail: "viewport".into(), interactive_prompt_hint: None });
    let inline = packet.build_kickoff_prompt(None);
    let expected_context = format!("Done. {}…", "x".repeat(313));
    assert_eq!(
        inline,
        format!("[Fugue Agent Relay from Claude Code (block:7) · Relay · Continue] Prior context: {expected_context} Continue the task from the handoff context. Review what the previous agent completed and carry the remaining work to completion.")
    );
    assert_eq!(packet.build_kickoff_prompt(Some("")), inline, "an empty path counts as none");

    // No previous output: the viewport. An empty previous output stops there (Swift `??`).
    packet.track_a = Some(AgentRelayTranscript { user_prompt: Some("p".into()), ..Default::default() });
    assert!(packet.build_kickoff_prompt(None).contains("Prior context: viewport Continue"));
    packet.track_a = Some(AgentRelayTranscript { assistant_markdown: Some(String::new()), ..Default::default() });
    assert!(!packet.build_kickoff_prompt(None).contains("Prior context"));
}

#[test]
fn archive_name_and_preferred_path_follow_the_apps_rules() {
    let mut packet = bare_packet("/repo");
    assert_eq!(packet.archive_file_name(), "handoff-1796891405-3f2504.md");
    assert_eq!(packet.preferred_relative_packet_path(), None);
    packet.saved_file_path = Some("/repo/.fugue/relay/latest.md".into());
    assert_eq!(packet.preferred_relative_packet_path().as_deref(), Some(".fugue/relay/latest.md"));
    packet.saved_archive_relative_path = Some(".fugue/relay/handoff-1-abc.md".into());
    assert_eq!(packet.preferred_relative_packet_path().as_deref(), Some(".fugue/relay/handoff-1-abc.md"));
}

#[test]
fn the_source_label_prefers_the_detected_agent_then_program_then_title() {
    let mut packet = bare_packet("/repo");
    packet.source_program = "tail".into();
    packet.source_title = "claude".into();
    assert_eq!(packet.source_agent_label(), "Claude Code");
    packet.source_agent = Some("Codex".into());
    assert_eq!(packet.source_agent_label(), "Codex");
    packet.source_agent = None;
    packet.source_title = "my shell".into();
    assert_eq!(packet.source_agent_label(), "tail");
    packet.source_program.clear();
    assert_eq!(packet.source_agent_label(), "my shell");
}

// MARK: - Track B viewport

#[test]
fn the_viewport_keeps_the_last_22_cleaned_lines() {
    let lines: Vec<String> = (1..=30).map(|i| format!("line {i}   ")).collect();
    let raw = format!("\n\n{}\n\n\n\n", lines.join("\n"));
    let viewport = extract_relay_viewport(&raw, RELAY_VIEWPORT_LINES).unwrap();
    let kept: Vec<&str> = viewport.viewport_tail.split('\n').collect();
    assert_eq!(kept.len(), 22);
    assert_eq!(kept[0], "line 9");
    assert_eq!(kept[21], "line 30");
    assert_eq!(viewport.interactive_prompt_hint, None);

    let viewport = extract_relay_viewport("a\r\n\r\n\r\n  \nb \u{E0B0} c\n", 22).unwrap();
    assert_eq!(viewport.viewport_tail, "a\n\nb c", "blank runs collapse; Private Use glyphs go");
    assert_eq!(extract_relay_viewport(" \n\t\n", 22), None);
    assert_eq!(extract_relay_viewport("", 22), None);
}

#[test]
fn the_viewport_names_the_prompt_the_terminal_waits_on() {
    let hint = |raw: &str| extract_relay_viewport(raw, 22).and_then(|v| v.interactive_prompt_hint);
    assert_eq!(
        hint("Edit file src/main.rs\nDo you want to make this edit to main.rs?\n❯ 1. Yes\n  2. No\n"),
        Some("Do you want to make this edit to main.rs?".into())
    );
    assert_eq!(hint("Overwrite config? [y/N]\nContinue [y/n]"), Some("Continue [y/n]".into()));
    assert_eq!(hint("Ready to go\npress enter to continue  "), Some("press enter to continue".into()));
    // A numbered menu without a question line: the bottom line.
    assert_eq!(hint("Pick one\n❯ 1. Apply\n  2. Skip"), Some("2. Skip".into()));
    assert_eq!(hint("$ cargo build\n   Compiling fugue\n"), None);
    let long = format!("Do you want to proceed with {}?", "a".repeat(200));
    let cut = hint(&long).unwrap();
    assert_eq!(cut.chars().count(), 110);
    assert!(cut.ends_with('…'));
}

// MARK: - Track A from transcript turns

#[test]
fn the_transcript_excerpt_is_the_latest_turn_with_text_after_the_last_tool() {
    let mut first_reply = turn("a1", TranscriptTurnKind::Assistant, "Let me look at the parser.");
    first_reply.tools = vec![tool("Read", "Parser.swift")];
    let mut thinking_reply = turn("a2", TranscriptTurnKind::Assistant, "");
    thinking_reply.thinking = Some("  weighing options\nnow ".into());
    let mut final_reply = turn("a3", TranscriptTurnKind::Assistant, "Plan:\n1. tokenize");
    final_reply.tools = vec![];
    let turns = vec![
        turn("u0", TranscriptTurnKind::User, "old request"),
        turn("a0", TranscriptTurnKind::Assistant, "old answer"),
        turn("u1", TranscriptTurnKind::User, &format!("  Design\na parser {}", "p".repeat(300))),
        first_reply,
        thinking_reply,
        turn("c1", TranscriptTurnKind::Command, "$ ls"),
        final_reply.clone(),
        final_reply,
        turn("deck-queued-cursor-0-ab", TranscriptTurnKind::User, "queued follow-up"),
    ];
    let excerpt = relay_transcript_from_turns(&turns).unwrap();
    let prompt = excerpt.user_prompt.clone().unwrap();
    assert!(prompt.starts_with("Design a parser ppp"));
    assert_eq!(prompt.chars().count(), 240);
    assert_eq!(excerpt.assistant_markdown.as_deref(), Some("Plan:\n1. tokenize"), "duplicates drop");
    assert_eq!(excerpt.narration_steps, vec!["Let me look at the parser.".to_string()]);
    assert_eq!(excerpt.recent_tools, vec![tool("Read", "Parser.swift")]);
    assert_eq!(excerpt.thinking_preview, None, "thinking only when there is no deliverable");
}

#[test]
fn the_transcript_excerpt_reads_steps_in_order_and_keeps_the_last_8_tools() {
    let step = |n: usize, kind: TimelineStepKind, text: Option<&str>, tool: Option<ToolSummary>| TimelineStep {
        id: format!("s{n}"),
        kind,
        text: text.map(str::to_string),
        tool,
    };
    let mut steps = vec![
        step(0, TimelineStepKind::Thinking, Some("think"), None),
        step(1, TimelineStepKind::Text, Some("First I will read."), None),
    ];
    for i in 0..10 {
        steps.push(step(2 + i, TimelineStepKind::Tool, None, Some(tool("Bash", &format!("cmd {i}")))));
    }
    steps.push(step(20, TimelineStepKind::Commentary, Some("halfway"), None));
    let mut reply = turn("a1", TranscriptTurnKind::Assistant, "");
    reply.steps = steps;
    let excerpt = relay_transcript_from_turns(&[turn("u1", TranscriptTurnKind::User, "go"), reply]).unwrap();
    assert_eq!(excerpt.recent_tools.len(), 8);
    assert_eq!(excerpt.recent_tools[0].detail, "cmd 2");
    assert_eq!(excerpt.narration_steps, vec!["First I will read.".to_string(), "halfway".to_string()]);
    assert_eq!(excerpt.assistant_markdown, None);
    assert_eq!(excerpt.thinking_preview.as_deref(), Some("think"));
}

#[test]
fn the_transcript_excerpt_needs_a_track_a_source_and_some_content() {
    let mut snapshot = StructuredTranscriptSnapshot {
        agent_name: "Claude Code".into(),
        activity: AgentActivityState::Idle,
        source: "track_b_terminal".into(),
        source_path: None,
        conversation_id: None,
        approval: None,
        turns: vec![turn("u1", TranscriptTurnKind::User, "hi"), turn("a1", TranscriptTurnKind::Assistant, "hello")],
        viewport_tail: String::new(),
        pending_question: None,
        goal_state: None,
    };
    assert_eq!(relay_transcript_from_structured(&snapshot), None, "parsed from the screen, not a record");
    snapshot.source = "track_a_claude".into();
    let excerpt = relay_transcript_from_structured(&snapshot).unwrap();
    assert_eq!(excerpt.user_prompt.as_deref(), Some("hi"));
    assert_eq!(excerpt.assistant_markdown.as_deref(), Some("hello"));
    assert_eq!(relay_transcript_from_turns(&[]), None);
    assert_eq!(relay_transcript_from_turns(&[turn("s", TranscriptTurnKind::System, "x")]), None);
    // No user turn: every turn is the latest turn.
    let excerpt = relay_transcript_from_turns(&[turn("a", TranscriptTurnKind::Assistant, "only")]).unwrap();
    assert_eq!(excerpt.user_prompt, None);
    assert_eq!(excerpt.assistant_markdown.as_deref(), Some("only"));
}
