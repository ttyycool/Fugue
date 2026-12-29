//! Track A: the agent's own record of the conversation, rendered as the "virtual screen" the
//! stream buffer follows (`> prompt`, two-space-indented reply text, `● Tool(detail)` rows), as
//! the app's `AgentVirtualScreenBuilder` (Sources/FugueCodingAgents/AgentTranscriptTrackA.swift)
//! writes it. The transcripts are read by the server's own readers
//! (`dual_track::extract_structured_transcript`: Claude Code, Codex/TRAE, Antigravity, Cursor),
//! not by a port of the app's incremental tail reader.

use std::path::Path;
use std::time::SystemTime;

use chrono::{DateTime, Utc};
use fugue_protocol::BlockSnapshot;

use crate::bridge::card_footer::UsageSnapshot;
use crate::bridge::segmenter::trim_ws_nl;
use crate::card20::truncate_inline;
use crate::dual_track::{extract_structured_transcript, TimelineStepKind, TranscriptTurn, TranscriptTurnKind};

/// The newest user turns a reading keeps (`AgentTranscriptReading.defaultMaxTurns`).
pub const MAX_TURNS: usize = 4;
/// `AntigravityTranscriptRenderer.maxThinkingSummaryLength`.
pub const MAX_THINKING_SUMMARY_LENGTH: usize = 160;

/// One read of a block's agent record.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct TrackAReading {
    /// The virtual screen the stream buffer follows.
    pub lines: Vec<String>,
    /// `<agent>:<session id>` of the conversation (`AgentSessionLocation.identityKey`).
    pub session_key: Option<String>,
    /// When the record last changed.
    pub modified_at: Option<DateTime<Utc>>,
    /// The latest turn's token use and plan limits, when the record has them (`usage`).
    pub usage: Option<UsageSnapshot>,
    /// The conversation's turns, when the record has them (an empty list for a conversation with
    /// none yet). The sync then streams only the turns that came after the topic bound or was
    /// revived, telling them from history by their ids rather than by how the screen changed.
    pub turns: Option<Vec<TranscriptTurn>>,
    /// Lines shown after the turns: a request waiting for the user, as the CLI shows it.
    pub trailer: Vec<String>,
}

/// Whether the server reads the conversations of `agent` (a block's canonical agent id) from its
/// own record (`dual_track::extract_structured_transcript`). The cards of any other agent show
/// its state and the prompts it waits on, not a conversation: its screen is never read as one.
pub fn reads_record_of(agent: Option<&str>) -> bool {
    matches!(agent, Some("claude" | "codex" | "traex" | "agy" | "cursor"))
}

/// Where the sync reads Track A from: the agents' files, or a fake in tests.
pub trait TrackASource: Send + Sync {
    fn read(&self, block: &BlockSnapshot, include_thinking: bool) -> Option<TrackAReading>;

    /// The conversation (`<agent>:<session id>`) the block's agent runs, only from evidence tied
    /// to the block's own processes. A flat group follows its closed tab's conversation into the
    /// tab that resumes it, where a guess (a project's newest log, which a fresh agent in the
    /// same folder shares) would move the group to the wrong tab. By default the reading's key,
    /// for sources whose keys all come from such evidence.
    fn resumed_session_key(&self, block: &BlockSnapshot) -> Option<String> {
        self.read(block, false).and_then(|r| r.session_key)
    }
}

/// The agents' own records, through the server's transcript readers.
pub struct AgentFilesTrackA;

impl TrackASource for AgentFilesTrackA {
    fn resumed_session_key(&self, block: &BlockSnapshot) -> Option<String> {
        process_session_key(block)
    }

