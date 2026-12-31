//! The Agent Relay handoff packet: what one coding agent hands to the next. A port of the packet
//! builder in `apps/macos/Sources/Terminal/AgentRelay.swift` (harness, role, disposition, preferences, git
//! context, packet, record, source snapshot, builder); the app's pane UI (`WorkspaceModel`
//! extension) is not ported.
//!
//! In the server a relay's source is a terminal block, not an app pane. The source snapshot
//! therefore takes plain inputs ([`AgentRelaySource`]): the block id, the agent the server
//! detected, the block's program/title/label, its session (workspace) name and cwd, the
//! terminal's captured text, and the agent's transcript summary when a caller has one
//! ([`relay_transcript_from_structured`] makes it from `dual_track::extract_structured_transcript`).
//!
//! The Markdown packet and the kickoff prompt are byte-identical to the Swift's for the same
//! inputs. The Swift does not localize them, so neither does this port.
//!
//! Character counts (`truncate_inline`) are Unicode scalar counts; Swift counts grapheme
//! clusters. They differ only for combining sequences (e.g. `⚠️`, flags).

use crate::text::{is_nl, strip_private_use_glyphs, trim_hws, trim_ws_nl};
use crate::text::truncate_inline;
use crate::dual_track::{
    StructuredTranscriptSnapshot, TimelineStepKind, ToolSummary, TranscriptTurn, TranscriptTurnKind,
};
use chrono::{DateTime, Utc};
use regex::Regex;
use serde::{Deserialize, Serialize};
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};
use uuid::Uuid;

/// The packet path relative to the source's cwd that `latest.md` is written to, and the
/// kickoff prompt's default (`buildKickoffPrompt(relativeFilePath:)`).
pub const LATEST_RELATIVE_PACKET_PATH: &str = ".fugue/relay/latest.md";

/// Rows of terminal text the app captures for the packet (`pane.captureTail(maxRows: 64)`).
/// Callers pass at most this tail as [`AgentRelaySource::terminal_text`].
pub const RELAY_CAPTURE_ROWS: usize = 64;

/// Lines of the terminal viewport the packet keeps (`FeishuViewportExtractor.extract(maxLines: 22)`).
pub const RELAY_VIEWPORT_LINES: usize = 22;

// MARK: - Harness, role, disposition

/// The agent a relay hands off to (`AgentRelayHarness`). Raw values are persisted.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AgentRelayHarness {
    Claude,
    Codex,
    Traex,
    Antigravity,
    Cursor,
}

impl AgentRelayHarness {
    /// `allCases`, in the Swift's order (which `detect` scans in).
    pub const ALL: [AgentRelayHarness; 5] = [
        Self::Claude,
        Self::Codex,
        Self::Traex,
        Self::Antigravity,
        Self::Cursor,
    ];

    /// The persisted raw value.
    pub fn raw(self) -> &'static str {
        match self {
            Self::Claude => "claude",
            Self::Codex => "codex",
            Self::Traex => "traex",
            Self::Antigravity => "antigravity",
            Self::Cursor => "cursor",
        }
    }

    /// The agent's display name (`CodingAgentDescriptor.displayName`).
    pub fn label(self) -> &'static str {
        match self {
            Self::Claude => "Claude Code",
            Self::Codex => "Codex",
            Self::Traex => "TRAE",
            Self::Antigravity => "Antigravity",
            Self::Cursor => "Cursor",
        }
    }

    /// The agent's first executable (`agent.integration.executables[0]`).
    pub fn executable(self) -> &'static str {
        match self {
            Self::Claude => "claude",
            Self::Codex => "codex",
            Self::Traex => "traex",
            Self::Antigravity => "agy",
            Self::Cursor => "cursor-agent",
        }
    }

    /// The SF Symbol the app shows for the agent (`relaySymbol`).
    pub fn symbol(self) -> &'static str {
        match self {
            Self::Claude => "sparkles",
            Self::Codex | Self::Traex => "terminal",
            Self::Antigravity => "wand.and.stars",
            Self::Cursor => "cursorarrow.rays",
        }
    }

    /// The `CodingAgent` raw value, which is also the server's agent id for `agent.launch`
    /// (`agy` for Antigravity).
    pub fn agent_id(self) -> &'static str {
        match self {
            Self::Antigravity => "agy",
            other => other.raw(),
        }
    }

    /// `AgentRelayHarness.parse` (via `CodingAgent.parse`): an agent name or alias.
    pub fn parse(raw: &str) -> Option<Self> {
        match trim_ws_nl(raw).to_lowercase().as_str() {
            "claude" | "claude-code" | "claudecode" => Some(Self::Claude),
            "codex" | "openai-codex" => Some(Self::Codex),
            "traex" | "trae" | "trae-cli" | "trae-agent" | "trae cli" => Some(Self::Traex),
            "agy" | "antigravity" => Some(Self::Antigravity),
            "cursor" | "cursor-agent" | "cursor agent" => Some(Self::Cursor),
            _ => None,
        }
    }

    /// [`Self::parse`], or a display name (`Claude Code`) compared case-insensitively. For the
    /// server's agent id/name input, which the Swift does not have.
    pub fn from_agent_name(raw: &str) -> Option<Self> {
        Self::parse(raw).or_else(|| {
            let lower = trim_ws_nl(raw).to_lowercase();
            Self::ALL.into_iter().find(|h| h.label().to_lowercase() == lower)
        })
    }

    /// `AgentRelayHarness.detect(from: pane)`: the running program decides; the titles (the
    /// pane's title, reported title and label, in that order) fill in when it is a shell.
    pub fn detect(program_name: &str, titles: &[&str]) -> Option<Self> {
        if let Some(agent) = detect_program(program_name) {
            return Some(agent);
        }
        for text in titles {
            let lower = text.to_lowercase();
            if lower.is_empty() {
                continue;
            }
            for harness in Self::ALL {
                if harness == Self::Traex {
                    if lower == "traex"
                        || lower.starts_with("traex ")
                        || lower.starts_with("traex ·")
                        || lower.contains("/traex")
                        || lower == "trae"
                        || lower.starts_with("trae ")
                        || lower.starts_with("trae ·")
                        || lower.contains("/trae")
                        || lower.contains("trae-cli")
                        || lower.contains("trae-agent")
                        || lower.contains("trae cli")
                    {
                        return Some(Self::Traex);
                    }
                    continue;
                }
                let raw = harness.raw();
                let exec = harness.executable().to_lowercase();
                if lower == raw
                    || lower.starts_with(&format!("{raw} "))
                    || lower.starts_with(&format!("{raw} ·"))
                    || lower.contains(&format!("/{raw}"))
                    || lower == exec
                    || lower.starts_with(&format!("{exec} "))
                    || lower.contains(&format!("/{exec}"))
                    || lower.contains(&harness.label().to_lowercase())
                {
                    return Some(harness);
                }
            }
        }
        None
    }

    /// `suggestedTarget(for:preferred:)`: the natural next partner when handing off from a block.
    pub fn suggested_target(program_name: &str, titles: &[&str], preferred: Self) -> Self {
        let Some(current) = Self::detect(program_name, titles) else {
            return preferred;
        };
        if current != preferred {
            return preferred;
        }
        if current == Self::Claude {
            Self::Codex
        } else {
            Self::Claude
        }
    }
}

