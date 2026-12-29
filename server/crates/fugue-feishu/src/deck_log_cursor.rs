//! Cursor chats as Fugue Agents reads them (`DeckCursorTranscript.swift`), in Deck's wire shape.
//!
//! Cursor's CLI agent keeps each chat in SQLite, `~/.cursor/chats/<md5 of the folder>/<chat
//! id>/store.db`: `meta` row `0` is hex of JSON naming `latestRootBlobId`; `blobs` holds
//! content-addressed records. The root blob is protobuf whose field 1 lists, in order, the 32-byte
//! ids of the messages in the agent's context; each message is JSON in the AI SDK's shape (`role`
//! system / user / assistant / tool; `content` a string or parts: `text`, `reasoning`,
//! `tool-call`, `tool-result`, `image`).
//!
//! - The chat's end (`cursor_end`): its latest `MAX_RETURNED_TURNS` turns, with `earlier_offset`
//!   when it has more (`parseCursorLog` / `cursorStoreRead`), kept while the store and its `-wal`
//!   are unchanged (Cursor writes through the WAL: the log changes before the database does).
//! - Earlier turns (`cursor_earlier`): every turn before the one at place `before`, at once, as
//!   Deck's `earlierCursorTurns` does (the chat is read whole anyway).
//!
//! Offsets (`Turn::at`, `earlier_offset`, `before`) are a turn's first message's place in the
//! root's list of messages (Deck's `logOffset` for Cursor), not bytes.
//!
//! A prompt's pasted images are registered here by hash (`fetch_image` reads their bytes back
//! from the store); `turn_images::fetch` must fall back to it for `block.turn_image` to serve them.

use super::{
    append_or_merge_assistant_steps, claude_tool, int, stamp, step, summarize_dictionary_input, truncate, truncate_message, ParsedLog, Stamp,
    Tool, Turn, MAX_RETURNED_TURNS,
};
use crate::turn_images::{hash_of, image_dimensions, TurnImage};
use base64::Engine;
use parking_lot::Mutex;
use rusqlite::types::ValueRef;
use rusqlite::{Connection, OpenFlags, OptionalExtension};
use serde_json::{Map, Value};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

// MARK: - Entry points

/// The chat's latest turns as Deck reads them, and the place of the first among all of them when
/// there are more. Kept while the store and its `-wal` are unchanged.
pub fn cursor_end(store: &Path) -> Arc<ParsedLog> {
    type Entry = ((Option<Stamp>, Option<Stamp>), Arc<ParsedLog>);
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, Entry>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    let now = (stamp(store), stamp(&wal_path(store)));
    if now.0.is_none() {
        return Arc::new(ParsedLog::default());
    }
    if let Some((s, log)) = cache.lock().get(store) {
        if *s == now {
            return log.clone();
        }
    }
    let log = Arc::new(end_of(all_turns(store).unwrap_or_default()));
    let mut c = cache.lock();
    if c.len() >= 8 && !c.contains_key(store) {
        c.clear();
    }
    c.insert(store.to_path_buf(), (now, log.clone()));
    log
}

/// Every turn of the chat before the one at place `before` (a message's place in the chat, what
/// `earlier_offset` gives), and no `earlier_offset`: the rest of the chat at once.
pub fn cursor_earlier(store: &Path, before: u64) -> ParsedLog {
    let turns = all_turns(store).unwrap_or_default().into_iter().filter(|t| t.at.unwrap_or(0) < before).collect();
    ParsedLog { turns, earlier_offset: None, side_chat: None }
}

/// The bytes and type of a prompt image a Cursor chat read here reported, read again from its
/// store (`DeckTurnImages.data(for:)`, `.cursorStore`). None when no chat reported it, or the
/// store no longer holds it.
pub fn fetch_image(hash: &str) -> Option<(String, Vec<u8>)> {
    let (store, blob_id, part) = images().lock().locations.get(hash).cloned()?;
    let conn = open(&store)?;
    let data = blob(&conn, "SELECT data FROM blobs WHERE id = ?1", Some(&blob_id))?;
    let message: Value = serde_json::from_slice(&data).ok()?;
    let parts = message.get("content")?.as_array()?;
    let image = parts.iter().filter(|p| is_image_part(p)).nth(part)?;
    let (bytes, media) = image_bytes(image)?;
    if hash_of(&bytes) != hash {
        return None;
    }
    let media = sniff_media_type(&bytes).map(String::from).or(media).unwrap_or_else(|| "image/png".into());
    Some((media, bytes))
}

/// `fetch_image`, with the bytes as base64 (what `block.turn_image` answers).
pub fn fetch_image_base64(hash: &str) -> Option<(String, String)> {
    fetch_image(hash).map(|(media, bytes)| (media, base64::engine::general_purpose::STANDARD.encode(bytes)))
}

fn end_of(mut all: Vec<Turn>) -> ParsedLog {
    if all.is_empty() {
        return ParsedLog::default();
    }
    let total = all.len();
    let kept = all.split_off(total.saturating_sub(MAX_RETURNED_TURNS));
    let earlier_offset = if kept.len() < total { kept[0].at } else { None };
    ParsedLog { turns: kept, earlier_offset, side_chat: None }
}

fn all_turns(store: &Path) -> Option<Vec<Turn>> {
    let records = message_records(store)?;
    let ids: Vec<String> = records.iter().map(|r| r.0.clone()).collect();
    let mut st = FoldState::default();
    for (offset, (_, message)) in records.iter().enumerate() {
        fold_message(message, offset as u64, &ids, store, &mut st);
    }
    Some(st.turns)
}

// MARK: - The store

fn wal_path(store: &Path) -> PathBuf {
    PathBuf::from(format!("{}-wal", store.display()))
}

/// The chat's database, read-only. A chat its agent has closed has no `-wal` / `-shm` beside it,
/// and a WAL database opened read-only cannot make them: it is opened as a file nothing writes to.
fn open(store: &Path) -> Option<Connection> {
    let closed = !wal_path(store).exists();
    let conn = if closed {
        let mut uri = String::from("file:");
        for b in store.to_string_lossy().bytes() {
            if b.is_ascii_alphanumeric() || b"/-._~!$&'()*+,;=:@".contains(&b) && b != b'?' {
                uri.push(b as char);
            } else {
                uri.push_str(&format!("%{b:02X}"));
            }
        }
        uri.push_str("?immutable=1");
        Connection::open_with_flags(uri, OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_URI | OpenFlags::SQLITE_OPEN_NO_MUTEX).ok()?
    } else {
        Connection::open_with_flags(store, OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX).ok()?
    };
    let _ = conn.busy_timeout(std::time::Duration::from_millis(200));
    Some(conn)
}

