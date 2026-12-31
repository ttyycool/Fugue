//! Saved conversation turns for Agents and searchable lines for Find. Server blocks resolve on their own host.
//! A direct local Codex PTY must identify its thread explicitly in its title.
use super::*;
pub(crate) mod approval;
pub(crate) mod background;
pub(crate) mod composer;
pub(crate) mod earlier;
pub(crate) mod photo;
pub(crate) mod questions;
use serde_json::Value;
use std::collections::VecDeque;
use std::path::Path;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Transcript {
    pub agent: String,
    pub lines: VecDeque<Arc<str>>,
}

pub(crate) mod steps;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Message {
    pub id: String,
    pub images: Vec<photo::Photo>,
    pub role: Role,
    // The printable text alone, separate from any command output or work log.
    pub text: String,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Role {
    User,
    Assistant(Option<Arc<steps::Sequence>>),
    Command(Option<String>),
    System,
    Notice,
}
impl Message {
    pub(crate) fn provisional(&self) -> bool {
        self.id.starts_with("deck-pending-") || self.id.starts_with("deck-queued-")
    }
    pub(crate) fn is_user(&self) -> bool {
        matches!(self.role, Role::User)
    }
    pub(crate) fn dialogue(&self) -> bool {
        matches!(self.role, Role::User | Role::Assistant(_))
    }
    pub(crate) fn sequence(&self) -> Option<&steps::Sequence> {
        match &self.role {
            Role::Assistant(seq) => seq.as_deref(),
            _ => None,
        }
    }
}

// Find indexes the dialogue alone. Only Agents requests full presentation records.
fn server_messages(data: &Value) -> Option<Vec<Message>> {
    messages_for(data, false)
}
fn deck_messages(data: &Value) -> Option<Vec<Message>> {
    messages_for(data, true)
}
fn messages_for(data: &Value, deck: bool) -> Option<Vec<Message>> {
    if !data["source"].as_str()?.starts_with("track_a_") {
        return None;
    }
    let turns = data["turns"].as_array()?;
    let agent = data["agent_name"].as_str().unwrap_or_default();
    // Find indexes a bounded tail. A Deck page can cover more than 200 turns.
    let recent = if deck {
        &turns[..]
    } else {
        &turns[turns.len().saturating_sub(200)..]
    };
    Some(
        recent
            .iter()
            .filter_map(|turn| {
                let text = turn["text"].as_str().unwrap_or_default();
                let role = match turn["kind"].as_str()? {
                    "user" => Role::User,
                    "assistant" => Role::Assistant(if deck {
                        steps::Sequence::read(turn, agent, text).map(Arc::new)
                    } else {
                        None
                    }),
                    "command" if deck => Role::Command(
                        turn["output"]
                            .as_str()
                            .filter(|s| !s.is_empty())
                            .map(str::to_owned),
                    ),
                    "system" if deck => Role::System,
                    "notice" if deck => Role::Notice,
                    _ => return None,
                };
                let images = if deck && matches!(role, Role::User) {
                    photo::metadata(turn)
                } else {
                    Vec::new()
                };
                if images.is_empty()
                    && text.trim().is_empty()
                    && !matches!(role, Role::Assistant(Some(_)))
                {
                    return None;
                }
                Some(Message {
                    id: if deck {
                        turn["id"].as_str().unwrap_or_default().to_owned()
                    } else {
                        String::new()
                    },
                    images,
                    role,
                    text: text.to_owned(),
                })
            })
            .collect(),
    )
}

impl Transcript {
    fn from_turns<'a>(name: &str, turns: impl Iterator<Item = &'a str>) -> Option<Self> {
        let lines: VecDeque<_> = turns
            .flat_map(str::lines)
            .map(str::trim_end)
            .map(Arc::from)
            .collect();
        if lines.is_empty() {
            return None;
        }
        let agent = name
            .trim()
            .chars()
            .filter(|c| !c.is_control())
            .take(48)
            .collect();
        Some(Self { agent, lines })
    }
    fn server(data: Value) -> Option<Self> {
        let messages = server_messages(&data)?;
        Self::from_turns(
            data["agent_name"].as_str().unwrap_or_default(),
            messages.iter().map(|m| m.text.as_str()),
        )
    }
}

pub(super) fn full_thread_id(title: &str) -> Option<Uuid> {
    let mut ids = title
        .split(|c: char| !(c.is_ascii_hexdigit() || c == '-'))
        .filter(|s| s.len() == 36)
        .filter_map(|s| Uuid::parse_str(s).ok());
    let id = ids.next()?;
    ids.all(|other| other == id).then_some(id)
}

