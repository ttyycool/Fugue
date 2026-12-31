//! Deck mode's conversation for a Web Shell page (any page of the workspace; a remote pane is
//! asked of its host): Fugue Agents' own reading of the agent's log (`deck_log::deck_view`).
//!
//! - `deckTranscript {pane, have?}`: the conversation (`{transcript, hash}`). Polled while the
//!   agent works, so an answer the page has (`have`) comes back as `{same: true, hash}`, and a
//!   changed one as a patch against it when the server still holds it (`{patch, base, hash}`):
//!   each turn the page has unchanged is its id; a turn whose steps only grew keeps its first
//!   `keep` steps and sends the rest. A long working turn is sent whole once, then by its new
//!   steps.
//! - `slim`: without what a page shows only once a row is opened (`thin`): a long output, the rest
//!   of a long command or diff. That is three quarters of a long conversation. Such a tool carries
//!   `cut`, which marks what was left out, and `deckTool {pane, turn, step, cut, before?}` answers
//!   it whole (`{tool, cut}`; `before`: where the turn after it starts, for a turn that is no longer
//!   in the part of the log read).
//! - `tail: n`: a conversation of more comes as its last turns that fill n lines of 40 columns at
//!   least (`{…, partial: true}`); the page reads the rest once it shows them, with `have`.
//! - `deckTranscript {pane, before}`: a page of earlier records (`{page: {turns,
//!   earlier_offset}}`), "加载更早的记录".
//! - `deckTranscript {pane, subagent}`: a subagent's steps, from its own log (`{steps}`); with
//!   `whole`, its whole conversation for Deck's read-only sheet (`{turns, meta, running}`).
//! - The conversation carries `background` (what the agent runs apart from its turn, for Deck's
//!   strip under it), each subagent with its log when it can be opened.
//! - `deckImage {pane, hash}`: an image a prompt carried (`{media_type, data}`).
//! - `deckSeen {pane}`: the conversation is on screen; the tab's reports are seen.
//! - The texts of a conversation carry the image files of this computer they name (`named`), which
//!   `deckNamedImage {pane, id}` answers (`deck_images`).

use super::{same_page_id, NavOutcome, WebTerminalState};
use axum::http::StatusCode;
use parking_lot::Mutex;
use serde_json::{json, Map, Value};
use std::collections::hash_map::DefaultHasher;
use std::collections::VecDeque;
use std::hash::{Hash, Hasher};
use std::sync::{Arc, OnceLock};

/// Answers kept to patch against (by hash); several pages may follow several panes, and a phone
/// reads ahead of its reader.
const KEPT_ANSWERS: usize = 48;
/// Remote conversations whose last whole reading is kept for `deckTool`.
const KEPT_READS: usize = 4;
/// What `thin` leaves of a command or another detail (its row shows one line of it), and the longest
/// output it sends along: the row of a short one opens without asking.
const SHORT_CHARS: usize = 400;
/// The lines a diff shows before the reader asks for the rest (the page's `diffView`).
const DIFF_LINES: usize = 14;

