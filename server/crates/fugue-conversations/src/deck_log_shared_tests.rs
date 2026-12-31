//! The conversations under `shared/fixtures/conversations`, which every client's reader of agents'
//! logs reads: each folder holds an agent's log and `deck.json`, what is read from it. Fugue Agents
//! reads the same ones (`SharedConversationTests`), so the two readers cannot part unnoticed.
//!
//! `FUGUE_CONVERSATIONS=<folder>` reads the ones of another folder, laid out the same.

use super::*;

fn folders(root: &Path) -> Vec<PathBuf> {
    let mut found: Vec<PathBuf> = std::fs::read_dir(root).unwrap().map(|e| e.unwrap().path()).filter(|p| p.is_dir()).collect();
    found.sort();
    found
}

fn read(agent: &str, log: &Path) -> Arc<ParsedLog> {
    match agent {
        "claude" => claude_end(log),
        "claude-sub" => claude_subagent(log),
        "codex" => codex_end(log),
        "agy" => agy::agy_end(log),
        "cursor" => cursor::cursor_end(log),
        other => panic!("no reader for {other}"),
    }
}

/// The first place two readings differ, for the failure's message.
fn difference(at: String, ours: &Value, deck: &Value) -> Option<String> {
    match (ours, deck) {
        (Value::Object(a), Value::Object(b)) => {
            let keys: std::collections::BTreeSet<&String> = a.keys().chain(b.keys()).collect();
            keys.into_iter().find_map(|k| {
                difference(format!("{at}.{k}"), a.get(k).unwrap_or(&Value::Null), b.get(k).unwrap_or(&Value::Null))
            })
        }
        (Value::Array(a), Value::Array(b)) if a.len() == b.len() => {
            a.iter().zip(b).enumerate().find_map(|(i, (a, b))| difference(format!("{at}[{i}]"), a, b))
        }
        _ if ours == deck => None,
        _ => Some(format!("{at}: read {ours}, expected {deck}")),
    }
}

/// Puts `dir` where the fixture says `$DIR/…`, as a path of this system: it goes in after the JSON was
/// read, because a Windows path is full of backslashes, and it is joined part by part.
fn place(value: &mut Value, dir: &Path) {
    match value {
        Value::String(text) => {
            if let Some(rest) = text.strip_prefix("$DIR/") {
                *text = rest.split('/').fold(dir.to_owned(), |path, part| path.join(part)).to_str().unwrap().to_owned();
            }
        }
        Value::Array(items) => items.iter_mut().for_each(|item| place(item, dir)),
        Value::Object(fields) => fields.values_mut().for_each(|field| place(field, dir)),
        _ => {}
    }
}

#[test]
fn every_shared_conversation_reads_the_same_here() {
    let shared = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../shared/fixtures/conversations");
    let root = std::env::var_os("FUGUE_CONVERSATIONS").map_or(shared, PathBuf::from).canonicalize().unwrap();
    let (mut count, mut failures) = (0, Vec::new());
    for agent in folders(&root) {
        let name = agent.file_name().unwrap().to_str().unwrap().to_owned();
        for case in folders(&agent) {
            let expected = std::fs::read(case.join("deck.json")).unwrap();
            let mut expected: Value = serde_json::from_slice(&expected).unwrap();
            place(&mut expected, &case);
            let log = std::fs::read_dir(&case)
                .unwrap()
                .map(|e| e.unwrap().path())
                .find(|p| p.extension().is_some_and(|e| e == "jsonl" || e == "db"))
                .unwrap_or_else(|| panic!("no log in {}", case.display()));
            let read = read(&name, &log);
            let ours = serde_json::json!({
                "turns": read.turns, "earlier_offset": read.earlier_offset, "side_chat": read.side_chat,
            });
            count += 1;
            if let Some(difference) = difference(String::new(), &ours, &expected) {
                failures.push(format!("{name}/{}{difference}", case.file_name().unwrap().to_str().unwrap()));
            }
        }
    }
    assert!(count > 0, "no conversations in {}", root.display());
    assert!(failures.is_empty(), "{} of {count} read differently:\n{}", failures.len(), failures.join("\n"));
}