#[derive(Clone)]
enum Origin {
    Host(Arc<FugueClient>, String),
    Local(Uuid),
}
#[derive(Clone)]
pub(crate) struct Target {
    origin: Origin,
    program: String,
    group: i32,
    thread: Option<Uuid>,
}
impl PartialEq for Target {
    fn eq(&self, other: &Self) -> bool {
        self.program == other.program
            && self.group == other.group
            && self.thread == other.thread
            && match (&self.origin, &other.origin) {
                (Origin::Host(a, x), Origin::Host(b, y)) => Arc::ptr_eq(a, b) && x == y,
                (Origin::Local(a), Origin::Local(b)) => a == b,
                _ => false,
            }
    }
}
#[derive(Default, PartialEq)]
pub(crate) struct Screen {
    pub text: String,
    pub spans: Vec<(std::ops::Range<usize>, gpui::HighlightStyle)>,
}
impl TerminalPane {
    #[cfg(any(test, feature = "visual-tests"))]
    pub(crate) fn agents_screen(&self) -> String {
        self.agents_frame(false).text
    }

    pub(crate) fn agents_input(&self, epoch: u64, bytes: &[u8]) -> bool {
        self.write_input_if_current(bytes, Some(epoch))
    }

    // Read the live VT independently of scrollback, selection and grid ownership.
    // Style ranges use UTF-8 offsets, never terminal column indices.
    pub(crate) fn agents_frame(&self, dark: bool) -> Screen {
        let theme = if dark {
            FugueTheme::default_dark()
        } else {
            FugueTheme::default_light()
        };
        let state = self.inner.lock().unwrap();
        let grid = state.term.grid();
        let overrides = state.term.colors();
        let mut screen = Screen::default();
        let mut end = 0;
        for row in 0..state.rows {
            for col in 0..state.cols {
                let cell = &grid[TermPoint::new(Line(row as i32), Column(col as usize))];
                if cell.flags.contains(CellFlags::WIDE_CHAR_SPACER) {
                    continue;
                }
                if cell.flags.contains(CellFlags::HIDDEN) || cell.c == '\u{10eeee}' {
                    screen.text.push(' ');
                    continue;
                }
                let start = screen.text.len();
                screen.text.push(cell.c);
                if let Some(extra) = cell.zerowidth() {
                    screen.text.extend(extra.iter().copied());
                }
                let fg = program_color(cell.fg, overrides);
                let bg = program_color(cell.bg, overrides);
                let inverse = cell.flags.contains(CellFlags::INVERSE);
                let background = if inverse {
                    Some(resolve_ansi_color(fg, theme, true))
                } else {
                    resolve_ansi_bg(bg, theme)
                };
                if background.is_some() || cell.c != ' ' || screen.text.len() > start + 1 {
                    end = screen.text.len();
                }
                let color = if inverse {
                    Some(resolve_ansi_color(bg, theme, false))
                } else if fg != AnsiColor::Named(NamedColor::Foreground) {
                    Some(resolve_ansi_color(fg, theme, true))
                } else {
                    None
                };
                let style = gpui::HighlightStyle {
                    color,
                    background_color: background,
                    font_weight: cell
                        .flags
                        .contains(CellFlags::BOLD)
                        .then_some(gpui::FontWeight::BOLD),
                    font_style: cell
                        .flags
                        .contains(CellFlags::ITALIC)
                        .then_some(gpui::FontStyle::Italic),
                    ..Default::default()
                };
                if style != gpui::HighlightStyle::default() {
                    if let Some((range, prev)) = screen.spans.last_mut() {
                        if *prev == style && range.end == start {
                            range.end = screen.text.len();
                            continue;
                        }
                    }
                    screen.spans.push((start..screen.text.len(), style));
                }
            }
            screen.text.truncate(end);
            while screen.spans.last().is_some_and(|(r, _)| r.start >= end) {
                screen.spans.pop();
            }
            if let Some((r, _)) = screen.spans.last_mut() {
                r.end = r.end.min(end);
            }
            screen.text.push('\n');
            end += 1;
        }
        screen
            .text
            .truncate(screen.text.trim_end_matches('\n').len());
        screen
    }