pub(super) fn perform(state: &WebTerminalState, request: &Value) -> Option<NavOutcome> {
    let action = request.get("action").and_then(Value::as_str)?;
    if !matches!(action, "deckTranscript" | "deckTool" | "deckImage" | "deckSeen" | "deckNamedImage") {
        return None;
    }
    let pane = request.get("pane").and_then(Value::as_str).unwrap_or("");
    let found = state
        .bridge
        .list_sessions()
        .iter()
        .flat_map(|s| s.windows.iter())
        .flat_map(|w| w.blocks.iter())
        .find(|b| same_page_id(&b.block_id, pane))
        .map(|b| (b.block_id.clone(), b.cwd.clone()));
    if action == "deckNamedImage" {
        return Some(state.images.send(pane, request.get("id").and_then(Value::as_str).unwrap_or(""), found.is_some()));
    }
    let Some((block, cwd)) = found else { return Some(gone()) };
    Some(match action {
        "deckSeen" => {
            state.bridge.mark_block_seen(&block);
            NavOutcome::with(json!({ "seen": true }))
        }
        "deckImage" => {
            let hash = request.get("hash").and_then(Value::as_str).unwrap_or("");
            if hash.is_empty() || hash.len() > 64 || !hash.chars().all(|c| c.is_ascii_hexdigit()) {
                return Some(NavOutcome::failure("request", StatusCode::BAD_REQUEST));
            }
            match state.bridge.turn_image(&block, hash) {
                Ok(image) => NavOutcome::with(json!({ "media_type": image["media_type"], "data": image["data"] })),
                Err(err) => refused(&err, "image"),
            }
        }
        "deckTool" => tool(|params| state.bridge.deck_transcript(&block, params), &block, request),
        _ => transcript(state, &block, &cwd, request),
    })
}

fn gone() -> NavOutcome {
    NavOutcome::failure("gone", StatusCode::CONFLICT)
}

fn refused(err: &anyhow::Error, otherwise: &'static str) -> NavOutcome {
    let message = err.to_string();
    if message.starts_with("request:") {
        return NavOutcome::failure("request", StatusCode::BAD_REQUEST);
    }
    super::more::refusal(err).unwrap_or_else(|| NavOutcome::failure(otherwise, StatusCode::CONFLICT))
}

fn transcript(state: &WebTerminalState, block: &str, cwd: &str, request: &Value) -> NavOutcome {
    let mut params = Map::new();
    if let Some(before) = request.get("before").and_then(Value::as_u64) {
        params.insert("before".into(), json!(before));
    }
    let subagent = request.get("subagent").and_then(Value::as_str);
    if let Some(sub) = subagent {
        params.insert("subagent".into(), json!(sub));
        if request.get("whole").and_then(Value::as_bool) == Some(true) {
            params.insert("whole".into(), json!(true));
        }
    }
    let paging = !params.is_empty();
    let mut read = match state.bridge.deck_transcript(block, &Value::Object(params)) {
        Ok(read @ Value::Object(_)) => read,
        Ok(_) => return NavOutcome::failure("transcript", StatusCode::CONFLICT),
        Err(err) => return refused(&err, "transcript"),
    };
    if subagent.is_some() {
        state.images.name(&mut read, block, cwd);
        return NavOutcome::with(read);
    }
    if request.get("slim").and_then(Value::as_bool) == Some(true) {
        let thin = thin(&read, request.get("tail").and_then(Value::as_u64).filter(|_| !paging));
        let whole = std::mem::replace(&mut read, thin);
        if !paging && super::remote::is_remote_id(block) {
            keep_read(block, whole);
        }
    }
    state.images.name(&mut read, block, cwd);
    if paging {
        return NavOutcome::with(json!({ "page": read }));
    }
    NavOutcome::with(answer(read, request.get("have").and_then(Value::as_str)))
}

/// One tool whole, which `thin` cut: from the conversation as it is now, else from the page of
/// earlier records that ends where the turn after it starts (`before`).
fn tool(read: impl Fn(&Value) -> anyhow::Result<Value>, block: &str, request: &Value) -> NavOutcome {
    let asked = |key: &str| request.get(key).and_then(Value::as_str).unwrap_or("");
    let (turn, step) = (asked("turn"), asked("step"));
    let whole = |tool: &Value| NavOutcome::with(json!({ "tool": tool, "cut": cut_mark(tool) }));
    // A remote host sends its whole conversation for one tool: the last reading of it does while it
    // holds the tool as the page has it.
    let kept = reads().lock().iter().find(|(b, _)| b == block).map(|(_, read)| read.clone());
    if let Some(tool) = kept.as_deref().and_then(|read| find_tool(read, turn, step)) {
        if cut_mark(tool).as_deref() == Some(asked("cut")) {
            return whole(tool);
        }
    }
    let earlier = request.get("before").and_then(Value::as_u64).map(|before| json!({ "before": before }));
    for params in std::iter::once(json!({})).chain(earlier) {
        match read(&params) {
            Ok(read) => {
                if let Some(tool) = find_tool(&read, turn, step) {
                    return whole(tool);
                }
            }
            Err(err) => return refused(&err, "transcript"),
        }
    }
    NavOutcome::failure("tool", StatusCode::NOT_FOUND)
}