/// The first column of the first row, as bytes (a text or a blob).
fn blob(conn: &Connection, sql: &str, arg: Option<&str>) -> Option<Vec<u8>> {
    let read = |row: &rusqlite::Row| -> rusqlite::Result<Option<Vec<u8>>> {
        Ok(match row.get_ref(0)? {
            ValueRef::Blob(b) | ValueRef::Text(b) => Some(b.to_vec()),
            _ => None,
        })
    };
    let found = match arg {
        Some(a) => conn.query_row(sql, [a], read),
        None => conn.query_row(sql, [], read),
    };
    found.optional().ok().flatten().flatten()
}

/// The messages the chat's root lists, in order, with the id of the blob each is
/// (`cursorMessageRecords`). A listed blob missing or not a JSON object is skipped.
fn message_records(store: &Path) -> Option<Vec<(String, Value)>> {
    let conn = open(store)?;
    let meta_hex = blob(&conn, "SELECT value FROM meta WHERE key = '0'", None)?;
    let meta: Value = serde_json::from_slice(&hex_decode(std::str::from_utf8(&meta_hex).ok()?)?).ok()?;
    let root_id = meta.get("latestRootBlobId")?.as_str()?;
    let root = blob(&conn, "SELECT data FROM blobs WHERE id = ?1", Some(root_id))?;
    let mut stmt = conn.prepare("SELECT data FROM blobs WHERE id = ?1").ok()?;
    let mut out = vec![];
    for id in root_message_ids(&root) {
        let data: Option<Vec<u8>> = stmt
            .query_row([&id], |row| {
                Ok(match row.get_ref(0)? {
                    ValueRef::Blob(b) | ValueRef::Text(b) => Some(b.to_vec()),
                    _ => None,
                })
            })
            .ok()
            .flatten();
        let Some(data) = data.filter(|d| d.first() == Some(&b'{')) else { continue };
        if let Ok(message @ Value::Object(_)) = serde_json::from_slice::<Value>(&data) {
            out.push((id, message));
        }
    }
    Some(out)
}

/// Field 1 of the root record: 32-byte message ids, as lowercase hex, in order.
fn root_message_ids(root: &[u8]) -> Vec<String> {
    let mut index = 0usize;
    let mut ids = vec![];
    let varint = |index: &mut usize| -> Option<u64> {
        let (mut value, mut shift) = (0u64, 0u32);
        while *index < root.len() && shift < 64 {
            let b = root[*index];
            *index += 1;
            value |= ((b & 0x7f) as u64) << shift;
            if b < 0x80 {
                return Some(value);
            }
            shift += 7;
        }
        None
    };
    while index < root.len() {
        let Some(key) = varint(&mut index) else { break };
        match key & 7 {
            0 => {
                if varint(&mut index).is_none() {
                    return ids;
                }
            }
            1 => index = index.saturating_add(8),
            5 => index = index.saturating_add(4),
            2 => {
                let Some(len) = varint(&mut index) else { return ids };
                let len = len as usize;
                if index.saturating_add(len) > root.len() {
                    return ids;
                }
                if key >> 3 == 1 && len == 32 {
                    ids.push(root[index..index + 32].iter().map(|b| format!("{b:02x}")).collect());
                }
                index += len;
            }
            _ => return ids,
        }
    }
    ids
}

fn hex_decode(hex: &str) -> Option<Vec<u8>> {
    let bytes = hex.as_bytes();
    if bytes.len() % 2 != 0 {
        return None;
    }
    let nibble = |c: u8| match c {
        b'0'..=b'9' => Some(c - b'0'),
        b'a'..=b'f' => Some(c - b'a' + 10),
        b'A'..=b'F' => Some(c - b'A' + 10),
        _ => None,
    };
    bytes.chunks_exact(2).map(|p| Some(nibble(p[0])? << 4 | nibble(p[1])?)).collect()
}

// MARK: - Images

#[derive(Default)]
struct Images {
    /// By where the image is (`store|blob|part`): blobs are named by their content, so an image
    /// found once is never decoded again.
    found: HashMap<String, TurnImage>,
    /// By hash: where to read its bytes again.
    locations: HashMap<String, (PathBuf, String, usize)>,
}

fn images() -> &'static Mutex<Images> {
    static IMAGES: OnceLock<Mutex<Images>> = OnceLock::new();
    IMAGES.get_or_init(|| Mutex::new(Images::default()))
}

fn is_image_part(part: &Value) -> bool {
    match part.get("type").and_then(Value::as_str) {
        Some("image") => true,
        Some("file") => media_of(part).is_some_and(|m| m.starts_with("image/")),
        _ => false,
    }
}

fn media_of(part: &Value) -> Option<&str> {
    part.get("mimeType").or_else(|| part.get("mediaType")).and_then(Value::as_str)
}

/// The bytes of an image part (`cursorImageBytes`): Cursor CLI writes a `Uint8Array` as
/// `{"__type": "Uint8Array", "hex": …}`; a `Buffer.toJSON()`, base64 and data URLs are read too.
fn image_bytes(part: &Value) -> Option<(Vec<u8>, Option<String>)> {
    let media = media_of(part).map(String::from);
    if !is_image_part(part) {
        return None;
    }
    let payload = part.get("image").or_else(|| part.get("data"))?;
    if let Some(object) = payload.as_object() {
        if let Some(bytes) = object.get("hex").and_then(Value::as_str).and_then(hex_decode) {
            return Some((bytes, media));
        }
        let list = object.get("data")?.as_array()?;
        return list.iter().map(|v| v.as_i64().map(|n| n as u8)).collect::<Option<Vec<u8>>>().map(|b| (b, media));
    }
    let text = payload.as_str()?;
    let b64 = base64::engine::general_purpose::STANDARD;
    if let Some(rest) = text.strip_prefix("data:") {
        if let Some((header, data)) = rest.split_once(',') {
            if let Some(kind) = header.strip_suffix(";base64") {
                if let Ok(bytes) = b64.decode(data) {
                    return Some((bytes, if kind.is_empty() { media } else { Some(kind.to_string()) }));
                }
            }
        }
    }
    b64.decode(text).ok().map(|b| (b, media))
}

fn sniff_media_type(bytes: &[u8]) -> Option<&'static str> {
    if bytes.starts_with(&[0x89, b'P', b'N', b'G']) {
        Some("image/png")
    } else if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
        Some("image/jpeg")
    } else if bytes.starts_with(b"GIF8") {
        Some("image/gif")
    } else if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        Some("image/webp")
    } else {
        None
    }
}

/// The images of a user message stored as blob `blob_id` (`cursorUserImages`).
fn user_images(parts: &[Value], blob_id: Option<&str>, store: &Path) -> Vec<TurnImage> {
    parts
        .iter()
        .filter(|p| is_image_part(p))
        .enumerate()
        .filter_map(|(index, part)| {
            let key = blob_id.map(|b| format!("{}|{b}|{index}", store.display()));
            if let Some(found) = key.as_ref().and_then(|k| images().lock().found.get(k).cloned()) {
                return Some(found);
            }
            let (bytes, media) = image_bytes(part)?;
            let (width, height) = image_dimensions(&bytes)?;
            let image = TurnImage {
                hash: hash_of(&bytes),
                media_type: sniff_media_type(&bytes).map(String::from).or(media).unwrap_or_else(|| "image/png".into()),
                width,
                height,
                bytes: bytes.len(),
            };
            if let (Some(key), Some(blob_id)) = (key, blob_id) {
                let mut reg = images().lock();
                if reg.found.len() >= 4000 {
                    reg.found.clear();
                }
                reg.found.insert(key, image.clone());
                reg.locations.insert(image.hash.clone(), (store.to_path_buf(), blob_id.to_string(), index));
            }
            Some(image)
        })
        .collect()
}