    pub(crate) fn transcript_target(&self) -> Option<Target> {
        if self.exit.finished() {
            return None;
        }
        let program = self.program_name.lock().ok()?.clone();
        if !title::coding_agent(&program) {
            return None;
        }
        let (group, thread) = {
            let state = self.title.lock().ok()?;
            (state.group, full_thread_id(state.current_report()))
        };
        let origin = match self.backend.lock().ok()?.as_ref()? {
            Backend::Server {
                client, block_id, ..
            } if client.supports_transcript() && client.is_connected() => {
                Origin::Host(client.clone(), block_id.clone())
            }
            Backend::Local { .. } if crate::program::normalize(&program) == "codex" => {
                Origin::Local(thread?)
            }
            _ => return None,
        };
        Some(Target {
            origin,
            program,
            group,
            thread,
        })
    }
}
impl Target {
    #[cfg(test)]
    pub(crate) fn fixture(thread: Uuid) -> Self {
        Self {
            origin: Origin::Local(thread),
            program: "codex".into(),
            group: 1,
            thread: Some(thread),
        }
    }

    pub(crate) fn load(&self) -> Option<Transcript> {
        if let Origin::Host(client, block) = &self.origin {
            return Transcript::server(
                client
                    .call_rpc("block.transcript", serde_json::json!({"block_id":block}))
                    .ok()?,
            );
        }
        let messages = self.messages()?;
        Transcript::from_turns("Codex", messages.iter().map(|m| m.text.as_str()))
    }

    pub(crate) fn messages(&self) -> Option<Vec<Message>> {
        match &self.origin {
            Origin::Host(client, block) => server_messages(
                &client
                    .call_rpc("block.transcript", serde_json::json!({"block_id":block}))
                    .ok()?,
            ),
            Origin::Local(id) => {
                let home = std::env::var_os("CODEX_HOME")
                    .filter(|s| !s.is_empty())
                    .map(PathBuf::from)
                    .or_else(|| dirs::home_dir().map(|p| p.join(".codex")))?;
                local_rollout(&home, *id)
            }
        }
    }
}

// UUIDv7 timestamps narrow the lookup to a single date and its time-zone
// neighbours. Never infer a conversation from the latest file or the cwd.
fn local_rollout(home: &Path, id: Uuid) -> Option<Vec<Message>> {
    read_local(&rollout_path(home, id)?, id)
}

fn rollout_path(home: &Path, id: Uuid) -> Option<PathBuf> {
    if id.get_version_num() != 7 {
        return None;
    }
    let ms = (id.as_u128() >> 80) as i64;
    let date = time::OffsetDateTime::from_unix_timestamp(ms / 1000)
        .ok()?
        .date();
    let suffix = format!("-{id}.jsonl");
    let sessions = home.join("sessions").canonicalize().ok()?;
    for day in [Some(date), date.previous_day(), date.next_day()]
        .into_iter()
        .flatten()
    {
        let folder = sessions
            .join(format!("{:04}", day.year()))
            .join(format!("{:02}", day.month() as u8))
            .join(format!("{:02}", day.day()));
        let Ok(entries) = std::fs::read_dir(folder) else {
            continue;
        };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if !name.starts_with("rollout-")
                || !name.ends_with(&suffix)
                || !entry.file_type().is_ok_and(|t| t.is_file())
            {
                continue;
            }
            let path = entry.path().canonicalize().ok()?;
            if path.starts_with(&sessions) {
                return Some(path);
            }
        }
    }
    None
}

fn read_local(path: &Path, id: Uuid) -> Option<Vec<Message>> {
    read_rollout(path, id, None)
}

fn verified_rollout(path: &Path, id: Uuid) -> Option<(std::io::BufReader<std::fs::File>, u64)> {
    use std::io::{BufRead, BufReader, Read};
    let file = std::fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    let mut reader = BufReader::new(file);
    let mut header = String::new();
    reader
        .by_ref()
        .take(1024 * 1024)
        .read_line(&mut header)
        .ok()?;
    let meta: Value = serde_json::from_str(&header).ok()?;
    if meta["type"] != "session_meta" || meta["payload"]["id"] != id.to_string() {
        return None;
    }
    Some((reader, len))
}