/// `CodingAgent.normalizedProgramName`. Also splits on `\` and so handles Windows paths, which
/// the Swift (macOS only) never sees.
fn normalized_program_name(process: &str) -> String {
    let first = trim_ws_nl(process).split(char::is_whitespace).find(|s| !s.is_empty()).unwrap_or("");
    let last = first.rsplit(['/', '\\']).find(|s| !s.is_empty()).unwrap_or(first);
    let name = last.to_lowercase();
    let name = name.trim_start_matches('-');
    static PY: OnceLock<Regex> = OnceLock::new();
    let py = PY.get_or_init(|| Regex::new(r"^python[0-9]+(?:\.[0-9]+)*$").expect("python regex"));
    if name.starts_with("python") && py.is_match(name) {
        return "python".to_string();
    }
    name.to_string()
}

/// `CodingAgent.isTraexText`.
fn is_traex_text(lower: &str) -> bool {
    lower.contains("traex")
        || lower.contains("trae-cli")
        || lower.contains("trae-agent")
        || lower == "trae"
        || lower.starts_with("trae ")
        || lower.starts_with("trae ·")
        || lower.contains("/trae")
}

/// `CodingAgent.detect(programName:)` mapped to the harness.
fn detect_program(program_name: &str) -> Option<AgentRelayHarness> {
    use AgentRelayHarness as H;
    let exact = match normalized_program_name(program_name).as_str() {
        "claude" => Some(H::Claude),
        "codex" => Some(H::Codex),
        "traex" | "trae" | "trae-cli" | "trae-agent" => Some(H::Traex),
        "agy" | "antigravity" => Some(H::Antigravity),
        "cursor-agent" => Some(H::Cursor),
        _ => None,
    };
    if exact.is_some() {
        return exact;
    }
    let lower = program_name.to_lowercase();
    if lower.contains("claude") {
        return Some(H::Claude);
    }
    if lower.contains("codex") {
        return Some(H::Codex);
    }
    if is_traex_text(&lower) {
        return Some(H::Traex);
    }
    if lower == "agy" || lower.contains("antigravity") || lower.ends_with("/agy") {
        return Some(H::Antigravity);
    }
    None
}

/// What the next agent is asked to do (`AgentRelayRolePreset`). Raw values are persisted.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AgentRelayRolePreset {
    ContinueTask,
    ImplementPlan,
    ReviewAndTest,
    DebugFailure,
}

impl AgentRelayRolePreset {
    pub const ALL: [AgentRelayRolePreset; 4] =
        [Self::ContinueTask, Self::ImplementPlan, Self::ReviewAndTest, Self::DebugFailure];

    pub fn raw(self) -> &'static str {
        match self {
            Self::ContinueTask => "continueTask",
            Self::ImplementPlan => "implementPlan",
            Self::ReviewAndTest => "reviewAndTest",
            Self::DebugFailure => "debugFailure",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::ContinueTask => "Continue Task",
            Self::ImplementPlan => "Implement Plan",
            Self::ReviewAndTest => "Review & Verify",
            Self::DebugFailure => "Diagnose & Fix",
        }
    }

    pub fn badge(self) -> &'static str {
        match self {
            Self::ContinueTask => "Relay · Continue",
            Self::ImplementPlan => "Plan → Code",
            Self::ReviewAndTest => "Code → Review",
            Self::DebugFailure => "Debug → Fix",
        }
    }

    pub fn symbol(self) -> &'static str {
        match self {
            Self::ContinueTask => "arrow.triangle.branch",
            Self::ImplementPlan => "hammer",
            Self::ReviewAndTest => "checkmark.shield",
            Self::DebugFailure => "stethoscope",
        }
    }

    pub fn prompt_directive(self) -> &'static str {
        match self {
            Self::ContinueTask => "Continue the task from the handoff context. Review what the previous agent completed and carry the remaining work to completion.",
            Self::ImplementPlan => "Implement the architecture/plan produced by the previous agent. Write clean, production-ready code and run targeted verification.",
            Self::ReviewAndTest => "Review the previous agent's changes and findings for correctness, edge cases, and regressions, then run targeted tests.",
            Self::DebugFailure => "Diagnose the error or blocker captured in the handoff context and terminal viewport, identify the root cause, and apply a minimal fix.",
        }
    }
}

/// Where the next agent opens (`AgentRelayDisposition`). Raw values are persisted.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AgentRelayDisposition {
    SplitRight,
    NewTab,
    SiblingPane,
}

impl AgentRelayDisposition {
    pub const ALL: [AgentRelayDisposition; 3] = [Self::SplitRight, Self::NewTab, Self::SiblingPane];

