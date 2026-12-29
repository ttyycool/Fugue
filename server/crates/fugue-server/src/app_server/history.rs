//! A resumed thread's earlier turns, asked of the app-server. Codex resumes a long thread without
//! them (`excludeTurns`) and its CLI pages what it shows; the server reads the newest ones the
//! same way: the turns (`thread/turns/list`), then their items from the newest back
//! (`thread/items/list`). A thread kept in the older form has no item pages: its turns come with
//! their items.

use fugue_agents::app_server::{MAX_ITEMS_PER_TURN, MAX_TURNS};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::time::{Duration, Instant};

/// Items asked for at a time.
const ITEMS_PAGE: usize = 50;
/// Turns asked for at a time when they come with their items.
const FULL_TURNS_PAGE: usize = 10;
/// Items read of a thread; the turns further back are left out.
const MAX_ITEMS: usize = 4000;
/// No page is asked for after this long.
const TIME_LIMIT: Duration = Duration::from_secs(45);

/// The thread's newest turns with their items, oldest first. `request` sends one request and
/// waits for its result.
pub fn read(thread_id: &str, mut request: impl FnMut(&str, Value) -> anyhow::Result<Value>) -> anyhow::Result<Vec<Value>> {
    let started = Instant::now();
    let headers = request(
        "thread/turns/list",
        json!({ "threadId": thread_id, "limit": MAX_TURNS, "sortDirection": "desc", "itemsView": "notLoaded" }),
    )?;
    let turns = rows(&headers);
    if turns.is_empty() {
        return Ok(turns);
    }
    let first = match request("thread/items/list", items_params(thread_id, None)) {
        Ok(page) => page,
        Err(_) => return read_full_turns(thread_id, started, request),
    };

    // Newest first, as they come: turn id → its items.
    let mut items: HashMap<String, Vec<Value>> = HashMap::new();
    let mut count = 0;
    let mut page = first;
    // The oldest turn a page reached, and whether everything asked for came.
    let mut reached: Option<String> = None;
    let mut whole = false;
    'pages: loop {
        for entry in rows(&page) {
            let Some(turn_id) = entry.get("turnId").and_then(Value::as_str) else { continue };
            // Past the oldest of the turns.
            if !turns.iter().any(|t| id_of(t) == Some(turn_id)) {
                whole = true;
                break 'pages;
            }
            reached = Some(turn_id.to_string());
            count += 1;
            let kept = items.entry(turn_id.to_string()).or_default();
            if kept.len() < MAX_ITEMS_PER_TURN {
                kept.push(entry["item"].clone());
            }
        }
        let Some(cursor) = next_cursor(&page) else {
            whole = true;
            break;
        };
        if count >= MAX_ITEMS || started.elapsed() > TIME_LIMIT {
            break;
        }
        // What came so far is worth showing without the rest.
        let Ok(next) = request("thread/items/list", items_params(thread_id, Some(cursor.clone()))) else { break };
        if next_cursor(&next).as_ref() == Some(&cursor) {
            break;
        }
        page = next;
    }

    // Stopped early: the turns before the one reached have no items here, and that one may lack
    // its first ones, so it is shown only when it is all there is.
    let mut keep = turns.len();
    if !whole {
        if let Some(at) = reached.and_then(|id| turns.iter().position(|t| id_of(t) == Some(id.as_str()))) {
            keep = at.max(1);
        }
    }
    let mut out: Vec<Value> = turns.into_iter().take(keep).collect();
    for turn in &mut out {
        let mut own = id_of(turn).and_then(|id| items.remove(id)).unwrap_or_default();
        own.reverse();
        turn["items"] = Value::Array(own);
    }
    out.reverse();
    Ok(out)
}

fn read_full_turns(
    thread_id: &str,
    started: Instant,
    mut request: impl FnMut(&str, Value) -> anyhow::Result<Value>,
) -> anyhow::Result<Vec<Value>> {
    let mut turns: Vec<Value> = Vec::new();
    let mut cursor: Option<String> = None;
    loop {
        let params = json!({ "threadId": thread_id, "limit": FULL_TURNS_PAGE, "sortDirection": "desc", "itemsView": "full", "cursor": cursor });
        let page = match request("thread/turns/list", params) {
            Ok(page) => page,
            Err(err) if turns.is_empty() => return Err(err),
            Err(_) => break,
        };
        turns.extend(rows(&page));
        let next = next_cursor(&page);
        if next.is_none() || next == cursor || turns.len() >= MAX_TURNS || started.elapsed() > TIME_LIMIT {
            break;
        }
        cursor = next;
    }
    turns.truncate(MAX_TURNS);
    turns.reverse();
    Ok(turns)
}

fn items_params(thread_id: &str, cursor: Option<String>) -> Value {
    json!({ "threadId": thread_id, "limit": ITEMS_PAGE, "sortDirection": "desc", "cursor": cursor })
}

fn rows(page: &Value) -> Vec<Value> {
    page.get("data").and_then(Value::as_array).cloned().unwrap_or_default()
}