// MARK: - The fold (`cursorTurns` / `foldCursorMessage`)

#[derive(Default)]
struct FoldState {
    turns: Vec<Turn>,
    seq: u64,
}

/// A message's parts: a string content is one text part; a list with anything but objects is none.
fn parts_of(message: &Value) -> Vec<Value> {
    match message.get("content") {
        Some(Value::String(text)) => vec![serde_json::json!({ "type": "text", "text": text })],
        Some(Value::Array(list)) if list.iter().all(Value::is_object) => list.clone(),
        _ => vec![],
    }
}

/// One message of the chat, the one at place `offset`, folded into the turns so far.
fn fold_message(message: &Value, offset: u64, ids: &[String], store: &Path, st: &mut FoldState) {
    match message.get("role").and_then(Value::as_str) {
        Some("user") => {
            let content = parts_of(message);
            let raw = content
                .iter()
                .filter(|p| p.get("type").and_then(Value::as_str) == Some("text"))
                .filter_map(|p| p.get("text").and_then(Value::as_str))
                .collect::<Vec<_>>()
                .join("\n");
            if let Some(text) = user_query(&raw) {
                st.seq += 1;
                let blob_id = ids.get(offset as usize).map(String::as_str);
                let mut turn = Turn::new(format!("cursor-u-{}", st.seq), "user", truncate_message(&text));
                turn.images = user_images(&content, blob_id, store);
                st.turns.push(turn);
            }
        }
        Some("assistant") => {
            // One message is one step of the model: its reasoning, its words, its calls.
            let content = parts_of(message);
            let model = content.iter().find_map(|p| p.pointer("/providerOptions/cursor/modelName").and_then(Value::as_str)).map(String::from);
            let says_something = content
                .iter()
                .any(|p| p.get("type").and_then(Value::as_str) == Some("text") && !p.get("text").and_then(Value::as_str).unwrap_or("").trim().is_empty());
            let mut steps = vec![];
            for part in &content {
                match part.get("type").and_then(Value::as_str) {
                    Some("reasoning") => {
                        // Hidden reasoning comes empty, with only a signature.
                        let text = part.get("text").and_then(Value::as_str).unwrap_or("").trim();
                        if text.is_empty() {
                            continue;
                        }
                        st.seq += 1;
                        let id = format!("cursor-step-{}", st.seq);
                        if reasoning_is_narration(text, model.as_deref(), says_something) {
                            steps.push(step(id, "commentary", Some(truncate_message(text)), None, None));
                        } else {
                            steps.push(step(id, "thinking", Some(truncate(text, 2400)), None, None));
                        }
                    }
                    Some("text") => {
                        let text = part.get("text").and_then(Value::as_str).unwrap_or("").trim();
                        if text.is_empty() {
                            continue;
                        }
                        st.seq += 1;
                        steps.push(step(format!("cursor-step-{}", st.seq), "text", Some(truncate_message(text)), None, None));
                    }
                    Some("tool-call") => {
                        st.seq += 1;
                        let name = part.get("toolName").and_then(Value::as_str).unwrap_or("tool");
                        let empty = Map::new();
                        let args = part.get("args").and_then(Value::as_object).unwrap_or(&empty);
                        let item = part.get("toolCallId").and_then(Value::as_str).map(String::from).unwrap_or_else(|| format!("cursor-call-{}", st.seq));
                        steps.push(step(format!("cursor-step-{}", st.seq), "tool", None, Some(cursor_tool(name, args)), Some(item)));
                    }
                    _ => {}
                }
            }
            append_or_merge_assistant_steps(steps, "cursor", &mut st.seq, &mut st.turns);
        }
        Some("tool") => {
            for part in parts_of(message).iter().filter(|p| p.get("type").and_then(Value::as_str) == Some("tool-result")) {
                let Some(call_id) = part.get("toolCallId").and_then(Value::as_str) else { continue };
                let text = match part.get("result") {
                    Some(Value::String(s)) => s.clone(),
                    None => String::new(),
                    // `JSONSerialization` with sorted keys: it writes `/` as `\/`.
                    Some(other) => serde_json::to_string(other).unwrap_or_default().replace('/', "\\/"),
                };
                attach_result(call_id, part.get("toolName").and_then(Value::as_str).unwrap_or(""), &text, &mut st.turns);
            }
        }
        _ => {}
    }
    for turn in st.turns.iter_mut().rev() {
        if turn.at.is_some() {
            break;
        }
        turn.at = Some(offset);
    }
}

/// What the user typed: the `<user_query>` blocks. Messages without one are context Cursor adds;
/// a `<system_notification>` (a background task finished) carries a query Cursor wrote itself.
fn user_query(raw: &str) -> Option<String> {
    if raw.contains("<system_notification>") {
        return None;
    }
    let mut queries = vec![];
    let mut rest = raw;
    while let Some(open) = rest.find("<user_query>") {
        let after = &rest[open + "<user_query>".len()..];
        let Some(close) = after.find("</user_query>") else { break };
        queries.push(after[..close].trim());
        rest = &after[close + "</user_query>".len()..];
    }
    let text = queries.into_iter().filter(|q| !q.is_empty()).collect::<Vec<_>>().join("\n\n");
    (!text.is_empty()).then_some(text)
}

/// `reasoningIsNarration`: a step's reasoning is its narration when the step says nothing else and
/// the reasoning is a titled summary ("**Title**\n\n…"), or the model is Gemini's.
fn reasoning_is_narration(reasoning: &str, model: Option<&str>, step_has_text: bool) -> bool {
    if step_has_text {
        return false;
    }
    let text = reasoning.trim();
    if text.is_empty() || text == "I'm thinking through how to approach this." {
        return false;
    }
    let first_line = text.split('\n').next().unwrap_or("").trim_matches(|c: char| c.is_whitespace() && c != '\n' && c != '\r');
    let titled = first_line.chars().count() > 4
        && first_line.starts_with("**")
        && first_line.ends_with("**")
        && !first_line[2..first_line.len() - 2].contains("**");
    titled || model.is_some_and(|m| m.to_lowercase().contains("gemini"))
}