fn read_rollout(path: &Path, id: Uuid, page: Option<&mut earlier::Tail>) -> Option<Vec<Message>> {
    use std::io::{Read, Seek, SeekFrom};
    let (mut reader, len) = verified_rollout(path, id)?;
    // Validate the exact session header first, even for Deck's cached log reader.
    if let Some(page) = page {
        let log = fugue_conversations::deck_log::codex_end(path);
        let recent = &log.turns;
        if recent.iter().any(|t| {
            matches!(t.kind, "user" | "system" | "notice" | "command")
                || t.kind == "assistant" && !t.text.is_empty()
        }) {
            let data = serde_json::json!({"source":"track_a_codex","agent_name":"Codex",
                "earlier_offset": log.earlier_offset, "turns":fugue_conversations::deck_log::wire_turns(recent)});
            *page = earlier::Tail::read(&data);
            return deck_messages(&data);
        }
    }
    const LIMIT: u64 = 8 * 1024 * 1024;
    if len > LIMIT {
        reader.seek(SeekFrom::Start(len - LIMIT)).ok()?;
    }
    let mut tail = Vec::new();
    reader.take(LIMIT).read_to_end(&mut tail).ok()?;
    let mut messages = Vec::new();
    // The first line may start mid-character and the last may still be
    // streaming. Parse each record independently, newest first.
    for line in tail.rsplit(|&b| b == b'\n') {
        let Ok(record) = serde_json::from_slice::<Value>(line) else {
            continue;
        };
        let payload = &record["payload"];
        let Some(message) = conversation_text(&record["type"], payload) else {
            continue;
        };
        let user = match payload["type"].as_str() {
            Some("item_completed") => payload["item"]["type"] == "UserMessage",
            Some("message") => payload["role"] == "user",
            _ => payload["type"] == "user_message",
        };
        let message = Message {
            id: String::new(),
            images: Vec::new(),
            role: if user {
                Role::User
            } else {
                Role::Assistant(None)
            },
            text: message,
        };
        if message.text.trim().is_empty() || messages.last() == Some(&message) {
            continue;
        }
        messages.push(message);
        if messages.len() == 200 {
            break;
        }
    }
    messages.reverse();
    Some(messages)
}