fn next_cursor(page: &Value) -> Option<String> {
    page.get("nextCursor").and_then(Value::as_str).map(String::from)
}

fn id_of(turn: &Value) -> Option<&str> {
    turn.get("id").and_then(Value::as_str)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A thread of `turns` turns with `items` items each, paged as Codex pages it. `item_pages`:
    /// whether it knows `thread/items/list`.
    fn codex(turns: usize, items: usize, item_pages: bool) -> impl FnMut(&str, Value) -> anyhow::Result<Value> {
        let all: Vec<(usize, usize)> = (0..turns).rev().flat_map(|t| (0..items).rev().map(move |i| (t, i))).collect();
        move |method, params| {
            assert_eq!((params["threadId"].as_str(), params["sortDirection"].as_str()), (Some("th"), Some("desc")));
            let from: usize = params["cursor"].as_str().map(|c| c.parse().unwrap()).unwrap_or(0);
            let limit = params["limit"].as_u64().unwrap() as usize;
            let item = |t: usize, i: usize| json!({ "type": "agentMessage", "id": format!("m{t}-{i}"), "text": format!("{t}/{i}") });
            let next = |total: usize| (from + limit < total).then(|| (from + limit).to_string());
            match method {
                "thread/turns/list" => {
                    let full = params["itemsView"] == json!("full");
                    let data: Vec<Value> = (0..turns)
                        .rev()
                        .skip(from)
                        .take(limit)
                        .map(|t| json!({ "id": format!("t{t}"), "status": "completed", "items": if full { (0..items).map(|i| item(t, i)).collect() } else { vec![] } }))
                        .collect();
                    Ok(json!({ "data": data, "nextCursor": next(turns) }))
                }
                "thread/items/list" if item_pages => {
                    let data: Vec<Value> = all.iter().skip(from).take(limit).map(|(t, i)| json!({ "turnId": format!("t{t}"), "item": item(*t, *i) })).collect();
                    Ok(json!({ "data": data, "nextCursor": next(all.len()) }))
                }
                _ => anyhow::bail!("{method} is not supported yet"),
            }
        }
    }

    fn ids(turns: &[Value]) -> Vec<String> {
        turns.iter().map(|t| format!("{}:{}", t["id"].as_str().unwrap(), t["items"].as_array().unwrap().len())).collect()
    }

    #[test]
    fn a_threads_turns_come_oldest_first_with_their_items_in_order() {
        for item_pages in [true, false] {
            let turns = read("th", codex(25, 7, item_pages)).unwrap();
            assert_eq!(ids(&turns), (0..25).map(|t| format!("t{t}:7")).collect::<Vec<_>>(), "item pages: {item_pages}");
            let texts: Vec<&str> = turns[3]["items"].as_array().unwrap().iter().map(|i| i["text"].as_str().unwrap()).collect();
            assert_eq!(texts, ["3/0", "3/1", "3/2", "3/3", "3/4", "3/5", "3/6"]);
        }
    }

    #[test]
    fn only_the_newest_turns_of_a_long_thread_are_read() {
        for item_pages in [true, false] {
            let turns = read("th", codex(75, 3, item_pages)).unwrap();
            assert_eq!(turns.len(), MAX_TURNS, "item pages: {item_pages}");
            assert_eq!((ids(&turns)[0].as_str(), ids(&turns)[MAX_TURNS - 1].as_str()), ("t15:3", "t74:3"));
        }
    }

    /// 4000 items reach into the 14th turn from the end: that one lacks its beginning.
    #[test]
    fn a_turn_read_only_in_part_is_left_out() {
        let turns = read("th", codex(40, 300, true)).unwrap();
        assert_eq!(ids(&turns), (27..40).map(|t| format!("t{t}:300")).collect::<Vec<_>>());
    }

    #[test]
    fn the_only_turn_reached_is_shown_from_its_newest_items() {
        let turns = read("th", codex(2, 5000, true)).unwrap();
        assert_eq!(ids(&turns), [format!("t1:{MAX_ITEMS_PER_TURN}")]);
        assert_eq!(turns[0]["items"][MAX_ITEMS_PER_TURN - 1]["text"], json!("1/4999"));
    }

    #[test]
    fn a_failing_page_keeps_the_turns_read_before_it() {
        let mut inner = codex(10, 30, true);
        let mut asked = 0;
        let turns = read("th", |method, params| {
            asked += 1;
            if asked == 5 {
                anyhow::bail!("gone");
            }
            inner(method, params)
        })
        .unwrap();
        // Three pages of 50: turns 9..6 whole (120), turn 5 reached at its end only.
        assert_eq!(ids(&turns), ["t6:30", "t7:30", "t8:30", "t9:30"].map(String::from));
        assert!(read("th", |_, _| anyhow::bail!("unknown method")).is_err());
        assert!(read("th", codex(0, 0, true)).unwrap().is_empty());
    }
}