/// Cursor's tools in the shape Deck shows Claude Code's (`cursorTool`).
fn cursor_tool(name: &str, args: &Map<String, Value>) -> Tool {
    let mut input = args.clone();
    let mut set = |key: &str, from: &str| match args.get(from) {
        Some(v) => {
            input.insert(key.to_string(), v.clone());
        }
        None => {
            input.remove(key);
        }
    };
    let claude_name = match name {
        "Shell" => "Bash",
        "Read" => {
            set("file_path", "path");
            "Read"
        }
        "StrReplace" => {
            set("file_path", "path");
            "Edit"
        }
        "Write" => {
            set("file_path", "path");
            set("content", "contents");
            "Write"
        }
        "Glob" => {
            set("pattern", "glob_pattern");
            set("path", "target_directory");
            "Glob"
        }
        "WebSearch" => {
            set("query", "search_term");
            "WebSearch"
        }
        "AwaitShell" => {
            let mut tool = Tool { name: "AwaitShell".into(), detail: "等待命令输出".into(), ..Tool::default() };
            if let Some(ms) = args.get("block_until_ms").and_then(int) {
                tool.result_summary = Some(format!("{}s", ms / 1000));
            }
            return tool;
        }
        "CreateGoal" => {
            let objective = args.get("objective").and_then(Value::as_str).unwrap_or("").trim();
            let detail = if objective.is_empty() { "创建目标".to_string() } else { truncate(objective, 140) };
            return Tool { name: "Goal".into(), detail, ..Tool::default() };
        }
        "UpdateGoal" => {
            let status = args.get("status").and_then(Value::as_str).unwrap_or("").to_lowercase();
            let detail = if status == "complete" { "目标已完成" } else { "恢复目标" };
            return Tool { name: "Goal".into(), detail: detail.into(), ..Tool::default() };
        }
        "CallDynamicTool" => match args.get("toolName").and_then(Value::as_str) {
            Some(inner) => {
                let empty = Map::new();
                let inner_args = args.get("arguments").and_then(Value::as_object).unwrap_or(&empty);
                if ["CreateGoal", "UpdateGoal", "TodoWrite"].contains(&inner) {
                    return cursor_tool(inner, inner_args);
                }
                let mut tool = Tool { name: inner.to_string(), detail: summarize_dictionary_input(Some(&Value::Object(inner_args.clone()))), ..Tool::default() };
                if let Some(ns) = args.get("namespace").and_then(Value::as_str).filter(|n| !n.is_empty() && *n != "cursor") {
                    tool.detail = if tool.detail.is_empty() { ns.to_string() } else { format!("{ns} · {}", tool.detail) };
                }
                return tool;
            }
            None => name,
        },
        _ => name,
    };
    claude_tool(claude_name, Some(&input), None)
}

/// A tool's result on its call (`attachCursorResult`): a command's exit code, duration and output;
/// other output cut at 2400 characters, an error when it starts with "Error:".
fn attach_result(call_id: &str, tool_name: &str, text: &str, turns: &mut [Turn]) {
    for turn in turns.iter_mut().rev().filter(|t| t.kind == "assistant") {
        let Some(s) = turn.steps.iter().rposition(|s| s.item_id.as_deref() == Some(call_id)) else { continue };
        let Some(mut tool) = turn.steps[s].tool.clone() else { continue };
        let trimmed = text.trim();
        if tool_name == "Shell" || tool.name == "Bash" {
            let (exit_code, output, duration) = shell_result(trimmed);
            tool.exit_code = exit_code;
            tool.duration_ms = duration;
            if exit_code.is_some_and(|c| c != 0) {
                tool.is_error = Some(true);
            }
            if !output.is_empty() {
                tool.output = Some(truncate(&output, 2400));
            }
        } else if tool_name == "TodoWrite" || tool.todos.is_some() {
            // The result repeats the list the call already shows.
        } else if !trimmed.is_empty() {
            if trimmed.starts_with("Error:") {
                tool.is_error = Some(true);
            }
            tool.output = Some(truncate(trimmed, 2400));
        }
        if let Some(i) = turn.tools.iter().position(|t| t.name == tool.name && t.detail == tool.detail) {
            turn.tools[i] = tool.clone();
        }
        turn.steps[s].tool = Some(tool);
        return;
    }
}

/// `Exit code: 1\n\nCommand output:\n\n```\n…\n```\n\nCommand completed in 721 ms.…`
fn shell_result(text: &str) -> (Option<i64>, String, Option<i64>) {
    let number = |rest: &str, sign: bool| -> Option<i64> {
        let digits: String = rest.chars().take_while(|c| c.is_numeric() || (sign && *c == '-')).collect();
        digits.parse().ok()
    };
    let exit_code = text.find("Exit code: ").and_then(|at| number(&text[at + "Exit code: ".len()..], true));
    let mut output = text;
    if let Some(start) = text.find("Command output:") {
        let after = &text[start + "Command output:".len()..];
        output = match (after.find("```"), after.rfind("```")) {
            (Some(open), Some(close)) if open + 3 <= close => &after[open + 3..close],
            _ => after,
        };
    }
    let duration = text.find("Command completed in ").and_then(|at| number(&text[at + "Command completed in ".len()..], false));
    (exit_code, output.trim().to_string(), duration)
}

#[cfg(test)]
mod tests {
    use super::super::wire_turns;
    use super::*;
    use serde_json::json;
    use sha2::{Digest, Sha256};

    /// A 48 x 32 PNG (a checkerboard), as `scripts/web-deck-fixtures/cursor.py` pastes it.
    const PNG_48X32: &str = "iVBORw0KGgoAAAANSUhEUgAAADAAAAAgCAIAAADbtmxLAAAARklEQVR42u3WsQkAIAwEwOzjpg7oICLYukAsxSIHXz7kqiTR+kgz107zuh9AQEDlQL8G3/pAQED1QDY1EBCQf8jpAAIqDjqHUDjEi1W0EQAAAABJRU5ErkJggg==";

    fn hex(bytes: &[u8]) -> String {
        bytes.iter().map(|b| format!("{b:02x}")).collect()
    }

    /// A store at `path` whose root lists `messages`, blobs named by the SHA-256 of their content as
    /// Cursor names them. `wal`: left in WAL mode with the writer open (returned), as a live agent
    /// leaves it.
    fn write_store(path: &Path, messages: &[Value], wal: bool) -> Option<Connection> {
        let _ = std::fs::remove_file(path);
        let _ = std::fs::remove_file(wal_path(path));
        let _ = std::fs::remove_file(format!("{}-shm", path.display()));
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let conn = Connection::open(path).unwrap();
        if wal {
            conn.query_row("PRAGMA journal_mode=WAL", [], |_| Ok(())).unwrap();
        }
        conn.execute_batch("CREATE TABLE blobs (id TEXT PRIMARY KEY, data BLOB); CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);").unwrap();
        list_messages(&conn, messages);
        if wal {
            Some(conn)
        } else {
            drop(conn);
            None
        }
    }