fn conversation_text(kind: &Value, payload: &Value) -> Option<String> {
    let parts = match (kind.as_str()?, payload["type"].as_str()?) {
        ("event_msg", "user_message" | "agent_message") => {
            return payload["message"].as_str().map(str::to_owned)
        }
        ("event_msg", "item_completed") => {
            let item = &payload["item"];
            match item["type"].as_str()? {
                "AgentMessage" | "UserMessage" => item["content"].as_array()?,
                _ => return None,
            }
        }
        ("response_item", "message")
            if matches!(payload["role"].as_str(), Some("user" | "assistant")) =>
        {
            payload["content"].as_array()?
        }
        _ => return None,
    };
    Some(
        parts
            .iter()
            .filter(|p| {
                matches!(
                    p["type"].as_str(),
                    Some("input_text" | "output_text" | "text" | "Text")
                )
            })
            .filter_map(|p| p["text"].as_str())
            .collect::<Vec<_>>()
            .join("\n"),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn agents_preview_respects_wide_and_concealed_characters() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output("中文e\u{301}\r\nnext\x1b[8msecret\x1b[0m".as_bytes());
        assert_eq!(pane.agents_screen(), "中文e\u{301}\nnext");
    }

    #[test]
    fn agents_colors_use_byte_ranges_and_do_not_include_hidden_text() {
        let (pane, _) = TerminalPane::fixture_focus();
        pane.fixture_output("A中\x1b[1;31m红e\u{301}\x1b[0m\x1b[8msecret\x1b[0m\r\nB".as_bytes());
        let frame = pane.agents_frame(false);
        assert_eq!(frame.text, "A中红e\u{301}\nB");
        assert_eq!(frame.spans.len(), 1);
        let (range, style) = &frame.spans[0];
        assert_eq!(&frame.text[range.clone()], "红e\u{301}");
        assert!(style.color.is_some());
        assert_eq!(style.font_weight, Some(gpui::FontWeight::BOLD));
    }

    #[test]
    fn structured_records_keep_recent_dialogue_only() {
        let mut turns = vec![json!({"kind":"user","text":"discarded"})];
        for i in 0..197 {
            turns.push(json!({"kind":"assistant","text":format!("item {i}")}));
        }
        turns.extend([
            json!({"kind":"system","text":"system-only"}),
            json!({"kind":"command","text":"command-only"}),
            json!({"kind":"user","text":"user text\nSecond line","tools":[{"text":"tool-only"}]}),
        ]);
        let mut data = json!({"source":"track_a_app_server","agent_name":"Codex","turns":turns});
        let conversation = server_messages(&data).unwrap();
        assert_eq!(conversation.len(), 198);
        assert!(!conversation[0].is_user());
        assert_eq!(
            conversation.last().unwrap(),
            &Message {
                id: String::new(),
                images: Vec::new(),
                role: Role::User,
                text: "user text\nSecond line".into()
            }
        );
        let parsed = Transcript::server(data.clone()).unwrap();
        assert_eq!(parsed.lines.len(), 199);
        assert_eq!(&*parsed.lines[0], "item 0");
        assert_eq!(&**parsed.lines.back().unwrap(), "Second line");
        data["source"] = json!("track_b_viewport");
        assert!(Transcript::server(data).is_none());
    }
    #[test]
    fn only_agents_gets_ordered_command_error_and_interruption_events() {
        let v = json!({"source":"track_a_claude","turns":[{"kind":"command","text":"/usage","output":"ok"},{"kind":"system","text":"failed"},{"kind":"notice","text":"已中断"},{"kind":"assistant","text":"ready"},{"kind":"unknown","text":"ignore"}]});
        assert_eq!(server_messages(&v).unwrap().len(), 1);
        let rows = deck_messages(&v).unwrap();
        assert_eq!(rows.len(), 4);
        assert_eq!(rows[0].role, Role::Command(Some("ok".into())));
        assert_eq!(rows[1].role, Role::System);
        assert_eq!(rows[2].role, Role::Notice);
        assert!(rows[3].dialogue() && !rows[3].is_user());
    }

    #[test]
    fn alternate_screen_merges_history_by_source_and_excludes_live_duplicates() {
        let (p, _wire) = TerminalPane::fixture_focus();
        let transcript = Transcript::from_turns(
            "Codex",
            ["trace from log\n\ntrace common\ntrace live"].into_iter(),
        )
        .unwrap();
        let scan = || p.search_with_transcript("trace", Some(&transcript));
        p.fixture_output(b"trace live");
        let primary = scan();
        assert_eq!((primary.total(), primary.history.total), (1, 0));
        p.fixture_output(b"\x1b[?1049h\x1b[Htrace common\r\ntrace in screen");
        p.refresh_revision(std::time::Instant::now() + std::time::Duration::from_secs(1));
        p.fixture_output(b"\x1b[H\x1b[2Jtrace live");
        p.refresh_revision(std::time::Instant::now() + std::time::Duration::from_secs(1));
        let merged = scan();
        assert_eq!((merged.total(), merged.history.total), (1, 3));
        assert!(merged.history.alternate);
        assert_eq!(merged.history.agent.as_deref(), Some("Codex"));
        assert_eq!(
            merged
                .history
                .hits
                .iter()
                .map(|hit| hit.text.as_ref())
                .collect::<Vec<_>>(),
            ["trace common", "trace from log", "trace in screen"]
        );
        assert_eq!(
            merged.history.hits[0].copy(true),
            "trace from log\ntrace common\ntrace live"
        );
        let screen_only = p.search_with_transcript("in screen", Some(&transcript));
        assert_eq!(screen_only.history.agent, None);
        p.fixture_output(b"\x1b[?1049l");
        let saved = p.search_with_transcript("from log", Some(&transcript));
        assert_eq!(saved.history.selected, Some(0));
        assert!(!saved.history.alternate);
    }
    #[test]
    fn local_rollout_requires_one_complete_thread_and_matching_header() {
        let temp = tempfile::tempdir().unwrap();
        let id = Uuid::parse_str("019b76da-a800-7123-8910-001122334455").unwrap();
        let other = Uuid::new_v4();
        assert_eq!(
            full_thread_id(&format!("Fix it | {id} | project")),
            Some(id)
        );
        assert_eq!(full_thread_id(&format!("{other} | {id}")), None);
        assert_eq!(full_thread_id("019b76da-a800-7123-8910-…"), None);
        let date = time::OffsetDateTime::from_unix_timestamp(((id.as_u128() >> 80) / 1000) as i64)
            .unwrap()
            .date();
        let folder = temp
            .path()
            .join("sessions")
            .join(date.to_string().replace('-', "/"));
        std::fs::create_dir_all(&folder).unwrap();
        let path = folder.join(format!("rollout-test-{id}.jsonl"));
        let record = |key: Uuid| {
            let items = [
                json!({"type":"session_meta","payload":{"id":key.to_string()}}),
                json!({"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Build 42"}]}}),
                json!({"type":"response_item","payload":{"type":"function_call","name":"ignore"}}),
                json!({"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"完成"}]}}),
            ];
            std::fs::write(
                &path,
                items
                    .iter()
                    .map(Value::to_string)
                    .collect::<Vec<_>>()
                    .join("\n"),
            )
            .unwrap();
        };
        record(other);
        assert!(local_rollout(temp.path(), id).is_none());
        record(id);
        let log = local_rollout(temp.path(), id).unwrap();
        assert_eq!(
            log.iter()
                .map(|m| (m.is_user(), m.text.as_str()))
                .collect::<Vec<_>>(),
            [(true, "Build 42"), (false, "完成")]
        );
    }
}