    pub fn raw(self) -> &'static str {
        match self {
            Self::SplitRight => "splitRight",
            Self::NewTab => "newTab",
            Self::SiblingPane => "siblingPane",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::SplitRight => "Split Right",
            Self::NewTab => "New Tab",
            Self::SiblingPane => "Sibling Pane",
        }
    }

    pub fn symbol(self) -> &'static str {
        match self {
            Self::SplitRight => "rectangle.split.2x1",
            Self::NewTab => "plus.square.on.square",
            Self::SiblingPane => "arrow.left.arrow.right.square",
        }
    }
}

// MARK: - Preferences

/// `AgentRelayPreferences` with the app's defaults. The JSON matches the app's (`Codable`,
/// camelCase keys); persistence is the caller's (the app keeps it in UserDefaults).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentRelayPreferences {
    pub format: String,
    pub default_target: AgentRelayHarness,
    pub default_disposition: AgentRelayDisposition,
    pub default_role: AgentRelayRolePreset,
    pub include_git_context: bool,
    pub include_viewport: bool,
    pub auto_sync_feishu_on_relay: bool,
}

impl AgentRelayPreferences {
    pub const CURRENT_FORMAT: &'static str = "fugue-agent-relay-v1";

    /// `AgentRelayPreferences.standard`.
    pub fn standard() -> Self {
        Self {
            format: Self::CURRENT_FORMAT.to_string(),
            default_target: AgentRelayHarness::Codex,
            default_disposition: AgentRelayDisposition::SplitRight,
            default_role: AgentRelayRolePreset::ContinueTask,
            include_git_context: true,
            include_viewport: true,
            auto_sync_feishu_on_relay: true,
        }
    }

    /// `load`: the stored JSON, or the defaults when it is missing, unreadable or another format.
    pub fn from_json(data: Option<&[u8]>) -> Self {
        data.and_then(|d| serde_json::from_slice::<Self>(d).ok())
            .filter(|p| p.format == Self::CURRENT_FORMAT)
            .unwrap_or_else(Self::standard)
    }

    /// `save`: the JSON to store, or None (nothing saved) when `format` is not the current one.
    pub fn to_json(&self) -> Option<Vec<u8>> {
        if self.format != Self::CURRENT_FORMAT {
            return None;
        }
        serde_json::to_vec(self).ok()
    }
}

impl Default for AgentRelayPreferences {
    fn default() -> Self {
        Self::standard()
    }
}

// MARK: - Git context

/// Runs a read-only `git` query for [`AgentRelayGitContext::capture`]: stdout trimmed of
/// whitespace and newlines, or None when git is missing, fails, exits non-zero, times out, or
/// prints invalid UTF-8. Closures `Fn(&[&str], &Path) -> Option<String>` implement it.
pub trait GitRunner: Sync {
    fn run(&self, args: &[&str], directory: &Path) -> Option<String>;
}

impl<F> GitRunner for F
where
    F: Fn(&[&str], &Path) -> Option<String> + Sync,
{
    fn run(&self, args: &[&str], directory: &Path) -> Option<String> {
        self(args, directory)
    }
}

/// The real git (`runGit`): `git` on PATH (`git.exe` on Windows) with `GIT_OPTIONAL_LOCKS=0`,
/// stdout capped at 64 KiB, killed after `timeout` (the app's 0.5 s).
///
/// The Swift runs `/usr/bin/git`; this looks git up on PATH so it works on Linux and Windows.
#[derive(Debug, Clone, Copy)]
pub struct SystemGit {
    pub timeout: Duration,
}

impl Default for SystemGit {
    fn default() -> Self {
        Self { timeout: Duration::from_millis(500) }
    }
}

const GIT_MAX_CAPTURE_BYTES: usize = 65_536;

impl GitRunner for SystemGit {
    fn run(&self, args: &[&str], directory: &Path) -> Option<String> {
        let program = if cfg!(windows) { "git.exe" } else { "git" };
        let mut command = Command::new(program);
        command
            .args(["--no-pager", "-c", "core.fsmonitor=false"])
            .args(args)
            .env("GIT_TERMINAL_PROMPT", "0")
            .current_dir(directory)
            .env("GIT_OPTIONAL_LOCKS", "0")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            command.creation_flags(CREATE_NO_WINDOW);
        }
        let mut child = command.spawn().ok()?;
        let mut stdout = child.stdout.take()?;
        let collected = Arc::new(Mutex::new(Vec::<u8>::new()));
        let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
        {
            let collected = Arc::clone(&collected);
            std::thread::spawn(move || {
                let mut buf = [0u8; 8192];
                loop {
                    match stdout.read(&mut buf) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            let mut data = collected.lock().unwrap_or_else(|e| e.into_inner());
                            let remaining = GIT_MAX_CAPTURE_BYTES.saturating_sub(data.len());
                            data.extend_from_slice(&buf[..n.min(remaining)]);
                        }
                    }
                }
                let _ = done_tx.send(());
            });
        }

        let deadline = Instant::now() + self.timeout;
        let status = loop {
            match child.try_wait() {
                Ok(Some(status)) => break status,
                Ok(None) => {
                    if Instant::now() >= deadline {
                        let _ = child.kill();
                        let _ = child.wait();
                        let _ = done_rx.recv_timeout(Duration::from_millis(50));
                        return None;
                    }
                    std::thread::sleep(Duration::from_millis(5));
                }
                Err(_) => {
                    let _ = child.kill();
                    return None;
                }
            }
        };
        let _ = done_rx.recv_timeout(Duration::from_millis(100));
        if !status.success() {
            return None;
        }
        let snapshot = collected.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let text = String::from_utf8(snapshot).ok()?;
        Some(trim_ws_nl(&text).to_string())
    }
}

/// The source cwd's git state (`AgentRelayGitContext`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentRelayGitContext {
    pub branch: String,
    pub status_short: String,
    pub diff_stat: String,
}

impl AgentRelayGitContext {
    pub fn is_empty(&self) -> bool {
        self.branch.is_empty() && self.status_short.is_empty() && self.diff_stat.is_empty()
    }