    /// Stores the messages not stored yet and points the chat's root at them all.
    fn list_messages(conn: &Connection, messages: &[Value]) {
        let mut root = vec![];
        for m in messages {
            let data = serde_json::to_vec(m).unwrap();
            let id = Sha256::digest(&data);
            root.extend([0x0a, 0x20]);
            root.extend_from_slice(&id);
            conn.execute("INSERT OR IGNORE INTO blobs VALUES (?1, ?2)", rusqlite::params![hex(&id), data]).unwrap();
        }
        root.extend([0x50, 0x01]); // another field, skipped
        let root_id = hex(&Sha256::digest(&root));
        conn.execute("INSERT OR IGNORE INTO blobs VALUES (?1, ?2)", rusqlite::params![root_id, root]).unwrap();
        let meta = json!({ "agentId": "6f1c2a8e-3b4d-4e5f-9a10-0123456789ab", "latestRootBlobId": root_id, "name": "Toolbar alignment", "mode": "default" });
        conn.execute("INSERT OR REPLACE INTO meta VALUES ('0', ?1)", [hex(meta.to_string().as_bytes())]).unwrap();
    }

    fn scratch(name: &str) -> PathBuf {
        std::env::temp_dir().join(format!("fugue-deck-cursor-{}-{name}", std::process::id())).join("store.db")
    }

    fn prompt(text: &str, time: &str) -> Value {
        json!({ "role": "user", "content": [{ "type": "text", "text": format!("<timestamp>Monday, Dec 14, 2026, {time} (UTC+8)</timestamp>\n<user_query>\n{text}\n</user_query>") }] })
    }

    fn call(id: &str, name: &str, args: Value) -> Value {
        json!({ "type": "tool-call", "toolCallId": id, "toolName": name, "args": args })
    }

    fn result(id: &str, name: &str, result: Value) -> Value {
        json!({ "type": "tool-result", "toolCallId": id, "toolName": name, "result": result })
    }

    fn assistant(parts: Value) -> Value {
        json!({ "role": "assistant", "content": parts })
    }

    fn tool(parts: Value) -> Value {
        json!({ "role": "tool", "content": parts })
    }

    /// The chat `scripts/web-deck-fixtures/cursor.py` writes (keep the two the same): 40 short
    /// exchanges, then a prompt with a pasted image answered with each kind of Cursor tool and
    /// their results, a finished background task's notification, and a second prompt.
    pub(super) fn fixture_messages(cwd: &str) -> Vec<Value> {
        let png = base64::engine::general_purpose::STANDARD.decode(PNG_48X32).unwrap();
        let mut m = vec![
            json!({ "role": "system", "content": "You are an AI coding assistant, powered by GPT-5. You operate in Cursor." }),
            json!({ "role": "user", "content": format!("<user_info>\nOS Version: darwin 25.5.0\nShell: zsh\nWorkspace Path: {cwd}\n</user_info>") }),
        ];
        for i in 1..=40 {
            m.push(prompt(&format!("Step {i}: check module {i}"), &format!("9:{i:02} AM")));
            m.push(assistant(json!([{ "type": "text", "text": format!("Module {i} looks fine.") }])));
        }
        let long = (1..=60).map(|i| format!("{i}. alignmentGuide(_:computeValue:) adjusts a view's guide; result line {i} with more words to fill it")).collect::<Vec<_>>().join("\n");
        let source = (10..=49).map(|i| format!("{i:>6}|        Button(\"Item {i}\") {{ }}.padding(.leading, 8)")).collect::<Vec<_>>().join("\n");
        m.extend([
            json!({ "role": "user", "content": [
                { "type": "image", "image": { "__type": "Uint8Array", "hex": hex(&png) }, "mimeType": "image/png" },
                { "type": "text", "text": "<timestamp>Monday, Dec 14, 2026, 10:00 AM (UTC+8)</timestamp>\n<user_query>\n[Image #1] 这个按钮的对齐不对，帮我修一下\n</user_query>" },
            ], "providerOptions": { "cursor": { "requestId": "9a2cef40-0928-4a25-83b5-9fe536d0ec62" } } }),
            assistant(json!([
                { "type": "reasoning", "text": "", "signature": "sig-hidden" },
                { "type": "reasoning", "text": "**Inspecting the toolbar layout**\n\nI'm looking for the view that lays out the toolbar buttons.", "providerOptions": { "cursor": { "modelName": "gpt-5" } } },
                call("c-glob", "Glob", json!({ "glob_pattern": "**/*Toolbar*.swift", "target_directory": format!("{cwd}/Sources") })),
                call("c-read", "Read", json!({ "path": format!("{cwd}/Sources/Toolbar.swift"), "offset": 10, "limit": 40 })),
            ])),
            tool(json!([
                result("c-glob", "Glob", json!("Result of search in 'Sources' (total 1 file):\n- Sources/Toolbar.swift")),
                result("c-read", "Read", json!(source)),
            ])),
            assistant(json!([
                { "type": "reasoning", "text": "The first button uses a leading padding of 12 while the others use 8.", "providerOptions": { "cursor": { "modelName": "gpt-5" } } },
                { "type": "text", "text": "第一个按钮的左边距写成了 12，其他按钮是 8。我来改成一致。" },
                call("c-edit", "StrReplace", json!({ "path": format!("{cwd}/Sources/Toolbar.swift"), "old_string": "Button(\"Back\") { }\n    .padding(.leading, 12)", "new_string": "Button(\"Back\") { }\n    .padding(.leading, 8)" })),
            ])),
            tool(json!([result("c-edit", "StrReplace", json!(format!("The file {cwd}/Sources/Toolbar.swift has been updated.")))])),
            assistant(json!([
                { "type": "reasoning", "text": "Building the package to check the change compiles.", "providerOptions": { "cursor": { "modelName": "gemini-3-pro" } } },
                call("c-build", "Shell", json!({ "command": "swift build", "description": "Build the package", "working_directory": cwd })),
            ])),
            tool(json!([result("c-build", "Shell", json!("Exit code: 0\n\nCommand output:\n\n```\nBuilding for debugging...\n[3/3] Linking App\nBuild complete! (3.21s)\n```\n\nCommand completed in 3412 ms.\n\nShell state (cwd, env vars) persists for subsequent calls."))])),
            assistant(json!([call("c-test", "Shell", json!({ "command": "swift test --filter ToolbarTests" }))])),
            tool(json!([result("c-test", "Shell", json!("Exit code: 1\n\nCommand output:\n\n```\nTest Case 'ToolbarTests.testInsets' failed (0.012 seconds).\nExecuted 3 tests, with 1 failure\n```\n\nCommand completed in 721 ms."))])),
            assistant(json!([
                call("c-grep", "Grep", json!({ "pattern": "padding\\(.leading", "path": format!("{cwd}/Tests") })),
                call("c-write", "Write", json!({ "path": format!("{cwd}/Tests/ToolbarInsetTests.swift"), "contents": "import XCTest\n@testable import App\n\nfinal class ToolbarInsetTests: XCTestCase {\n    func testEveryButtonHasTheSameInset() {\n        XCTAssertEqual(Toolbar.insets, [8, 8, 8])\n    }\n}\n" })),
            ])),
            tool(json!([
                result("c-grep", "Grep", json!("Tests/ToolbarTests.swift:12:        XCTAssertEqual(button.padding(.leading), 12)")),
                result("c-write", "Write", json!(format!("Wrote contents to {cwd}/Tests/ToolbarInsetTests.swift"))),
            ])),
            assistant(json!([call("c-todo", "TodoWrite", json!({ "merge": false, "todos": [
                { "id": "1", "content": "Fix the Back button's inset", "status": "completed" },
                { "id": "2", "content": "Add a test for the insets", "status": "in_progress" },
                { "id": "3", "content": "Update the old expectation", "status": "pending" },
            ] }))])),
            tool(json!([result("c-todo", "TodoWrite", json!("Successfully updated the todo list. Here are the latest contents of your todo list: …"))])),
            assistant(json!([
                call("c-bg", "Shell", json!({ "command": "sleep 20 && make lint", "is_background": true })),
                call("c-await", "AwaitShell", json!({ "shell_id": "624610", "block_until_ms": 30000 })),
            ])),
            tool(json!([
                result("c-bg", "Shell", json!("Command started in background with id 624610.")),
                result("c-await", "AwaitShell", json!("Shell 624610 finished.\nlint: 0 warnings")),
            ])),
            assistant(json!([{ "type": "text", "text": "按钮已经对齐：Back 的左边距改成了 8，构建通过。\n\n旧测试还期待 12，我加了 `ToolbarInsetTests`，下一步更新旧断言。" }])),
            json!({ "role": "user", "content": [{ "type": "text", "text": "<timestamp>Monday, Dec 14, 2026, 10:06 AM (UTC+8)</timestamp>\n<system_notification>\nThe following task has finished. If you were already aware, ignore this notification and do not restate prior responses.\n\n<task>\nkind: shell\nstatus: success\ntask_id: 624610\ntitle: make lint\n</task>\n</system_notification>\n<user_query>Briefly inform the user about the task result and perform any follow-up actions (if needed).</user_query>" }] }),
            assistant(json!([{ "type": "text", "text": "后台的 lint 也跑完了，没有警告。" }])),
            prompt("查一下 SwiftUI alignmentGuide 的用法，再定个目标：工具栏按钮的边距统一", "10:08 AM"),
            assistant(json!([
                call("c-web", "WebSearch", json!({ "search_term": "SwiftUI alignmentGuide leading inset" })),
                call("c-goal", "CallDynamicTool", json!({ "toolName": "CreateGoal", "namespace": "cursor", "arguments": { "objective": "Every toolbar button has the same leading inset" } })),
            ])),
            tool(json!([
                result("c-web", "WebSearch", json!(long)),
                result("c-goal", "CallDynamicTool", json!("Goal created.")),
            ])),
            assistant(json!([
                call("c-docs", "CallDynamicTool", json!({ "toolName": "get-library-docs", "namespace": "context7", "arguments": { "query": "alignmentGuide" } })),
                call("c-missing", "Read", json!({ "path": format!("{cwd}/Sources/Legacy/OldToolbar.swift") })),
            ])),
            tool(json!([
                result("c-docs", "CallDynamicTool", json!({ "results": [{ "title": "alignmentGuide(_:computeValue:)", "url": "https://developer.apple.com/documentation/swiftui/view/alignmentguide(_:computevalue:)" }] })),
                result("c-missing", "Read", json!("Error: File not found: Sources/Legacy/OldToolbar.swift")),
            ])),
            assistant(json!([
                { "type": "reasoning", "text": "**Wrapping up**\n\nThe insets match now; marking the goal done.", "providerOptions": { "cursor": { "modelName": "gpt-5" } } },
                call("c-done", "UpdateGoal", json!({ "status": "complete" })),
            ])),
            tool(json!([result("c-done", "UpdateGoal", json!("Goal marked complete."))])),
            assistant(json!([{ "type": "text", "text": "`alignmentGuide` 适合按对齐线微调，这里统一 `padding(.leading, 8)` 更简单。目标已完成：所有按钮左边距都是 8。" }])),
        ]);
        m
    }