/// The tool of a step. A turn that a page of records starts inside has another name in another page;
/// its steps, named after their records, have the same.
fn find_tool<'a>(read: &'a Value, turn: &str, step: &str) -> Option<&'a Value> {
    let turns = read.get("turns")?.as_array()?;
    let in_turn = |t: &'a Value| t.get("steps")?.as_array()?.iter().find(|s| s["id"].as_str() == Some(step))?.get("tool");
    let named = turns.iter().find(|t| t["id"].as_str() == Some(turn));
    named.and_then(in_turn).or_else(|| turns.iter().find_map(in_turn))
}

/// The last whole reading of the remote conversations read last, by block.
fn reads() -> &'static Mutex<VecDeque<(String, Arc<Value>)>> {
    static READS: OnceLock<Mutex<VecDeque<(String, Arc<Value>)>>> = OnceLock::new();
    READS.get_or_init(|| Mutex::new(VecDeque::new()))
}

fn keep_read(block: &str, read: Value) {
    let mut reads = reads().lock();
    reads.retain(|(b, _)| b != block);
    reads.push_back((block.to_string(), Arc::new(read)));
    while reads.len() > KEPT_READS {
        reads.pop_front();
    }
}

/// The conversation without what the page shows only once a row is opened (`thin_tool`); with `tail`
/// only its last turns, those that fill so many lines, as `partial` when it has more.
pub fn thin(read: &Value, tail: Option<u64>) -> Value {
    let turns = read.get("turns").and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default();
    let mut from = if tail.is_some() { turns.len() } else { 0 };
    let mut lines = tail.unwrap_or(0);
    while from > 0 && lines > 0 {
        from -= 1;
        lines = lines.saturating_sub(lines_shown(&turns[from]));
    }
    let mut out = without(read, &["turns"]);
    out.insert("turns".into(), turns[from..].iter().map(thin_turn).collect());
    if from > 0 {
        out.insert("partial".into(), json!(true));
    }
    Value::Object(out)
}

/// `value`'s fields but `left`, copied.
fn without(value: &Value, left: &[&str]) -> Map<String, Value> {
    value.as_object().into_iter().flatten().filter(|(k, _)| !left.contains(&k.as_str())).map(|(k, v)| (k.clone(), v.clone())).collect()
}

/// A turn with its tools thin. Its steps repeat `tools` and `thinking`, which the page reads only of
/// a turn that has none.
fn thin_turn(turn: &Value) -> Value {
    let Some(steps) = turn.get("steps").and_then(Value::as_array).filter(|s| !s.is_empty()) else { return turn.clone() };
    let mut out = without(turn, &["steps", "tools", "thinking"]);
    let thin_step = |step: &Value| match step.get("tool").filter(|t| t.is_object()) {
        Some(tool) => {
            let mut out = without(step, &["tool"]);
            out.insert("tool".into(), thin_tool(tool));
            Value::Object(out)
        }
        None => step.clone(),
    };
    out.insert("steps".into(), steps.iter().map(thin_step).collect());
    Value::Object(out)
}