    /// `capture(in:)`: branch, `git status --short` (25 lines) and `git diff --stat` (20 lines)
    /// of `directory`, the two lists queried concurrently with the branch. None when the
    /// directory does not exist or the branch query fails (not a repository, git missing).
    pub fn capture(directory: &str, git: &dyn GitRunner) -> Option<Self> {
        let dir = Path::new(directory);
        if directory.is_empty() || !dir.is_dir() {
            return None;
        }
        let (status_out, diff_out, branch_out) = std::thread::scope(|scope| {
            let status = scope.spawn(|| git.run(&["status", "--short"], dir).unwrap_or_default());
            let diff = scope.spawn(|| git.run(&["diff", "--stat"], dir).unwrap_or_default());
            let branch = git.run(&["rev-parse", "--abbrev-ref", "HEAD"], dir);
            (
                status.join().unwrap_or_default(),
                diff.join().unwrap_or_default(),
                branch,
            )
        });
        let branch = branch_out.filter(|b| !b.is_empty())?;
        Some(Self {
            branch: trim_ws_nl(&branch).to_string(),
            status_short: cap_lines(&status_out, 25),
            diff_stat: cap_lines(&diff_out, 20),
        })
    }
}

/// `components(separatedBy: .newlines).prefix(n).joined(separator: "\n")`, trimmed.
fn cap_lines(text: &str, n: usize) -> String {
    let joined = text.split(is_nl).take(n).collect::<Vec<_>>().join("\n");
    trim_ws_nl(&joined).to_string()
}

// MARK: - Track A (transcript) and Track B (viewport)

/// The agent's latest turn as the packet uses it (`FeishuTrackATranscript`, the fields the
/// packet reads plus those its `isEmpty` checks).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentRelayTranscript {
    pub user_prompt: Option<String>,
    pub assistant_markdown: Option<String>,
    pub thinking_preview: Option<String>,
    pub recent_tools: Vec<ToolSummary>,
    pub narration_steps: Vec<String>,
}

impl AgentRelayTranscript {
    pub fn is_empty(&self) -> bool {
        self.user_prompt.as_deref().is_none_or(str::is_empty)
            && self.assistant_markdown.as_deref().is_none_or(str::is_empty)
            && self.thinking_preview.as_deref().is_none_or(str::is_empty)
            && self.recent_tools.is_empty()
            && self.narration_steps.is_empty()
    }
}

/// The terminal viewport as the packet uses it (`FeishuTrackBViewport`: the tail and the
/// prompt hint; the choices and scroll fields are the Feishu card's, not the packet's).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentRelayViewport {
    pub viewport_tail: String,
    pub interactive_prompt_hint: Option<String>,
}

impl AgentRelayViewport {
    pub fn is_empty(&self) -> bool {
        trim_ws_nl(&self.viewport_tail).is_empty()
    }
}

/// The latest turn of a structured transcript in the shape the packet wants, or None when the
/// transcript does not come from the agent's own record (`source` not `track_a_*`: the app has
/// no Track A then either) or the turn is empty.
pub fn relay_transcript_from_structured(
    snapshot: &StructuredTranscriptSnapshot,
) -> Option<AgentRelayTranscript> {
    if !snapshot.source.starts_with("track_a") {
        return None;
    }
    relay_transcript_from_turns(&snapshot.turns)
}

/// The latest turn of `turns` with the app's Track A selection and truncation rules
/// (`AgentTranscriptExtractor.summarizeClaude` / `summarizeCodex`):
///
/// - the prompt is the last user turn's text, one line, cut to 240 characters; turns before it
///   are ignored (all turns when there is none);
/// - assistant text is the deliverable; text followed by a tool call becomes narration
///   (one line, 140 characters) instead, so only the text after the last tool call remains;
///   consecutive duplicate paragraphs are dropped; paragraphs join with a blank line;
/// - the thinking preview (one line, 180 characters) is kept only when there is no deliverable;
/// - the last 8 tools and the last 6 narration lines are kept.
///
/// Differences, because turns are coarser than the agent's records: queued follow-ups the
/// server appends (`deck-queued-*` ids) are not prompts yet and are skipped; a turn without
/// `steps` is read as its text followed by its tools; command and system turns are skipped.
pub fn relay_transcript_from_turns(turns: &[TranscriptTurn]) -> Option<AgentRelayTranscript> {
    let is_prompt = |t: &TranscriptTurn| {
        t.kind == TranscriptTurnKind::User
            && !t.id.starts_with("deck-queued-")
            && !trim_ws_nl(&t.text).is_empty()
    };
    let last_user = turns.iter().rposition(is_prompt);
    let user_prompt = last_user.map(|i| truncate_inline(trim_ws_nl(&turns[i].text), 240));
    let start = last_user.map_or(0, |i| i + 1);

    let mut deliverables: Vec<String> = Vec::new();
    let mut narration: Vec<String> = Vec::new();
    let mut thinking_preview: Option<String> = None;
    let mut tools: Vec<ToolSummary> = Vec::new();

    let push_text = |deliverables: &mut Vec<String>, text: &str| {
        let trimmed = trim_ws_nl(text);
        if !trimmed.is_empty() && deliverables.last().map(String::as_str) != Some(trimmed) {
            deliverables.push(trimmed.to_string());
        }
    };
    let push_narration = |narration: &mut Vec<String>, text: &str| {
        let compact = truncate_inline(text, 140);
        if !compact.is_empty() && narration.last() != Some(&compact) {
            narration.push(compact);
        }
    };
    let flush = |deliverables: &mut Vec<String>, narration: &mut Vec<String>| {
        for segment in deliverables.drain(..) {
            push_narration(narration, &segment);
        }
    };
    let set_thinking = |preview: &mut Option<String>, text: &str| {
        let trimmed = trim_ws_nl(text);
        if !trimmed.is_empty() {
            *preview = Some(truncate_inline(trimmed, 180));
        }
    };

    for turn in turns.iter().skip(start) {
        if turn.kind != TranscriptTurnKind::Assistant {
            continue;
        }
        if turn.steps.is_empty() {
            if let Some(thinking) = &turn.thinking {
                set_thinking(&mut thinking_preview, thinking);
            }
            push_text(&mut deliverables, &turn.text);
            if !turn.tools.is_empty() {
                flush(&mut deliverables, &mut narration);
                tools.extend(turn.tools.iter().cloned());
            }
            continue;
        }
        for step in &turn.steps {
            match step.kind {
                TimelineStepKind::Thinking => {
                    if let Some(text) = &step.text {
                        set_thinking(&mut thinking_preview, text);
                    }
                }
                TimelineStepKind::Text => {
                    if let Some(text) = &step.text {
                        push_text(&mut deliverables, text);
                    }
                }
                TimelineStepKind::Commentary => {
                    if let Some(text) = &step.text {
                        let trimmed = trim_ws_nl(text);
                        if !trimmed.is_empty() {
                            push_narration(&mut narration, trimmed);
                        }
                    }
                }
                TimelineStepKind::Tool => {
                    flush(&mut deliverables, &mut narration);
                    if let Some(tool) = &step.tool {
                        tools.push(tool.clone());
                    }
                }
            }
        }
    }

    let markdown = if deliverables.is_empty() { None } else { Some(deliverables.join("\n\n")) };
    let result = AgentRelayTranscript {
        user_prompt,
        thinking_preview: if markdown.is_none() { thinking_preview } else { None },
        assistant_markdown: markdown,
        recent_tools: tools[tools.len().saturating_sub(8)..].to_vec(),
        narration_steps: narration[narration.len().saturating_sub(6)..].to_vec(),
    };
    if result.is_empty() {
        None
    } else {
        Some(result)
    }
}