    fn read(&self, block: &BlockSnapshot, include_thinking: bool) -> Option<TrackAReading> {
        if block.exited.is_some() || block.agent.is_none() {
            return None;
        }
        let snapshot = extract_structured_transcript(block, "");
        let path = snapshot.source_path.clone()?;
        if !snapshot.source.starts_with("track_a") {
            return None;
        }
        let agent = agent_for_source(&snapshot.source, block.agent.as_deref());
        Some(TrackAReading {
            lines: render_virtual_screen(&snapshot.turns, include_thinking),
            session_key: session_id_from_path(&snapshot.source, &path).map(|id| format!("{agent}:{id}")),
            modified_at: std::fs::metadata(&path)
                .and_then(|m| m.modified())
                .ok()
                .map(|t: SystemTime| DateTime::<Utc>::from(t)),
            usage: super::usage::read_usage(&snapshot.source, Path::new(&path)),
            turns: Some(snapshot.turns),
            trailer: Vec::new(),
        })
    }
}

/// The conversation the block's agent runs, as its own record names it: the agent and the session
/// id the `session_key` is made of (`AgentSessionLocation.identityKey`'s parts). None while the
/// record is not found (no agent, a conversation not written yet, an agent read from its screen).
pub fn conversation_of(block: &BlockSnapshot) -> Option<(String, String)> {
    if block.exited.is_some() || block.agent.is_none() {
        return None;
    }
    let snapshot = extract_structured_transcript(block, "");
    let path = snapshot.source_path.clone()?;
    if !snapshot.source.starts_with("track_a") {
        return None;
    }
    let id = session_id_from_path(&snapshot.source, &path)?;
    Some((agent_for_source(&snapshot.source, block.agent.as_deref()), id))
}

/// The conversation the block's agent runs, as `<agent>:<session id>` (the key a reading of its
/// record carries), from evidence tied to the block's own processes only: Claude Code's session
/// registry in its process's own config folder (`<CLAUDE_CONFIG_DIR or ~/.claude>/sessions/<pid>.json`,
/// `fugue_agents::logs::claude::locate_claude_log`), the session files the agent's processes hold open
/// (Codex, TRAE, Antigravity, Cursor), else a resume argument on its command line
/// (`--resume <id>`, `resume <id>`). Never a project's newest log, as `AgentFilesTrackA::read`
/// falls back to: a fresh agent in the same folder would share it. None while unknown.
pub fn process_session_key(block: &BlockSnapshot) -> Option<String> {
    let home = std::env::var_os("HOME").or_else(|| std::env::var_os("USERPROFILE")).map(std::path::PathBuf::from);
    process_session_key_with(
        block,
        home.as_deref(),
        fugue_pty::locate_agent_session_from_process,
        fugue_pty::read_process_argv,
        &crate::dual_track::process_claude_config_dir,
    )
}

/// `process_session_key` with the home folder, the open-files locator, the argv reader and the
/// reader of a process's `CLAUDE_CONFIG_DIR` given.
pub(crate) fn process_session_key_with(
    block: &BlockSnapshot,
    home: Option<&Path>,
    locate: impl Fn(&str, i32, i32) -> Option<fugue_pty::AgentSessionHint>,
    argv: impl Fn(i32) -> Vec<String>,
    claude_config_dir: fugue_agents::logs::claude::ConfigDirVar,
) -> Option<String> {
    if block.exited.is_some() {
        return None;
    }
    let agent = block.agent.as_deref().filter(|a| reads_record_of(Some(a)))?;
    let from_process = if agent == "claude" {
        let pids = crate::dual_track::claude_process_pids(block);
        home.and_then(|h| fugue_agents::logs::claude::claude_registered_log(h, &pids, claude_config_dir))
            .and_then(|log| log.file_stem().map(|s| s.to_string_lossy().into_owned()))
    } else {
        locate(&block.program_name, block.pid, block.foreground_group)
            .filter(|hint| hint.agent == agent || (is_codex_family(agent) && is_codex_family(&hint.agent)))
            .map(|hint| if is_codex_family(agent) { crate::codex_lookup::main_thread(Path::new(&hint.data_dir), hint.session_id) } else { hint.session_id })
    };
    let id = from_process.or_else(|| resume_argument(agent, &argv(block.foreground_group)))?;
    let id = id.trim();
    if id.is_empty() || id.contains(['/', '\\']) || id.chars().any(char::is_whitespace) {
        return None;
    }
    Some(format!("{agent}:{id}"))
}

fn is_codex_family(agent: &str) -> bool {
    matches!(agent, "codex" | "traex")
}