    fn fixture(name: &str) -> PathBuf {
        let path = scratch(name);
        write_store(&path, &fixture_messages("/Users/dev/toolbar-app"), false);
        path
    }

    fn tool_of<'a>(turn: &'a Turn, item: &str) -> &'a Tool {
        turn.steps.iter().find(|s| s.item_id.as_deref() == Some(item)).and_then(|s| s.tool.as_ref()).unwrap()
    }

    #[test]
    fn prompts_answers_and_their_steps() {
        let store = fixture("steps");
        let all = all_turns(&store).unwrap();
        // 40 exchanges, then the image prompt and its answer, then the second prompt and its answer.
        assert_eq!(all.len(), 84);
        let end = cursor_end(&store);
        assert_eq!(end.turns.len(), MAX_RETURNED_TURNS);
        let turns = &end.turns[end.turns.len() - 4..];
        assert_eq!(turns.iter().map(|t| t.kind).collect::<Vec<_>>(), ["user", "assistant", "user", "assistant"]);
        assert_eq!(turns[0].id, "cursor-u-121");
        assert_eq!(turns[0].text, "[Image #1] 这个按钮的对齐不对，帮我修一下");
        // The system notification is not a prompt; its answer joins the turn before it.
        assert_eq!(turns[2].text, "查一下 SwiftUI alignmentGuide 的用法，再定个目标：工具栏按钮的边距统一");

        let a = &turns[1];
        let kinds: Vec<&str> = a.steps.iter().map(|s| s.kind).collect();
        assert_eq!(
            kinds,
            ["commentary", "tool", "tool", "thinking", "commentary", "tool", "commentary", "tool", "tool", "tool", "tool", "tool", "tool", "tool", "text", "text"]
        );
        // A titled summary in a step with no words is its narration; raw reasoning a thought;
        // Gemini's reasoning narration even untitled.
        assert!(a.steps[0].text.as_deref().unwrap().starts_with("**Inspecting the toolbar layout**"));
        assert_eq!(a.steps[3].text.as_deref(), Some("The first button uses a leading padding of 12 while the others use 8."));
        assert_eq!(a.steps[6].text.as_deref(), Some("Building the package to check the change compiles."));
        assert_eq!(a.steps[14].text.as_deref(), Some("按钮已经对齐：Back 的左边距改成了 8，构建通过。\n\n旧测试还期待 12，我加了 `ToolbarInsetTests`，下一步更新旧断言。"));
        assert_eq!(a.text, "按钮已经对齐：Back 的左边距改成了 8，构建通过。\n\n旧测试还期待 12，我加了 `ToolbarInsetTests`，下一步更新旧断言。\n\n后台的 lint 也跑完了，没有警告。");
        assert_eq!(a.thinking.as_deref(), Some("The first button uses a leading padding of 12 while the others use 8."));
        assert_eq!(a.id, "cursor-a-125");
        assert_eq!(a.steps[1].id, "cursor-step-123");
    }

    #[test]
    fn each_tool_as_deck_shows_it() {
        let store = fixture("tools");
        let end = cursor_end(&store);
        let a = &end.turns[end.turns.len() - 3];
        let glob = tool_of(a, "c-glob");
        assert_eq!((glob.name.as_str(), glob.detail.as_str()), ("Glob", "**/*Toolbar*.swift · /Users/dev/toolbar-app/Sources"));
        assert_eq!(glob.output.as_deref(), Some("Result of search in 'Sources' (total 1 file):\n- Sources/Toolbar.swift"));
        let read = tool_of(a, "c-read");
        assert_eq!((read.name.as_str(), read.detail.as_str()), ("Read", "/Users/dev/toolbar-app/Sources/Toolbar.swift"));
        assert_eq!(read.result_summary.as_deref(), Some("L10–49"));
        let edit = tool_of(a, "c-edit");
        assert_eq!(edit.name, "Edit");
        let change = &edit.file_changes.as_ref().unwrap()[0];
        assert_eq!((change.status, change.additions, change.deletions), ("modified", 1, 1));
        assert_eq!(change.hunks[0].lines, [" Button(\"Back\") { }", "-    .padding(.leading, 12)", "+    .padding(.leading, 8)"]);
        assert_eq!(edit.file_paths.as_deref(), Some(&["/Users/dev/toolbar-app/Sources/Toolbar.swift".to_string()][..]));
        let build = tool_of(a, "c-build");
        assert_eq!((build.name.as_str(), build.detail.as_str(), build.hint.as_deref()), ("Bash", "swift build", Some("Build the package")));
        assert_eq!((build.exit_code, build.duration_ms, build.is_error), (Some(0), Some(3412), None));
        assert_eq!(build.output.as_deref(), Some("Building for debugging...\n[3/3] Linking App\nBuild complete! (3.21s)"));
        let test = tool_of(a, "c-test");
        assert_eq!((test.exit_code, test.duration_ms, test.is_error), (Some(1), Some(721), Some(true)));
        let write = tool_of(a, "c-write");
        let added = &write.file_changes.as_ref().unwrap()[0];
        assert_eq!((write.name.as_str(), added.status, added.additions), ("Write", "added", 8));
        assert_eq!(tool_of(a, "c-grep").detail, "padding\\(.leading · /Users/dev/toolbar-app/Tests");
        let todo = tool_of(a, "c-todo");
        assert_eq!((todo.detail.as_str(), todo.result_summary.as_deref(), todo.output.as_deref()), ("Add a test for the insets", Some("1/3"), None));
        let bg = tool_of(a, "c-bg");
        assert_eq!((bg.exit_code, bg.output.as_deref()), (None, Some("Command started in background with id 624610.")));
        let wait = tool_of(a, "c-await");
        assert_eq!((wait.name.as_str(), wait.detail.as_str(), wait.result_summary.as_deref()), ("AwaitShell", "等待命令输出", Some("30s")));
        assert_eq!(wait.output.as_deref(), Some("Shell 624610 finished.\nlint: 0 warnings"));
        // The turn's summary tools follow their steps (results included).
        assert_eq!(a.tools.iter().find(|t| t.name == "Bash" && t.detail == "swift build").unwrap().exit_code, Some(0));

        let b = end.turns.last().unwrap();
        let web = tool_of(b, "c-web");
        assert_eq!((web.name.as_str(), web.detail.as_str()), ("WebSearch", "SwiftUI alignmentGuide leading inset"));
        assert_eq!(web.output.as_ref().unwrap().chars().count(), 2401, "cut at 2400 characters and an ellipsis");
        let goal = tool_of(b, "c-goal");
        assert_eq!((goal.name.as_str(), goal.detail.as_str()), ("Goal", "Every toolbar button has the same leading inset"));
        let docs = tool_of(b, "c-docs");
        assert_eq!((docs.name.as_str(), docs.detail.as_str()), ("get-library-docs", "context7 · alignmentGuide"));
        assert_eq!(
            docs.output.as_deref(),
            Some(r#"{"results":[{"title":"alignmentGuide(_:computeValue:)","url":"https:\/\/developer.apple.com\/documentation\/swiftui\/view\/alignmentguide(_:computevalue:)"}]}"#)
        );
        let missing = tool_of(b, "c-missing");
        assert_eq!(missing.is_error, Some(true));
        assert_eq!(tool_of(b, "c-done").detail, "目标已完成");
        assert_eq!(b.steps[4].kind, "commentary");
    }

    #[test]
    fn a_pasted_image_is_named_by_hash_and_read_back_from_the_store() {
        let store = fixture("image");
        let end = cursor_end(&store);
        let prompt = end.turns.iter().find(|t| t.id == "cursor-u-121").unwrap();
        let png = base64::engine::general_purpose::STANDARD.decode(PNG_48X32).unwrap();
        assert_eq!(prompt.images, [TurnImage { hash: hash_of(&png), media_type: "image/png".into(), width: 48, height: 32, bytes: png.len() }]);
        assert_eq!(fetch_image(&hash_of(&png)), Some(("image/png".to_string(), png)));
        assert!(end.turns.iter().filter(|t| t.id != "cursor-u-121").all(|t| t.images.is_empty()));
        // Base64, data URLs and file parts, as the AI SDK also writes them.
        let (bytes, media) = image_bytes(&json!({ "type": "image", "image": format!("data:image/png;base64,{PNG_48X32}") })).unwrap();
        assert_eq!((bytes.len(), media.as_deref()), (127, Some("image/png")));
        assert!(image_bytes(&json!({ "type": "file", "data": "aGk=", "mediaType": "text/plain" })).is_none());
        assert!(image_bytes(&json!({ "type": "file", "data": PNG_48X32, "mediaType": "image/png" })).is_some());
    }

    #[test]
    fn earlier_turns_come_whole_before_the_offset() {
        let store = fixture("earlier");
        let end = cursor_end(&store);
        // The first turn kept is the third exchange's prompt: message 2 + 2 * 2.
        assert_eq!(end.turns[0].id, "cursor-u-7");
        assert_eq!(end.earlier_offset, Some(6));
        let page = cursor_earlier(&store, end.earlier_offset.unwrap());
        assert_eq!(page.earlier_offset, None);
        assert_eq!(page.turns.iter().map(|t| t.id.as_str()).collect::<Vec<_>>(), ["cursor-u-1", "cursor-a-3", "cursor-u-4", "cursor-a-6"]);
        assert_eq!(page.turns.len(), 4);
        assert_eq!(page.turns.iter().map(|t| (t.kind, t.at)).collect::<Vec<_>>(), [("user", Some(2)), ("assistant", Some(3)), ("user", Some(4)), ("assistant", Some(5))]);
        assert_eq!(page.turns[0].text, "Step 1: check module 1");
        assert!(cursor_earlier(&store, 0).turns.is_empty());
        // A short chat has no earlier turns.
        let short = scratch("short");
        write_store(&short, &fixture_messages("/w")[..10], false);
        assert_eq!(cursor_end(&short).earlier_offset, None);
    }

    #[test]
    fn a_live_chat_is_read_again_when_its_wal_changes() {
        let store = scratch("wal");
        let mut messages = vec![prompt("hello", "9:00 AM")];
        let conn = write_store(&store, &messages, true).unwrap();
        assert!(wal_path(&store).exists());
        let first = cursor_end(&store);
        assert_eq!(first.turns.iter().map(|t| t.text.as_str()).collect::<Vec<_>>(), ["hello"]);
        assert!(Arc::ptr_eq(&first, &cursor_end(&store)), "unchanged: kept");
        messages.push(assistant(json!([{ "type": "text", "text": "hi there" }])));
        list_messages(&conn, &messages);
        let again = cursor_end(&store);
        assert_eq!(again.turns.iter().map(|t| t.text.as_str()).collect::<Vec<_>>(), ["hello", "hi there"]);
        // Closed: checkpointed, the side files gone; still read.
        drop(conn);
        let _ = std::fs::remove_file(wal_path(&store));
        let _ = std::fs::remove_file(format!("{}-shm", store.display()));
        assert_eq!(cursor_end(&store).turns.len(), 2);
        assert!(cursor_end(&scratch("none")).turns.is_empty());
    }

    #[test]
    fn small_readers() {
        assert_eq!(user_query("[Previous conversation summary]: …"), None);
        assert_eq!(user_query("<timestamp>x</timestamp>\n<user_query>\nhi\n</user_query>").as_deref(), Some("hi"));
        assert_eq!(user_query("<user_query>a</user_query> x <user_query> </user_query><user_query>b</user_query>").as_deref(), Some("a\n\nb"));
        assert_eq!(user_query("<system_notification>done</system_notification><user_query>Briefly inform the user</user_query>"), None);
        assert_eq!(shell_result("Exit code: 1\n\nCommand output:\n\n```\nunknown flag\n```\n\nCommand completed in 721 ms."), (Some(1), "unknown flag".to_string(), Some(721)));
        assert_eq!(shell_result("Exit code: -2\n\nCommand output:\n\n```\nhalf"), (Some(-2), "```\nhalf".to_string(), None));
        assert!(reasoning_is_narration("**Clarifying Understanding**\n\nI'm focusing on it", None, false));
        assert!(!reasoning_is_narration("**Clarifying Understanding**\n\nI'm focusing", None, true));
        assert!(!reasoning_is_narration("**a** and **b**", None, false));
        assert!(!reasoning_is_narration("****", None, false));
        assert!(reasoning_is_narration("Looking at it", Some("Gemini-3-Pro"), false));
        assert!(!reasoning_is_narration("I'm thinking through how to approach this.", Some("gemini"), false));
        let ids = root_message_ids(&[0x0a, 0x20].iter().copied().chain([7u8; 32]).chain([0x50, 0x01, 0x12, 0x01, 0x00]).collect::<Vec<_>>());
        assert_eq!(ids, [hex(&[7u8; 32])]);
        assert_eq!(cursor_tool("CallDynamicTool", json!({ "toolName": "UpdateGoal", "arguments": { "status": "active" } }).as_object().unwrap()).detail, "恢复目标");
        assert_eq!(cursor_tool("CreateGoal", &Map::new()).detail, "创建目标");
        assert_eq!(cursor_tool("Delete", json!({ "path": "/a/b" }).as_object().unwrap()).detail, "/a/b");
    }

    /// Each turn as Deck shows it (the summary fields `tools` and `thinking` left out, as on the wire).
    fn shown(turns: &Value) -> Vec<Value> {
        turns
            .as_array()
            .unwrap()
            .iter()
            .map(|t| {
                let mut t = t.clone();
                let o = t.as_object_mut().unwrap();
                o.remove("at");
                if o.get("steps").and_then(Value::as_array).is_some_and(|s| !s.is_empty()) {
                    o.remove("tools");
                    o.remove("thinking");
                }
                if o.get("images").and_then(Value::as_array).is_some_and(|i| i.is_empty()) {
                    o.remove("images");
                }
                t
            })
            .collect()
    }

    /// The server reads Cursor chats as Fugue Agents does, compared with Deck's own reading of the
    /// same stores (`DeckWebCursorProbeTests`: `<store>.deck.json`, and `<store>.deck-earlier.json`
    /// for the page before the end). `DECK_CURSOR_PARITY_DIR` (a folder): this test writes its
    /// fixture there as `rust/store.db` (and compares once Deck's reading of it is beside it);
    /// `DECK_CURSOR_PARITY_STORES` (paths, comma-separated): more stores to compare. Neither set:
    /// nothing to compare.
    #[test]
    fn stores_read_as_deck_reads_them() {
        let mut stores: Vec<PathBuf> = std::env::var("DECK_CURSOR_PARITY_STORES")
            .unwrap_or_default()
            .split(',')
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
            .collect();
        if let Ok(dir) = std::env::var("DECK_CURSOR_PARITY_DIR") {
            let store = PathBuf::from(dir).join("rust/store.db");
            write_store(&store, &fixture_messages("/Users/dev/toolbar-app"), false);
            stores.push(store);
        }
        let mut compared = 0;
        for store in stores {
            let Ok(deck) = std::fs::read_to_string(format!("{}.deck.json", store.display())) else {
                eprintln!("{}: no Deck reading beside it yet (run DeckWebCursorProbeTests)", store.display());
                continue;
            };
            let deck = shown(&serde_json::from_str(&deck).unwrap());
            let end = cursor_end(&store);
            let mine = shown(&Value::Array(wire_turns(&end.turns)));
            assert_eq!(mine.len(), deck.len(), "{}", store.display());
            for (m, d) in mine.iter().zip(&deck) {
                assert_eq!(m, d, "{}", store.display());
            }
            if let Ok(page) = std::fs::read_to_string(format!("{}.deck-earlier.json", store.display())) {
                let page: Value = serde_json::from_str(&page).unwrap();
                let before = page["before"].as_u64().unwrap();
                assert_eq!(end.earlier_offset, Some(before), "{}", store.display());
                let mine = cursor_earlier(&store, before);
                assert_eq!(mine.earlier_offset, page["earlier_offset"].as_u64());
                assert_eq!(shown(&Value::Array(wire_turns(&mine.turns))), shown(&page["turns"]), "{}", store.display());
            } else {
                assert_eq!(end.earlier_offset, None, "{}", store.display());
            }
            compared += 1;
            eprintln!("{}: the server's reading equals Deck's ({} turns)", store.display(), deck.len());
        }
        eprintln!("stores compared with Deck's reading: {compared}");
    }
}