/// `FeishuViewportExtractor.extract(from:maxLines:)` for the packet: the last `max_lines`
/// cleaned lines of a terminal capture (Private Use glyphs dropped, trailing whitespace
/// trimmed, runs of blank lines collapsed to one, leading and trailing blanks dropped) and the
/// prompt the bottom 12 lines wait on. None when nothing is left.
pub fn extract_relay_viewport(raw_capture: &str, max_lines: usize) -> Option<AgentRelayViewport> {
    let mut cleaned: Vec<String> = Vec::new();
    let mut previous_blank = false;
    for line in raw_capture.split(is_nl) {
        let de_pua = strip_private_use_glyphs(line);
        let right_trimmed = de_pua.trim_end_matches(char::is_whitespace);
        if trim_hws(right_trimmed).is_empty() {
            if !previous_blank && !cleaned.is_empty() {
                cleaned.push(String::new());
                previous_blank = true;
            }
        } else {
            cleaned.push(right_trimmed.to_string());
            previous_blank = false;
        }
    }
    while cleaned.last().is_some_and(String::is_empty) {
        cleaned.pop();
    }
    if cleaned.is_empty() {
        return None;
    }
    let total = cleaned.len();
    let window = max_lines.max(1);
    let start = total.saturating_sub(window);
    let tail = cleaned[start..].join("\n");
    let bottom = &cleaned[total.saturating_sub(12)..];
    Some(AgentRelayViewport {
        viewport_tail: tail,
        interactive_prompt_hint: detect_interactive_prompt(bottom),
    })
}

fn interactive_prompt_patterns() -> &'static [(Regex, &'static str)] {
    static PATTERNS: OnceLock<Vec<(Regex, &'static str)>> = OnceLock::new();
    PATTERNS.get_or_init(|| {
        [
            (r"(?i)do you want to (proceed|make this edit|run|allow|create|continue|apply)", "Confirmation prompt detected in terminal"),
            (r"(?i)\[(y/n|yes/no)\]|\((y/n|yes/no)\)", "Yes / No confirmation prompt"),
            (r"(?im)(?:1[\.\)]\s*(?:yes|allow|approve|continue|proceed|允许|同意|继续|确认)\b|^\s*[❯>]\s*1[\.\)]\s+.+\n\s*(?:[❯>▶*\-]\s*)?2[\.\)]\s+)", "Interactive numbered menu prompt"),
            (r"(?i)press enter to continue|hit enter", "Waiting for Enter key"),
            (r"(?i)allow .*\?|approve .*\?|would you like to .*\?", "Permission approval prompt"),
            (r"(?i)answer questions \(enter to select/next|↑/↓ option\s*·\s*←/→ question", "Cursor clarifying questions prompt"),
        ]
        .into_iter()
        .map(|(pattern, label)| (Regex::new(pattern).expect("interactive prompt regex"), label))
        .collect()
    })
}

/// `FeishuViewportExtractor.detectInteractivePrompt(in:)`.
pub fn detect_interactive_prompt(bottom_lines: &[String]) -> Option<String> {
    static LINE_HINT: OnceLock<Regex> = OnceLock::new();
    let line_hint = LINE_HINT.get_or_init(|| {
        Regex::new(r"(?i)(press enter|hit enter|\[y/n\]|\(y/n\))").expect("line hint regex")
    });
    let joined = bottom_lines.join("\n");
    for (regex, label) in interactive_prompt_patterns() {
        if !regex.is_match(&joined) {
            continue;
        }
        for line in bottom_lines.iter().rev() {
            let trimmed = trim_hws(line);
            if trimmed.is_empty() {
                continue;
            }
            if trimmed.ends_with('?') || line_hint.is_match(trimmed) {
                return Some(truncate_inline(trimmed, 110));
            }
        }
        for line in bottom_lines.iter().rev() {
            let trimmed = trim_hws(line);
            if !trimmed.is_empty() {
                return Some(truncate_inline(trimmed, 110));
            }
        }
        return Some((*label).to_string());
    }
    None
}

// MARK: - Packet

/// A relay handoff packet (`AgentRelayPacket`).
///
/// Differences from the Swift: `source_pane_id` (UUID) is gone; the block is identified by
/// `source_block_id` alone (the Swift's was `"block:<pane uuid>"`, here it is the server's
/// block id as the caller gives it). `source_agent` is new: the agent the server detected for
/// the block, tried first for the source label. With serde, dates are RFC 3339 (the Swift's
/// JSONEncoder wrote reference-date seconds); the app never persisted packets.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentRelayPacket {
    pub id: Uuid,
    pub created_at: DateTime<Utc>,
    pub workspace_name: String,
    pub source_block_id: String,
    pub source_title: String,
    pub source_program: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_agent: Option<String>,
    pub cwd: String,
    pub target_harness: AgentRelayHarness,
    pub disposition: AgentRelayDisposition,
    pub role: AgentRelayRolePreset,
    pub custom_instruction: String,
    pub track_a: Option<AgentRelayTranscript>,
    pub track_b: Option<AgentRelayViewport>,
    pub git_context: Option<AgentRelayGitContext>,
    pub saved_file_path: Option<String>,
    pub saved_archive_relative_path: Option<String>,
}