/// The session a command line resumes: `--resume <id>`, `--resume=<id>`, `-r <id>`,
/// `--session-id <id>`, or Codex's and TRAE's `resume … <id>`. Only an id shaped like the agents'
/// session ids (a UUID): an option's value (`codex resume --model o3 --last`), a prompt or a
/// search term is no session, and taking one would key a group to the wrong conversation.
fn resume_argument(agent: &str, argv: &[String]) -> Option<String> {
    let args = argv.get(1..)?;
    for (i, arg) in args.iter().enumerate() {
        if let Some(id) = arg.strip_prefix("--resume=").or_else(|| arg.strip_prefix("--session-id=")) {
            return Some(id.to_string()).filter(|s| is_session_uuid(s));
        }
        if matches!(arg.as_str(), "--resume" | "-r" | "--session-id") {
            return args.get(i + 1).filter(|v| is_session_uuid(v)).cloned();
        }
        if arg == "resume" && is_codex_family(agent) {
            return args[i + 1..].iter().find(|v| is_session_uuid(v)).cloned();
        }
    }
    None
}

/// `8-4-4-4-12` hexadecimal digits.
fn is_session_uuid(s: &str) -> bool {
    let groups: Vec<&str> = s.split('-').collect();
    groups.len() == 5
        && groups.iter().zip([8, 4, 4, 4, 12]).all(|(g, n)| g.len() == n && g.chars().all(|c| c.is_ascii_hexdigit()))
}

fn agent_for_source(source: &str, block_agent: Option<&str>) -> String {
    match source {
        "track_a_claude" => "claude".into(),
        "track_a_antigravity" => "agy".into(),
        "track_a_cursor" => "cursor".into(),
        _ => block_agent.unwrap_or("codex").to_string(),
    }
}

/// The conversation's id as the record's path names it: Claude's log is `<session id>.jsonl`,
/// Codex's `rollout-<time>-<thread id>.jsonl`, Antigravity's lives in `brain/<id>/`, Cursor's
/// store directory is the chat's (`chats/<workspace hash>/<chat id>/store.db`).
pub fn session_id_from_path(source: &str, path: &str) -> Option<String> {
    let p = Path::new(path);
    let stem = p.file_stem()?.to_string_lossy().into_owned();
    let id = match source {
        "track_a_claude" => stem,
        "track_a_codex" => {
            if stem.len() >= 36 && stem.is_char_boundary(stem.len() - 36) {
                stem[stem.len() - 36..].to_string()
            } else {
                stem
            }
        }
        "track_a_antigravity" => {
            let parts: Vec<String> = p.components().map(|c| c.as_os_str().to_string_lossy().into_owned()).collect();
            let at = parts.iter().position(|c| c == "brain")?;
            parts.get(at + 1)?.clone()
        }
        // The record is the chat's `store.db`, so its folder names the chat. Every Cursor
        // conversation used to share the key `cursor:store.db`, and a resumed one could take
        // another tab's topic.
        "track_a_cursor" if p.file_name().is_some_and(|n| n.to_string_lossy().starts_with("store.db")) => {
            p.parent()?.file_name()?.to_string_lossy().into_owned()
        }
        _ => p.file_name()?.to_string_lossy().into_owned(),
    };
    (!id.is_empty()).then_some(id)
}

/// `AgentVirtualScreenBuilder`.
#[derive(Debug, Default)]
pub struct VirtualScreenBuilder {
    pub lines: Vec<String>,
    last_was_tool: bool,
}

impl VirtualScreenBuilder {
    pub fn append_prompt(&mut self, text: &str) {
        let prompt: Vec<&str> = trim_ws_nl(text).split('\n').collect();
        let Some(first) = prompt.first() else { return };
        if first.is_empty() && prompt.len() <= 1 {
            return;
        }
        let mut block = vec![format!("> {first}")];
        block.extend(prompt[1..].iter().map(|l| if l.is_empty() { String::new() } else { format!("  {l}") }));
        self.append(block, false);
    }