/// A tool with what its row shows before it is opened: the start of a long detail (`cutDetail`:
/// how many lines and characters the whole has, for what an opened row shows of a long command),
/// `cutOutput` for a long output, the first lines of a diff with the count of the others
/// (`cutLines`). With any of them it carries `cut`: it changes when what was left out does.
fn thin_tool(tool: &Value) -> Value {
    let long = |key: &str| tool.get(key).and_then(Value::as_str).filter(|v| v.len() > SHORT_CHARS && v.chars().nth(SHORT_CHARS).is_some());
    let (output, detail) = (long("output"), long("detail"));
    let changes = tool.get("fileChanges").and_then(Value::as_array);
    let shown: Vec<(Value, usize)> = changes.into_iter().flatten().map(thin_change).collect();
    if output.is_none() && detail.is_none() && shown.iter().all(|(_, cut)| *cut == 0) {
        return tool.clone();
    }
    let mut mark = DefaultHasher::new();
    let mut out = without(tool, &["output", "detail", "fileChanges"]);
    match output {
        Some(text) => {
            text.hash(&mut mark);
            out.insert("cutOutput".into(), json!(true));
        }
        None => out.extend(tool.get("output").map(|v| ("output".into(), v.clone()))),
    }
    match detail {
        Some(text) => {
            text.hash(&mut mark);
            out.insert("detail".into(), json!(text.chars().take(SHORT_CHARS).collect::<String>()));
            out.insert("cutDetail".into(), json!([text.split('\n').count(), text.chars().count()]));
        }
        None => out.extend(tool.get("detail").map(|v| ("detail".into(), v.clone()))),
    }
    if let Some(changes) = changes {
        for (change, (_, cut)) in changes.iter().zip(&shown) {
            if *cut > 0 {
                change.to_string().hash(&mut mark);
            }
        }
        out.insert("fileChanges".into(), shown.into_iter().map(|(change, _)| change).collect());
    }
    out.insert("cut".into(), json!(format!("{:016x}", mark.finish())));
    Value::Object(out)
}

/// The mark `thin_tool` gives the tool, None for one it leaves whole.
fn cut_mark(tool: &Value) -> Option<String> {
    thin_tool(tool)["cut"].as_str().map(String::from)
}

/// A changed file with the lines its diff shows at first, and how many it leaves out, the line
/// between two hunks counted as the page counts it.
fn thin_change(change: &Value) -> (Value, usize) {
    let hunks = change.get("hunks").and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default();
    let lines = |hunk: &Value| hunk.get("lines").and_then(Value::as_array).map_or(0, Vec::len);
    let all = hunks.iter().map(lines).sum::<usize>() + hunks.len().saturating_sub(1);
    if all <= DIFF_LINES {
        return (change.clone(), 0);
    }
    let (mut left, mut kept) = (DIFF_LINES, Vec::new());
    for (k, hunk) in hunks.iter().enumerate() {
        if left == 0 {
            break;
        }
        left -= usize::from(k > 0);
        let take = left.min(lines(hunk));
        left -= take;
        let mut hunk = hunk.clone();
        if let Some(lines) = hunk.get_mut("lines").and_then(Value::as_array_mut) {
            lines.truncate(take);
        }
        kept.push(hunk);
    }
    let cut = all - DIFF_LINES;
    let mut out = without(change, &["hunks"]);
    out.insert("hunks".into(), Value::Array(kept));
    out.insert("cutLines".into(), json!(cut));
    (Value::Object(out), cut)
}

/// About how many lines of 40 columns the page draws for a turn, at least: its texts, and of each
/// run of steps the six rows shown while it is folded.
fn lines_shown(turn: &Value) -> u64 {
    let text = |v: &Value| v["text"].as_str().map_or(0, |t| t.lines().map(|l| 1 + l.chars().count() as u64 / 40).sum::<u64>());
    let steps = turn["steps"].as_array().map(Vec::as_slice).unwrap_or_default();
    if steps.is_empty() {
        return 2 + text(turn);
    }
    let (mut lines, mut run) = (2, 0);
    for step in steps {
        if matches!(step["kind"].as_str(), Some("thinking" | "tool")) {
            run += 1;
            lines += u64::from(run <= 6);
        } else {
            run = 0;
            lines += text(step);
        }
    }
    lines
}