impl AgentRelayPacket {
    /// `<cwd>/.fugue/relay/handoff-<unix seconds>-<first 6 of the id>.md`'s file name.
    pub fn archive_file_name(&self) -> String {
        let stamp = self.created_at.timestamp();
        let id = self.id.hyphenated().to_string();
        let prefix: String = id.chars().take(6).collect::<String>().to_lowercase();
        format!("handoff-{stamp}-{prefix}.md")
    }

    /// The path a kickoff prompt should name: the immutable archive when the packet was
    /// written, else `latest.md` when only that was, else None.
    pub fn preferred_relative_packet_path(&self) -> Option<String> {
        self.saved_archive_relative_path.clone().or_else(|| {
            self.saved_file_path.as_ref().map(|_| LATEST_RELATIVE_PACKET_PATH.to_string())
        })
    }

    /// The source agent's display name: the detected agent, the program or the title parsed as
    /// an agent, else the program (or the title when there is no program).
    pub fn source_agent_label(&self) -> String {
        let harness = self
            .source_agent
            .as_deref()
            .and_then(AgentRelayHarness::from_agent_name)
            .or_else(|| AgentRelayHarness::parse(&self.source_program))
            .or_else(|| AgentRelayHarness::parse(&self.source_title));
        if let Some(harness) = harness {
            return harness.label().to_string();
        }
        if self.source_program.is_empty() {
            self.source_title.clone()
        } else {
            self.source_program.clone()
        }
    }

    /// `renderMarkdown()`: the packet file's text.
    pub fn render_markdown(&self) -> String {
        let timestamp = self.created_at.format("%Y-%m-%dT%H:%M:%SZ").to_string();
        let label = self.source_agent_label();
        let mut lines: Vec<String> = Vec::new();
        let mut push = |s: String| lines.push(s);

        push("# Fugue Multi-Agent Relay Packet".into());
        push(String::new());
        push(format!("- **Session**: `{}`", self.workspace_name));
        push(format!("- **From Agent / Pane**: {} (`{}`)", label, self.source_block_id));
        push(format!("- **To Agent**: {}", self.target_harness.label()));
        push(format!(
            "- **Relay Mode**: {} (`{}`) · {}",
            self.role.label(),
            self.role.badge(),
            self.disposition.label()
        ));
        push(format!("- **Working Directory**: `{}`", self.cwd));
        push(format!("- **Created At**: `{timestamp}`"));
        push(String::new());
        push("## 1. Handoff Objective".into());
        push(String::new());
        push(self.role.prompt_directive().into());
        let trimmed_note = trim_ws_nl(&self.custom_instruction);
        if !trimmed_note.is_empty() {
            push(String::new());
            push("### User Relay Instruction".into());
            push(trimmed_note.to_string());
        }

        if let Some(track_a) = self.track_a.as_ref().filter(|a| !a.is_empty()) {
            push(String::new());
            push(format!("## 2. Structured Agent Transcript (Track A — {label})"));
            if let Some(prompt) = track_a.user_prompt.as_ref().filter(|s| !s.is_empty()) {
                push(String::new());
                push("### Original User Request".into());
                push(prompt.clone());
            }
            if let Some(md) = track_a.assistant_markdown.as_ref().filter(|s| !s.is_empty()) {
                push(String::new());
                push("### Previous Agent Output / Plan / Findings".into());
                push(md.clone());
            }
            if !track_a.recent_tools.is_empty() {
                push(String::new());
                push("### Recent Tool Trajectory".into());
                for tool in &track_a.recent_tools {
                    push(format!("- `{}`: {}", tool.name, tool.detail));
                }
            }
        }

        if let Some(git) = self.git_context.as_ref().filter(|g| !g.is_empty()) {
            push(String::new());
            push("## 3. Git Workspace State".into());
            if !git.branch.is_empty() {
                push(format!("- **Branch**: `{}`", git.branch));
            }
            if !git.status_short.is_empty() {
                push(String::new());
                push("### `git status --short`".into());
                push("```text".into());
                push(git.status_short.clone());
                push("```".into());
            }
            if !git.diff_stat.is_empty() {
                push(String::new());
                push("### `git diff --stat`".into());
                push("```text".into());
                push(git.diff_stat.clone());
                push("```".into());
            }
        }

        if let Some(track_b) = self.track_b.as_ref().filter(|b| !b.is_empty()) {
            push(String::new());
            push("## 4. Terminal Viewport Snapshot (Track B)".into());
            if let Some(hint) = track_b.interactive_prompt_hint.as_ref().filter(|s| !s.is_empty()) {
                push(format!("- **Active Prompt / Blocker**: {hint}"));
            }
            push("```text".into());
            push(track_b.viewport_tail.clone());
            push("```".into());
        }

        push(String::new());
        lines.join("\n")
    }