    pub fn append_reply(&mut self, text: &str) {
        let reply = trim_ws_nl(text);
        if reply.is_empty() {
            return;
        }
        let block = reply.split('\n').map(|l| if l.is_empty() { String::new() } else { format!("  {l}") }).collect();
        self.append(block, false);
    }

    pub fn append_thinking_summary(&mut self, text: &str) {
        let summary = truncate_inline(text, MAX_THINKING_SUMMARY_LENGTH);
        if summary.is_empty() {
            return;
        }
        self.append(vec![format!("  💭 {summary}")], false);
    }

    pub fn append_tool(&mut self, name: &str, detail: &str) {
        let safe: String = name.chars().filter(|c| c.is_alphanumeric() || matches!(c, '_' | ':' | '-')).collect();
        let clean = truncate_inline(detail, 60).replace('(', "（").replace(')', "）");
        self.append(vec![format!("● {}({clean})", if safe.is_empty() { "Tool" } else { &safe })], true);
    }

    pub fn append_notice(&mut self, text: &str) {
        let lines: Vec<String> = text.split('\n').map(|l| truncate_inline(l, 300)).filter(|l| !l.is_empty()).collect();
        let Some(first) = lines.first() else { return };
        let stripped = first.trim_start_matches(|c: char| c == '⚠' || c == '\u{FE0F}' || c.is_whitespace());
        if stripped.is_empty() {
            return;
        }
        let mut block = vec![format!("  ⚠ {stripped}")];
        block.extend(lines[1..].iter().map(|l| format!("  {l}")));
        self.append(block, false);
    }

    fn append(&mut self, block: Vec<String>, is_tool: bool) {
        if block.is_empty() {
            return;
        }
        if !self.lines.is_empty() && !(is_tool && self.last_was_tool) {
            self.lines.push(String::new());
        }
        self.lines.extend(block);
        self.last_was_tool = is_tool;
    }
}