/// The conversation as the page gets it: whole, `{same}` when the page has it, or a patch
/// against what the page has when that is still kept.
pub fn answer(read: Value, have: Option<&str>) -> Value {
    use sha2::{Digest, Sha256};
    let text = read.to_string();
    let hash = crate::web_shell::hex(&Sha256::digest(text.as_bytes()))[..16].to_string();
    if have == Some(hash.as_str()) {
        return json!({ "same": true, "hash": hash });
    }
    let read = Arc::new(read);
    let old = have.and_then(|h| kept().lock().iter().find(|(k, _)| k == h).map(|(_, v)| v.clone()));
    {
        let mut kept = kept().lock();
        if !kept.iter().any(|(k, _)| *k == hash) {
            if kept.len() >= KEPT_ANSWERS {
                kept.pop_front();
            }
            kept.push_back((hash.clone(), read.clone()));
        }
    }
    match old {
        Some(old) => json!({ "patch": patch(&old, &read), "base": have, "hash": hash }),
        None => json!({ "transcript": *read, "hash": hash }),
    }
}

fn kept() -> &'static Mutex<VecDeque<(String, Arc<Value>)>> {
    static KEPT: OnceLock<Mutex<VecDeque<(String, Arc<Value>)>>> = OnceLock::new();
    KEPT.get_or_init(|| Mutex::new(VecDeque::new()))
}

/// `new` against `old`: its fields, with each turn `old` has unchanged as its id, and a turn
/// whose steps only grew as `{…, keep: n, steps: [the steps after n]}`.
pub fn patch(old: &Value, new: &Value) -> Value {
    let mut out = new.as_object().cloned().unwrap_or_default();
    let before: std::collections::HashMap<&str, &Value> = old
        .get("turns")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|t| Some((t.get("id")?.as_str()?, t)))
        .collect();
    let turns: Vec<Value> = new
        .get("turns")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|turn| {
            let Some(id) = turn.get("id").and_then(Value::as_str) else { return turn.clone() };
            let Some(was) = before.get(id) else { return turn.clone() };
            if *was == turn {
                return json!(id);
            }
            grown(was, turn).unwrap_or_else(|| turn.clone())
        })
        .collect();
    out.insert("turns".into(), Value::Array(turns));
    Value::Object(out)
}