    /// `writeToWorkspaceDirectory()`: writes the Markdown to `<cwd>/.fugue/relay/latest.md` and
    /// to `<cwd>/.fugue/relay/<archive_file_name()>` (each atomically), creating
    /// `<cwd>/.fugue/.gitignore` (`*`) when missing so packets stay out of `git status`. Returns
    /// the `latest.md` path.
    ///
    /// An empty cwd falls back to `/tmp` as in the Swift; on Windows to the system temp dir.
    pub fn write_to_workspace_directory(&self) -> io::Result<PathBuf> {
        let base = if self.cwd.is_empty() { empty_cwd_fallback() } else { PathBuf::from(&self.cwd) };
        let fugue_dir = base.join(".fugue");
        let relay_dir = fugue_dir.join("relay");
        // Don't follow a workspace-provided symlink or Windows junction
        // when writing terminal contents into the two reserved directories.
        for dir in [&fugue_dir, &relay_dir] {
            match std::fs::create_dir(dir) {
                Ok(()) => {}
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
                Err(e) => return Err(e),
            }
            let meta = std::fs::symlink_metadata(dir)?;
            #[cfg(windows)]
            let redirected = std::os::windows::fs::MetadataExt::file_attributes(&meta) & 0x400 != 0;
            #[cfg(not(windows))]
            let redirected = meta.is_symlink();
            if !meta.is_dir() || redirected {
                return Err(io::Error::new(io::ErrorKind::InvalidInput, "Invalid handoff folder"));
            }
        }

        let gitignore = fugue_dir.join(".gitignore");
        match std::fs::File::create_new(&gitignore) {
            Ok(mut file) => std::io::Write::write_all(&mut file, b"*\n")?,
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(e),
        }

        let markdown = self.render_markdown();
        let latest = relay_dir.join("latest.md");
        write_atomically(&latest, markdown.as_bytes())?;
        let archive = relay_dir.join(self.archive_file_name());
        write_atomically(&archive, markdown.as_bytes())?;
        Ok(latest)
    }

    /// `buildKickoffPrompt(relativeFilePath:)`: the one-line prompt the next agent starts with.
    /// Pass `Some(LATEST_RELATIVE_PACKET_PATH)` for the Swift's default, or
    /// `preferred_relative_packet_path()`; with None (or empty) the prompt carries the previous
    /// output (or the viewport) inline, cut to 320 characters.
    pub fn build_kickoff_prompt(&self, relative_file_path: Option<&str>) -> String {
        let trimmed_note = trim_ws_nl(&self.custom_instruction);
        let mut parts: Vec<String> = Vec::new();
        parts.push(format!(
            "[Fugue Agent Relay from {} ({}) · {}]",
            self.source_agent_label(),
            self.source_block_id,
            self.role.badge()
        ));
        if let Some(path) = relative_file_path.filter(|p| !p.is_empty()) {
            parts.push(format!("Read `{path}` first for the full handoff packet (original user request, previous agent output, tool trajectory, git status, and terminal viewport)."));
        } else {
            let summary = self
                .track_a
                .as_ref()
                .and_then(|a| a.assistant_markdown.clone())
                .or_else(|| self.track_b.as_ref().map(|b| b.viewport_tail.clone()));
            if let Some(summary) = summary.filter(|s| !s.is_empty()) {
                parts.push(format!("Prior context: {}", truncate_inline(&summary, 320)));
            }
        }
        parts.push(self.role.prompt_directive().to_string());
        if !trimmed_note.is_empty() {
            parts.push(format!("Handoff instruction: {trimmed_note}"));
        }
        parts.join(" ")
    }
}

fn empty_cwd_fallback() -> PathBuf {
    if cfg!(windows) {
        std::env::temp_dir()
    } else {
        PathBuf::from("/tmp")
    }
}

/// `String.write(to:atomically: true)`: a temp file beside `path`, renamed over it.
fn write_atomically(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let dir = path.parent().unwrap_or_else(|| Path::new("."));
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let tmp = dir.join(format!(".{name}.tmp-{}", Uuid::new_v4().simple()));
    let result = std::fs::write(&tmp, bytes).and_then(|()| std::fs::rename(&tmp, path));
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    result
}

/// One relay that happened (`AgentRelayRecord`). Pane UUIDs become the server's block ids.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentRelayRecord {
    /// A client's `relay.note` may leave out the id and time: a fresh id, now.
    #[serde(default = "Uuid::new_v4")]
    pub id: Uuid,
    #[serde(default = "Utc::now")]
    pub timestamp: DateTime<Utc>,
    pub source_block_id: String,
    pub target_block_id: String,
    pub source_agent_label: String,
    pub target_harness: AgentRelayHarness,
    pub role: AgentRelayRolePreset,
    pub disposition: AgentRelayDisposition,
    #[serde(default)]
    pub custom_instruction: String,
    #[serde(default)]
    pub packet_path: Option<String>,
}

impl AgentRelayRecord {
    /// A record stamped now with a fresh id (the Swift's property defaults).
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        source_block_id: String,
        target_block_id: String,
        source_agent_label: String,
        target_harness: AgentRelayHarness,
        role: AgentRelayRolePreset,
        disposition: AgentRelayDisposition,
        custom_instruction: String,
        packet_path: Option<String>,
    ) -> Self {
        Self {
            id: Uuid::new_v4(),
            timestamp: Utc::now(),
            source_block_id,
            target_block_id,
            source_agent_label,
            target_harness,
            role,
            disposition,
            custom_instruction,
            packet_path,
        }
    }
}

// MARK: - Source snapshot and builder

/// What the server knows about the relay's source block (the inputs of the Swift's
/// `captureSourceSnapshot(from: pane, in: model)`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AgentRelaySource {
    /// The session's name (`model.workspaceName`).
    pub workspace_name: String,
    /// The server's block id; shown in the packet and kickoff prompt.
    pub block_id: String,
    /// The agent the server detected for the block (id like `claude` or name like
    /// `Claude Code`), if any. New in the server; tried first for the source label.
    pub agent: Option<String>,
    /// The block's foreground program (`pane.programName`).
    pub program_name: String,
    /// The block's title (`pane.title`).
    pub title: String,
    /// The block's label (`pane.label`); empty counts as none.
    pub label: Option<String>,
    /// The block's cwd (`pane.currentDirectory()`).
    pub cwd: String,
    /// The terminal's captured plain text, at most its last [`RELAY_CAPTURE_ROWS`] rows
    /// (`pane.captureTail(maxRows: 64)`). Ignored when the preferences leave out the viewport.
    pub terminal_text: Option<String>,
    /// The agent's latest turn, when the caller has the transcript (the app read the agent's
    /// record itself, `AgentTranscriptTailReader`); see [`relay_transcript_from_structured`].
    pub transcript: Option<AgentRelayTranscript>,
}