/// The newest `MAX_TURNS` user turns and what followed them, as the agents' terminals show them.
pub fn render_virtual_screen(turns: &[TranscriptTurn], include_thinking: bool) -> Vec<String> {
    let user_starts: Vec<usize> =
        turns.iter().enumerate().filter(|(_, t)| t.kind == TranscriptTurnKind::User).map(|(i, _)| i).collect();
    let from = if user_starts.len() > MAX_TURNS { user_starts[user_starts.len() - MAX_TURNS] } else { 0 };
    let mut screen = VirtualScreenBuilder::default();
    for turn in &turns[from..] {
        match turn.kind {
            TranscriptTurnKind::User => screen.append_prompt(&turn.text),
            TranscriptTurnKind::System => screen.append_notice(&turn.text),
            TranscriptTurnKind::Command => {}
            TranscriptTurnKind::Assistant => {
                if turn.steps.is_empty() {
                    if include_thinking {
                        if let Some(thinking) = turn.thinking.as_deref() {
                            screen.append_thinking_summary(thinking);
                        }
                    }
                    for tool in &turn.tools {
                        screen.append_tool(&tool.name, &tool.detail);
                    }
                    screen.append_reply(&turn.text);
                    continue;
                }
                for step in &turn.steps {
                    match step.kind {
                        TimelineStepKind::Thinking => {
                            if include_thinking {
                                if let Some(text) = step.text.as_deref() {
                                    screen.append_thinking_summary(text);
                                }
                            }
                        }
                        TimelineStepKind::Tool => {
                            if let Some(tool) = &step.tool {
                                screen.append_tool(&tool.name, &tool.detail);
                            }
                        }
                        TimelineStepKind::Commentary | TimelineStepKind::Text => {
                            if let Some(text) = step.text.as_deref() {
                                screen.append_reply(text);
                            }
                        }
                    }
                }
            }
        }
    }
    screen.lines
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dual_track::{TimelineStep, ToolSummary};

    fn turn(kind: TranscriptTurnKind, text: &str) -> TranscriptTurn {
        TranscriptTurn {
            id: String::new(),
            kind,
            text: text.into(),
            thinking: None,
            tools: Vec::new(),
            steps: Vec::new(),
            images: Vec::new(),
        }
    }

    #[test]
    fn turns_render_as_the_agents_screen() {
        let mut reply = turn(TranscriptTurnKind::Assistant, "");
        reply.steps = vec![
            TimelineStep { id: "1".into(), kind: TimelineStepKind::Thinking, text: Some("plan it".into()), tool: None },
            TimelineStep {
                id: "2".into(),
                kind: TimelineStepKind::Tool,
                text: None,
                tool: Some(ToolSummary { name: "Bash".into(), detail: "ls (all)".into() }),
            },
            TimelineStep {
                id: "3".into(),
                kind: TimelineStepKind::Tool,
                text: None,
                tool: Some(ToolSummary { name: "Read".into(), detail: "a.rs".into() }),
            },
            TimelineStep { id: "4".into(), kind: TimelineStepKind::Text, text: Some("Done.\n\nAll good".into()), tool: None },
        ];
        let lines = render_virtual_screen(&[turn(TranscriptTurnKind::User, "list files"), reply], false);
        assert_eq!(
            lines,
            vec!["> list files", "", "● Bash(ls （all）)", "● Read(a.rs)", "", "  Done.", "", "  All good"]
        );
    }

    #[test]
    fn only_the_newest_four_user_turns_are_kept() {
        let turns: Vec<TranscriptTurn> = (0..6).map(|i| turn(TranscriptTurnKind::User, &format!("q{i}"))).collect();
        let lines = render_virtual_screen(&turns, false);
        assert_eq!(lines.first().map(String::as_str), Some("> q2"));
    }

    #[test]
    fn session_ids_come_from_the_record_paths() {
        assert_eq!(session_id_from_path("track_a_claude", "/h/.claude/projects/x/abc-1.jsonl").as_deref(), Some("abc-1"));
        assert_eq!(
            session_id_from_path(
                "track_a_codex",
                "/h/.codex/sessions/2026/01/01/rollout-2026-01-01T10-00-00-0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b.jsonl"
            )
            .as_deref(),
            Some("0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b")
        );
        assert_eq!(
            session_id_from_path("track_a_antigravity", "/d/brain/conv-9/.system_generated/logs/transcript.jsonl").as_deref(),
            Some("conv-9")
        );
        assert_eq!(
            session_id_from_path("track_a_cursor", "/h/.cursor/chats/0a1b/9f1e2d3c-1111-4222-8333-444455556666/store.db")
                .as_deref(),
            Some("9f1e2d3c-1111-4222-8333-444455556666"),
            "a Cursor chat is named by its folder, not by its store file"
        );
    }

    fn agent_block(agent: &str, program: &str) -> BlockSnapshot {
        serde_json::from_value(serde_json::json!({
            "block_id": "block:a", "window_id": "window:a", "session_id": "session:work", "title": program,
            "label": null, "program_name": program, "cwd": "/tmp/repo", "cols": 80, "rows": 24, "cell_width": 8,
            "cell_height": 16, "pid": 4100, "foreground_group": 4200, "starting": false, "exited": null,
            "output_seq": 0, "statuses": {}, "agent": agent
        }))
        .unwrap()
    }

    fn no_hint(_: &str, _: i32, _: i32) -> Option<fugue_pty::AgentSessionHint> {
        None
    }

    fn no_argv(_: i32) -> Vec<String> {
        Vec::new()
    }

    /// A process whose `CLAUDE_CONFIG_DIR` is not set.
    fn unset(_: i32) -> Option<Option<String>> {
        Some(None)
    }

    /// The key a closed tab's group follows comes only from the agent's own processes: Claude's
    /// session registry, the session files the agent holds open, a resume argument. A project's
    /// newest log (which a fresh `claude` in the same folder shares) is never used.
    #[test]
    fn the_session_a_group_follows_comes_only_from_the_agents_own_processes() {
        let home = std::env::temp_dir().join(format!("fugue-track-a-home-{}", uuid::Uuid::new_v4().simple()));
        let project = home.join(".claude/projects").join(fugue_agents::logs::claude::encode_claude_project_dir("/tmp/repo"));
        std::fs::create_dir_all(&project).unwrap();
        std::fs::write(project.join("old-session.jsonl"), "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"hi\"}}\n").unwrap();
        let claude = agent_block("claude", "claude");

        // Only the project's newest log: no key (the reading would have used it).
        assert_eq!(process_session_key_with(&claude, Some(&home), no_hint, no_argv, &unset), None);

        // The registry of the agent's process names its session.
        let sessions = home.join(".claude/sessions");
        std::fs::create_dir_all(&sessions).unwrap();
        std::fs::write(sessions.join("4200.json"), r#"{"sessionId":"resumed-1","cwd":"/tmp/repo"}"#).unwrap();
        assert_eq!(process_session_key_with(&claude, Some(&home), no_hint, no_argv, &unset).as_deref(), Some("claude:resumed-1"));
        std::fs::remove_file(sessions.join("4200.json")).unwrap();

        // A resume argument on the command line.
        let resumed = "5d1c2b3a-4e5f-4a6b-8c7d-9e0f1a2b3c4d";
        let argv = move |pid: i32| {
            assert_eq!(pid, 4200, "the foreground job's command line");
            vec!["claude".to_string(), "--resume".to_string(), resumed.to_string()]
        };
        assert_eq!(process_session_key_with(&claude, Some(&home), no_hint, argv, &unset), Some(format!("claude:{resumed}")));
        let not_an_id = |_: i32| vec!["claude".to_string(), "--resume".to_string(), "resumed-2".to_string()];
        assert_eq!(process_session_key_with(&claude, Some(&home), no_hint, not_an_id, &unset), None, "not a session id");
        let picker = |_: i32| vec!["claude".to_string(), "--resume".to_string()];
        assert_eq!(process_session_key_with(&claude, Some(&home), no_hint, picker, &unset), None, "the picker names no session");
        let search = |_: i32| vec!["claude".to_string(), "-r".to_string(), "fix the build".to_string()];
        assert_eq!(process_session_key_with(&claude, Some(&home), no_hint, search, &unset), None, "a search term is no session id");

        // Codex and TRAE: the thread its processes hold open, keyed like the reading of its record.
        let thread = "0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b";
        let hint = |agent: &'static str| {
            move |_: &str, pid: i32, pgrp: i32| {
                assert_eq!((pid, pgrp), (4100, 4200));
                Some(fugue_pty::AgentSessionHint { agent: agent.into(), session_id: thread.into(), data_dir: "/d".into() })
            }
        };
        let codex = agent_block("codex", "codex");
        assert_eq!(process_session_key_with(&codex, None, hint("codex"), no_argv, &unset), Some(format!("codex:{thread}")));
        let trae = agent_block("traex", "trae");
        assert_eq!(process_session_key_with(&trae, None, hint("traex"), no_argv, &unset), Some(format!("traex:{thread}")));
        assert_eq!(process_session_key_with(&codex, None, hint("cursor"), no_argv, &unset), None, "another agent's files");
        let resume = |_: i32| vec!["codex".to_string(), "resume".to_string(), thread.to_string()];
        assert_eq!(process_session_key_with(&codex, None, no_hint, resume, &unset), Some(format!("codex:{thread}")));
        // An option's value, `--last` or a prompt is no thread id.
        let words = |list: &'static [&'static str]| move |_: i32| list.iter().map(|w| w.to_string()).collect::<Vec<_>>();
        let model = words(&["codex", "resume", "--model", "o3", "--last"]);
        assert_eq!(process_session_key_with(&codex, None, no_hint, model, &unset), None, "an option's value");
        let prompt = words(&["codex", "resume", "--last", "continue"]);
        assert_eq!(process_session_key_with(&codex, None, no_hint, prompt, &unset), None, "a prompt");
        let both = words(&["codex", "resume", "-m", "o3", "0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"]);
        assert_eq!(process_session_key_with(&codex, None, no_hint, both, &unset), Some(format!("codex:{thread}")));

        // No agent, an agent whose record the server does not read, or an exited block: none.
        let mut exited = agent_block("claude", "claude");
        exited.exited = Some(0);
        let always = |_: i32| vec!["claude".to_string(), "--resume".to_string(), "x".to_string()];
        assert_eq!(process_session_key_with(&exited, Some(&home), no_hint, always, &unset), None);
        let mut shell = agent_block("claude", "zsh");
        shell.agent = None;
        assert_eq!(process_session_key_with(&shell, Some(&home), no_hint, always, &unset), None);
        assert_eq!(process_session_key_with(&agent_block("gemini", "gemini"), Some(&home), no_hint, always, &unset), None);
        let _ = std::fs::remove_dir_all(&home);
    }

    /// Claude Code started with its own config folder (`CLAUDE_CONFIG_DIR=… claude`, a wrapper):
    /// the session it registered there names its conversation, found by its own environment. A
    /// registration for its pid under `~/.claude` (another, ended process's) never does.
    #[test]
    fn claudes_session_is_read_from_its_own_config_dir() {
        let root = std::env::temp_dir().join(format!("fugue-track-a-config-{}", uuid::Uuid::new_v4().simple()));
        let home = root.join("home");
        let custom = root.join("claude-work");
        for config in [home.join(".claude"), custom.clone()] {
            std::fs::create_dir_all(config.join("sessions")).unwrap();
        }
        std::fs::write(home.join(".claude/sessions/4200.json"), r#"{"sessionId":"other-session","cwd":"/tmp/repo"}"#).unwrap();
        std::fs::write(custom.join("sessions/4200.json"), r#"{"sessionId":"own-session","cwd":"/tmp/repo"}"#).unwrap();
        let claude = agent_block("claude", "claude");
        let custom_var = custom.to_string_lossy().into_owned();
        let own_dir = move |pid: i32| Some((pid == 4200).then(|| custom_var.clone()));
        assert_eq!(
            process_session_key_with(&claude, Some(&home), no_hint, no_argv, &own_dir).as_deref(),
            Some("claude:own-session")
        );
        // Not registered (yet) in its own folder: no key.
        std::fs::remove_file(custom.join("sessions/4200.json")).unwrap();
        assert_eq!(process_session_key_with(&claude, Some(&home), no_hint, no_argv, &own_dir), None);
        let _ = std::fs::remove_dir_all(&root);
    }

    /// The same with a real process: its `CLAUDE_CONFIG_DIR` is read from its environment.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[test]
    fn a_live_claudes_config_dir_is_read_from_its_environment() {
        let root = std::env::temp_dir().join(format!("fugue-track-a-live-{}", uuid::Uuid::new_v4().simple()));
        let home = root.join("home");
        let custom = root.join("claude work");
        std::fs::create_dir_all(home.join(".claude/sessions")).unwrap();
        std::fs::create_dir_all(custom.join("sessions")).unwrap();
        // This test binary, not `/bin/sleep`: macOS withholds the environment of Apple's binaries.
        let mut child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "bridge::sync::track_a::tests::claude_env_probe_child", "--ignored", "--test-threads=1", "-q"])
            .env("FUGUE_CLAUDE_ENV_PROBE_CHILD", "1")
            .env("CLAUDE_CONFIG_DIR", &custom)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let pid = child.id() as i32;
        std::fs::write(custom.join(format!("sessions/{pid}.json")), r#"{"sessionId":"live-session","cwd":"/tmp/repo"}"#).unwrap();
        let mut claude = agent_block("claude", "claude");
        claude.pid = pid;
        claude.foreground_group = pid;
        let key = process_session_key_with(&claude, Some(&home), no_hint, no_argv, &crate::dual_track::process_claude_config_dir);
        let _ = child.kill();
        let _ = child.wait();
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(key.as_deref(), Some("claude:live-session"));
    }

    /// Not a test of its own: the process `a_live_claudes_config_dir_is_read_from_its_environment`
    /// starts, alive for as long as that test reads it.
    #[test]
    #[ignore]
    fn claude_env_probe_child() {
        if std::env::var_os("FUGUE_CLAUDE_ENV_PROBE_CHILD").is_some() {
            std::thread::sleep(std::time::Duration::from_secs(10));
        }
    }
}