/// The turn as its steps after the ones `was` has the same: when it has at least one in common.
fn grown(was: &Value, turn: &Value) -> Option<Value> {
    let old = was.get("steps")?.as_array()?;
    let new = turn.get("steps")?.as_array()?;
    let keep = old.iter().zip(new.iter()).take_while(|(a, b)| a == b).count();
    if keep == 0 {
        return None;
    }
    let mut out = turn.as_object()?.clone();
    out.insert("keep".into(), json!(keep));
    out.insert("steps".into(), Value::Array(new[keep..].to_vec()));
    Some(Value::Object(out))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn conv(turns: Value) -> Value {
        json!({ "agent_name": "Claude Code", "activity": "working", "source": "track_a_claude", "turns": turns })
    }

    #[test]
    fn unchanged_answers_are_skipped_and_changed_ones_patched() {
        let first = conv(json!([
            { "id": "u1", "kind": "user", "text": "hi", "steps": [] },
            { "id": "a1", "kind": "assistant", "text": "", "steps": [{ "id": "s1", "kind": "tool" }, { "id": "s2", "kind": "tool", "tool": { "name": "Bash" } }] }
        ]));
        let whole = answer(first.clone(), None);
        let hash = whole["hash"].as_str().unwrap().to_string();
        assert_eq!(whole["transcript"], first);
        assert_eq!(answer(first.clone(), Some(&hash)), json!({ "same": true, "hash": hash }));
        // The working turn's last step got its output and a step came after it.
        let second = conv(json!([
            { "id": "u1", "kind": "user", "text": "hi", "steps": [] },
            { "id": "a1", "kind": "assistant", "text": "", "steps": [{ "id": "s1", "kind": "tool" }, { "id": "s2", "kind": "tool", "tool": { "name": "Bash", "output": "ok" } }, { "id": "s3", "kind": "text", "text": "Done" }] },
            { "id": "u2", "kind": "user", "text": "next", "steps": [] }
        ]));
        let patched = answer(second.clone(), Some(&hash));
        assert_eq!(patched["base"], json!(hash));
        let turns = patched["patch"]["turns"].as_array().unwrap();
        assert_eq!(turns[0], json!("u1"));
        assert_eq!(turns[1]["keep"], json!(1));
        assert_eq!(turns[1]["steps"].as_array().unwrap().len(), 2);
        assert_eq!(turns[2]["text"], json!("next"));
        assert_eq!(patched["patch"]["activity"], json!("working"));
        // An answer the server no longer has (or never had): whole.
        assert!(answer(second, Some("0123456789abcdef")).get("transcript").is_some());
    }

    fn run(id: &str, output: &str) -> Value {
        json!({ "id": id, "kind": "tool", "tool": { "name": "Bash", "detail": "cargo build", "status": "completed", "output": output } })
    }

    /// A page gets what its rows show; what an opened row shows more is left out and marked.
    #[test]
    fn a_thin_turn_has_what_its_rows_show() {
        let long = "error[E0425]: cannot find value\n".repeat(40);
        let command = format!("cat > notes.md <<'EOF'\n{}\nEOF", "a line of notes, größer\n".repeat(60));
        let lines = |n: usize, sign: char| (0..n).map(|k| format!("{sign}line {k}")).collect::<Vec<_>>();
        let read = conv(json!([
            { "id": "u1", "kind": "user", "text": "hi", "steps": [], "tools": [], "thinking": null },
            { "id": "a1", "kind": "assistant", "text": "Done", "thinking": "hm", "tools": [{ "name": "Bash", "output": long }], "steps": [
                { "id": "s0", "kind": "thinking", "text": "hm" }, run("s1", "ok"), run("s2", &long),
                { "id": "s3", "kind": "tool", "tool": { "name": "Bash", "detail": command, "output": "ok" } },
                { "id": "s4", "kind": "tool", "tool": { "name": "Edit", "detail": "a.rs", "fileChanges": [
                    { "path": "a.rs", "kind": "modified", "hunks": [{ "header": "@@ 1", "lines": lines(9, '-') }, { "header": "@@ 40", "lines": lines(20, '+') }] },
                    { "path": "b.rs", "kind": "added", "hunks": [{ "lines": lines(14, '+') }] }
                ] } },
                { "id": "s5", "kind": "text", "text": "Done" }
            ] }
        ]));
        let slim = thin(&read, None);
        assert_eq!((slim["turns"][0].clone(), slim["agent_name"].clone(), slim.get("partial")), (read["turns"][0].clone(), read["agent_name"].clone(), None));
        let turn = &slim["turns"][1];
        assert!(turn.get("tools").is_none() && turn.get("thinking").is_none(), "its steps have both");
        let tool = |k: usize| &turn["steps"][k]["tool"];
        assert_eq!((&turn["steps"][0], &turn["steps"][1], &turn["steps"][5]), (&read["turns"][1]["steps"][0], &read["turns"][1]["steps"][1], &read["turns"][1]["steps"][5]));
        assert_eq!((tool(2).get("output"), &tool(2)["cutOutput"], &tool(2)["detail"], &tool(2)["status"]), (None, &json!(true), &json!("cargo build"), &json!("completed")));
        assert_eq!(tool(2)["cut"].as_str().map(str::len), Some(16));
        assert_eq!((tool(3)["detail"].as_str().unwrap(), &tool(3)["output"]), (command.chars().take(400).collect::<String>().as_str(), &json!("ok")));
        // `cat`, sixty notes, the blank line after them and `EOF`.
        assert_eq!(tool(3)["cutDetail"], json!([63, command.chars().count()]));
        assert!(tool(3).get("cutOutput").is_none() && tool(3)["cut"].is_string());
        assert!(tool(2).get("cutDetail").is_none());
        // Fourteen lines of the first file, the line between its hunks being one; all of the second.
        let first = &tool(4)["fileChanges"][0];
        assert_eq!((first["hunks"][0]["lines"].as_array().unwrap().len(), first["hunks"][1]["lines"].as_array().unwrap().len()), (9, 4));
        assert_eq!((&first["hunks"][1]["header"], &first["cutLines"]), (&json!("@@ 40"), &json!(30 - 14)));
        assert_eq!(tool(4)["fileChanges"][1], read["turns"][1]["steps"][4]["tool"]["fileChanges"][1]);
        // The mark is that of the whole tool, and another one once what was left out is.
        let whole = |k: usize| &read["turns"][1]["steps"][k]["tool"];
        assert_eq!((cut_mark(whole(1)), cut_mark(whole(2)).as_deref()), (None, tool(2)["cut"].as_str()));
        assert_ne!(cut_mark(&run("s2", &format!("{long}more"))["tool"]), cut_mark(whole(2)));
        // A turn without steps is drawn from its fields.
        let plain = conv(json!([{ "id": "a1", "kind": "assistant", "text": "x", "thinking": "hm", "tools": [{ "name": "Bash" }], "steps": [] }]));
        assert_eq!(thin(&plain, None), plain);
    }

    /// The last turns first; the rest follows as a patch against them.
    #[test]
    fn the_last_turns_come_first() {
        let text = "a line\n".repeat(30);
        let turn = |k: usize| json!({ "id": format!("t{k}"), "kind": "assistant", "text": text, "steps": [run(&format!("s{k}"), "ok"), { "id": format!("x{k}"), "kind": "text", "text": text }] });
        let turns = |n: usize| (0..n).map(turn).collect::<Vec<_>>();
        let short = conv(json!(turns(3)));
        assert_eq!(thin(&short, Some(120)), thin(&short, None), "all of a short one");
        let read = conv(json!(turns(12)));
        let tail = thin(&read, Some(120));
        let ids: Vec<&str> = tail["turns"].as_array().unwrap().iter().filter_map(|t| t["id"].as_str()).collect();
        assert_eq!((ids, &tail["partial"]), (vec!["t8", "t9", "t10", "t11"], &json!(true)), "120 lines of 33 a turn");
        let first = answer(tail, None);
        let rest = answer(thin(&read, None), first["hash"].as_str());
        assert_eq!(rest["base"], first["hash"]);
        let patched = rest["patch"]["turns"].as_array().unwrap();
        assert_eq!((patched.len(), patched[7]["id"].as_str(), &patched[8], &patched[11]), (12, Some("t7"), &json!("t8"), &json!("t11")));
        assert!(rest["patch"].get("partial").is_none());
        // A long turn alone fills them: its folded steps count for the rows they show.
        let steps: Vec<Value> = (0..400).map(|k| run(&format!("s{k}"), "ok")).collect();
        let working = conv(json!([{ "id": "u0", "kind": "user", "text": "go", "steps": [] }, { "id": "a0", "kind": "assistant", "text": "", "steps": steps }]));
        assert_eq!(thin(&working, Some(120))["turns"].as_array().unwrap().len(), 2);
    }

    /// Seen: a turn of 970 tools made a reply of 2.5 MB. The relay drops an answer once 2 MB of it
    /// wait for a slow phone (`STREAM_MAX_BUFFER_BYTES`), and the page said it could not read the
    /// conversation. What its rows show stays far below that, compressed or not.
    #[test]
    fn a_very_long_turn_fits_the_relay() {
        const RELAY_BUFFER: usize = 2 * 1024 * 1024;
        let output = |k: usize| (0..60).map(|n| format!("{k}:{n} {:x}\n", (k * 7919 + n * 104_729) ^ 0x5bd1_e995)).collect::<String>().repeat(2);
        let steps: Vec<Value> = (0..1500).map(|k| run(&format!("s{k}"), &output(k))).collect();
        let read = conv(json!([{ "id": "u0", "kind": "user", "text": "go", "steps": [] }, { "id": "a0", "kind": "assistant", "text": "", "steps": steps }]));
        let sent = |tail: Option<u64>| answer(thin(&read, tail), None).to_string().len();
        assert!(read.to_string().len() > RELAY_BUFFER, "{}", read.to_string().len());
        assert!(sent(None) < RELAY_BUFFER / 4 && sent(Some(120)) < RELAY_BUFFER / 4, "{} {}", sent(None), sent(Some(120)));
    }

    /// `deckTool`: the tool whole, from the conversation or from the earlier page its turn is in.
    #[test]
    fn a_tool_is_read_whole() {
        let long = "x\n".repeat(500);
        let now = conv(json!([{ "id": "a9", "kind": "assistant", "text": "", "steps": [run("s9", &long)] }]));
        // The page starts inside the turn: another name, the same steps.
        let page = conv(json!([{ "id": "a-head-70", "kind": "assistant", "text": "", "steps": [run("s2", &long), run("s3", "ok")] }]));
        let asked = std::cell::RefCell::new(vec![]);
        let read = |params: &Value| {
            asked.borrow_mut().push(params.clone());
            Ok(if params.get("before").is_some() { page.clone() } else { now.clone() })
        };
        let block = format!("block:{}", std::process::id());
        let ask = |turn: &str, step: &str, before: Value| tool(read, &block, &json!({ "action": "deckTool", "turn": turn, "step": step, "cut": "", "before": before }));
        let found = ask("a9", "s9", Value::Null).extra.unwrap();
        assert_eq!((&found["tool"]["output"], found["cut"].as_str()), (&json!(long), cut_mark(&found["tool"]).as_deref()));
        assert_eq!(ask("a2", "s2", json!(900)).extra.unwrap()["tool"]["output"], json!(long));
        assert_eq!(*asked.borrow(), vec![json!({}), json!({}), json!({ "before": 900 })]);
        let missing = ask("a2", "s2", Value::Null);
        assert_eq!((missing.error, missing.status), (Some("tool"), StatusCode::NOT_FOUND));
        // A remote conversation's last reading does while the tool is as the page has it.
        keep_read(&block, now.clone());
        asked.borrow_mut().clear();
        let cut = cut_mark(&run("s9", &long)["tool"]);
        let same = tool(read, &block, &json!({ "turn": "a9", "step": "s9", "cut": cut }));
        assert!(same.extra.unwrap()["tool"]["output"] == json!(long) && asked.borrow().is_empty());
        ask("a9", "s9", Value::Null);
        assert_eq!(*asked.borrow(), vec![json!({})], "changed since: read again");
    }

    /// How long a long conversation takes to hash and compare for the page (run with `--ignored
    /// --nocapture`, best in release); reading it is timed in fugue-conversations' `deck_log`.
    #[test]
    #[ignore]
    fn time_answering_a_long_conversation() {
        let turns = (0..80).map(|i| json!({ "id": format!("a{i}"), "kind": "assistant", "text": "x".repeat(9000), "steps": [] })).collect();
        let view = conv(Value::Array(turns));
        let started = std::time::Instant::now();
        let whole = answer(view.clone(), None);
        let first = started.elapsed();
        let hash = whole["hash"].as_str().unwrap().to_string();
        let started = std::time::Instant::now();
        assert_eq!(answer(view, Some(&hash))["same"], json!(true));
        eprintln!("first answer {first:?}, the same again {:?}", started.elapsed());
    }
}