/// `AgentRelaySourceSnapshot`: the source's state at the time of the relay.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgentRelaySourceSnapshot {
    pub workspace_name: String,
    pub source_block_id: String,
    pub source_title: String,
    pub source_program: String,
    pub source_agent: Option<String>,
    pub cwd: String,
    pub raw_viewport_capture: Option<String>,
    pub transcript: Option<AgentRelayTranscript>,
    pub preferences: AgentRelayPreferences,
}

impl AgentRelaySourceSnapshot {
    /// `captureSourceSnapshot`: the program falls back to the title, the title shown is the
    /// label when set, and the terminal text is kept only when the viewport is included.
    pub fn capture(source: AgentRelaySource, preferences: &AgentRelayPreferences) -> Self {
        let program = if source.program_name.is_empty() {
            source.title.clone()
        } else {
            source.program_name.clone()
        };
        let display_title = source.label.filter(|l| !l.is_empty()).unwrap_or(source.title);
        Self {
            workspace_name: source.workspace_name,
            source_block_id: source.block_id,
            source_title: display_title,
            source_program: program,
            source_agent: source.agent.filter(|a| !a.is_empty()),
            cwd: source.cwd,
            raw_viewport_capture: if preferences.include_viewport {
                Some(source.terminal_text.unwrap_or_default())
            } else {
                None
            },
            transcript: source.transcript,
            preferences: preferences.clone(),
        }
    }
}

/// `AgentRelayCapturedContext`: the transcript, viewport and git state a packet carries.
/// Capture it once and pass it to several [`assemble_packet`] calls to relay to several agents.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AgentRelayCapturedContext {
    pub track_a: Option<AgentRelayTranscript>,
    pub track_b: Option<AgentRelayViewport>,
    pub git_context: Option<AgentRelayGitContext>,
}

/// What to relay to: the `target`/`disposition`/`role`/`customInstruction` arguments.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgentRelayRequest {
    pub target: AgentRelayHarness,
    pub disposition: AgentRelayDisposition,
    pub role: AgentRelayRolePreset,
    pub custom_instruction: String,
}

/// `AgentRelayBuilder.captureContext`: the transcript as given, the viewport (22 lines) when
/// the preferences include it, and the git state when they include it. Blocks for up to the
/// git runner's timeout; call it off any async executor.
pub fn capture_context(snapshot: &AgentRelaySourceSnapshot, git: &dyn GitRunner) -> AgentRelayCapturedContext {
    let track_b = if snapshot.preferences.include_viewport {
        snapshot
            .raw_viewport_capture
            .as_deref()
            .and_then(|raw| extract_relay_viewport(raw, RELAY_VIEWPORT_LINES))
    } else {
        None
    };
    let git_context = if snapshot.preferences.include_git_context {
        AgentRelayGitContext::capture(&snapshot.cwd, git)
    } else {
        None
    };
    AgentRelayCapturedContext { track_a: snapshot.transcript.clone(), track_b, git_context }
}

/// `AgentRelayBuilder.assemblePacket`: a packet stamped now with a fresh id, written to
/// `<cwd>/.fugue/relay/`. `precomputed_context` skips the capture (and `git` is not called).
/// A failed write leaves `saved_file_path` and `saved_archive_relative_path` None.
pub fn assemble_packet(
    snapshot: &AgentRelaySourceSnapshot,
    request: &AgentRelayRequest,
    precomputed_context: Option<AgentRelayCapturedContext>,
    git: &dyn GitRunner,
) -> AgentRelayPacket {
    assemble_packet_stamped(snapshot, request, precomputed_context, git, Uuid::new_v4(), Utc::now())
}

/// [`assemble_packet`] with the packet's id and creation time given (for tests and replays).
pub fn assemble_packet_stamped(
    snapshot: &AgentRelaySourceSnapshot,
    request: &AgentRelayRequest,
    precomputed_context: Option<AgentRelayCapturedContext>,
    git: &dyn GitRunner,
    id: Uuid,
    created_at: DateTime<Utc>,
) -> AgentRelayPacket {
    let context = precomputed_context.unwrap_or_else(|| capture_context(snapshot, git));
    let mut packet = AgentRelayPacket {
        id,
        created_at,
        workspace_name: snapshot.workspace_name.clone(),
        source_block_id: snapshot.source_block_id.clone(),
        source_title: snapshot.source_title.clone(),
        source_program: snapshot.source_program.clone(),
        source_agent: snapshot.source_agent.clone(),
        cwd: snapshot.cwd.clone(),
        target_harness: request.target,
        disposition: request.disposition,
        role: request.role,
        custom_instruction: request.custom_instruction.clone(),
        track_a: context.track_a,
        track_b: context.track_b,
        git_context: context.git_context,
        saved_file_path: None,
        saved_archive_relative_path: None,
    };
    if let Ok(path) = packet.write_to_workspace_directory() {
        packet.saved_file_path = Some(path.to_string_lossy().into_owned());
        packet.saved_archive_relative_path = Some(format!(".fugue/relay/{}", packet.archive_file_name()));
    }
    packet
}

/// `AgentRelayBuilder.buildPacket`: snapshot the source, capture its context and assemble.
pub fn build_packet(
    source: AgentRelaySource,
    preferences: &AgentRelayPreferences,
    request: &AgentRelayRequest,
    git: &dyn GitRunner,
) -> AgentRelayPacket {
    let snapshot = AgentRelaySourceSnapshot::capture(source, preferences);
    assemble_packet(&snapshot, request, None, git)
}

#[cfg(test)]
#[path = "agent_relay_tests.rs"]
mod tests;
