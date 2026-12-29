use super::*;
use crate::side_question::{self, Request};
use fugue_protocol::SessionSnapshot;

/// The logs of the stand-ins' conversations, by terminal: never the user's own.
pub(super) static LOGS: Mutex<std::collections::BTreeMap<String, Option<PathBuf>>> = Mutex::new(std::collections::BTreeMap::new());

fn block(agent: &str, id: &str) -> BlockSnapshot {
    serde_json::from_value(serde_json::json!({
        "block_id": id, "window_id": "w", "session_id": "s", "title": "", "program_name": agent, "cwd": "/", "cols": 120, "rows": 24,
        "cell_width": 8, "cell_height": 16, "pid": 1, "foreground_group": 1, "starting": false, "output_seq": 0, "agent": agent,
    }))
    .unwrap()
}

fn pane(questions: &[&str], answering: bool) -> Screen {
    Screen::Pane(Pane { questions: questions.iter().map(|q| q.to_string()).collect(), whole: true, answering, unanswered: false, asks: true })
}

fn log(key: &str, order: u64, exchanges: &[(&str, &str)]) -> Logged {
    let exchanges = exchanges.iter().map(|(q, a)| Exchange { state: State::Answered, answer: a.to_string(), ..Exchange::asked(q) }).collect();
    Logged { key: key.into(), began: "2099-01-01T00:00:00Z".into(), order, exchanges, followed: false }
}

/// The chat that shows: its id, and its questions with their answers.
fn now(chats: &Chats) -> Option<(String, Vec<(String, String)>)> {
    let chat = &chats.list[chats.current()?];
    Some((chat.id.clone(), chat.exchanges.iter().map(|e| (e.question.clone(), e.answer.clone())).collect()))
}

fn said(chats: &Chats) -> Vec<(String, String)> {
    now(chats).map(|n| n.1).unwrap_or_default()
}

fn pairs(list: &[(&str, &str)]) -> Vec<(String, String)> {
    list.iter().map(|(q, a)| (q.to_string(), a.to_string())).collect()
}

#[test]
fn a_chat_is_followed_from_the_question_to_its_closing() {
    let (mut chats, at) = (Chats::default(), Instant::now());
    let look = |chats: &mut Chats, screen: &Screen, logs: &[Logged], free: bool| chats.refresh(screen, Some(logs.to_vec()), "claude", free, at);
    chats.opened("one", "why?");
    // Its pane is not there yet, the main turn runs.
    look(&mut chats, &Screen::Gone, &[], false);
    assert_eq!(now(&chats), Some(("one".into(), pairs(&[("why?", "")]))));
    look(&mut chats, &pane(&["why?"], false), &[], false);
    let told = chats.list[0].told("claude", false);
    assert_eq!((told.state, told.waits, told.chat, told.asks), (State::Asking, Some(Waits::Turn), true, true));

    let first = log("btw-1@0", 1, &[("why?", "So.")]);
    look(&mut chats, &pane(&["why?"], false), &[first.clone()], true);
    assert_eq!(now(&chats), Some(("one".into(), pairs(&[("why?", "So.")]))));

    // Asked on in the terminal: here at once, its answer with the log.
    look(&mut chats, &pane(&["why?", "and then?"], true), &[first.clone()], true);
    assert_eq!(said(&chats), pairs(&[("why?", "So."), ("and then?", "")]));
    let first = log("btw-1@0", 2, &[("why?", "So."), ("and then?", "Then.")]);
    look(&mut chats, &pane(&["why?", "and then?"], false), &[first.clone()], true);
    assert_eq!(now(&chats), Some(("one".into(), pairs(&[("why?", "So."), ("and then?", "Then.")]))));

    // Something covers it: as before. Hidden or closed there: gone here; shown again: back.
    look(&mut chats, &Screen::Unknown, &[first.clone()], true);
    assert!(now(&chats).is_some());
    look(&mut chats, &Screen::Gone, &[first.clone()], true);
    assert_eq!(now(&chats), None);
    look(&mut chats, &pane(&["why?", "and then?"], false), &[first], true);
    assert_eq!(said(&chats), pairs(&[("why?", "So."), ("and then?", "Then.")]));
}

#[test]
fn of_several_chats_the_one_in_the_pane_is_told() {
    let (mut chats, at) = (Chats::default(), Instant::now());
    let (one, two) = (log("a", 1, &[("why?", "So."), ("and?", "No.")]), log("b", 2, &[("why?", "Because.")]));
    let both = Some(vec![one.clone(), two.clone()]);
    chats.refresh(&pane(&["why?", "and?"], false), both.clone(), "codex", true, at);
    let first = now(&chats).unwrap();
    assert_eq!(first.1, pairs(&[("why?", "So."), ("and?", "No.")]));
    chats.refresh(&pane(&["why?"], false), both.clone(), "codex", true, at);
    let second = now(&chats).unwrap();
    assert_eq!(second.1, pairs(&[("why?", "Because.")]));
    // The same question once more, in a third one.
    chats.refresh(&pane(&["why?"], true), both.clone(), "codex", true, at);
    let third = now(&chats).unwrap();
    assert_eq!(third.1, pairs(&[("why?", "")]));
    assert!(third.0 != first.0 && third.0 != second.0);
    // Scrolled: a part of it says enough.
    let part = Screen::Pane(Pane { questions: vec!["and?".into()], asks: true, ..Pane::default() });
    chats.refresh(&part, both.clone(), "codex", true, at);
    assert_eq!(now(&chats).unwrap().0, first.0);
    // Closed from here: its log, which says nothing of it, does not bring it back.
    chats.closed(&first.0);
    chats.refresh(&Screen::Behind, Some(vec![log("a", 9, &[("why?", "So.")]), two]), "codex", true, at);
    assert_eq!(now(&chats).unwrap().1, pairs(&[("why?", "Because.")]));
}

#[test]
fn a_question_just_sent_stands_until_its_pane_does() {
    let (mut chats, at) = (Chats::default(), Instant::now());
    let one = log("a", 1, &[("why?", "So.")]);
    chats.refresh(&pane(&["why?"], false), Some(vec![one.clone()]), "claude", true, at);
    chats.opened("two", "what else?");
    // The pane still shows the chat before.
    chats.refresh(&pane(&["why?"], false), Some(vec![one.clone()]), "claude", true, Instant::now());
    assert_eq!(now(&chats), Some(("two".into(), pairs(&[("what else?", "")]))));
    chats.refresh(&pane(&["what else?"], true), Some(vec![one.clone()]), "claude", true, Instant::now());
    chats.refresh(&pane(&["why?"], false), Some(vec![one.clone()]), "claude", true, Instant::now());
    assert_eq!(said(&chats), pairs(&[("why?", "So.")]), "closed in the terminal, the one before shows");

    // One whose pane never comes got no answer.
    chats.opened("three", "hm?");
    let late = Instant::now() + OPENING + Duration::from_secs(1);
    chats.refresh(&Screen::Gone, Some(vec![one]), "claude", true, late);
    assert_eq!(chats.list[chats.current().unwrap()].told("claude", false).state, State::Unanswered);
}

#[test]
fn without_a_log_the_answer_waits_for_the_first_message() {
    let (mut chats, at) = (Chats::default(), Instant::now());
    chats.opened("one", "why?");
    chats.refresh(&pane(&["why?"], true), None, "claude", true, at);
    assert_eq!(chats.list[0].waits, None, "it answers");
    chats.refresh(&pane(&["why?"], false), None, "claude", true, at + Duration::from_secs(3600));
    assert_eq!((chats.list[0].waits, chats.list[0].asking()), (Some(Waits::FirstMessage), true));
}

fn record(id: &str, at: &str, exchanges: Option<&[(&str, &str)]>) -> String {
    let mut data = serde_json::json!({ "key": "chat", "id": id });
    if let Some(exchanges) = exchanges {
        data["value"] = exchanges.iter().map(|(q, a)| serde_json::json!({ "question": q, "answer": a, "calls": [] })).collect();
    }
    let row = serde_json::json!({ "type": "system", "timestamp": at, "pluginRow": { "plugin": "cc-plugin-btw", "name": "state:kept", "data": data } });
    format!("{row}\n")
}

#[test]
fn claudes_chats_are_read_on_from_the_log() {
    use std::io::Write;
    let path = std::env::temp_dir().join(format!("fugue-chats-{}.jsonl", uuid::Uuid::new_v4()));
    let write = |text: &str| std::fs::OpenOptions::new().create(true).append(true).open(&path).unwrap().write_all(text.as_bytes()).unwrap();
    let read = || claude_logged(&path).into_iter().map(|c| (c.key.split('@').next().unwrap().to_string(), c.exchanges.len(), c.exchanges.last().unwrap().answer.clone())).collect::<Vec<_>>();
    write("{\"type\":\"user\"}\n");
    write(&record("btw-1", "2026-12-28T08:00:00Z", Some(&[("why?", "So.")])));
    assert_eq!(read(), [("btw-1".to_string(), 1, "So.".to_string())]);
    let first = claude_logged(&path)[0].key.clone();
    write(&record("btw-2", "2026-12-28T08:01:00Z", Some(&[("what?", "That.")])));
    // Half a line is read once it is whole.
    let next = record("btw-1", "2026-12-28T08:02:00Z", Some(&[("why?", "So."), ("and?", "")]));
    write(&next[..60]);
    assert_eq!(read(), [("btw-1".to_string(), 1, "So.".to_string()), ("btw-2".into(), 1, "That.".into())]);
    write(&next[60..]);
    let chats = claude_logged(&path);
    assert_eq!((&chats[0].key, chats[0].exchanges.len(), chats[0].exchanges[1].state), (&first, 2, State::Unanswered));
    assert!(chats[0].order > chats[1].order);
    // Closed; the next one has its id, and is another.
    write(&record("btw-1", "2026-12-28T08:03:00Z", None));
    assert_eq!(read(), [("btw-2".to_string(), 1, "That.".to_string())]);
    write(&record("btw-1", "2026-12-28T08:04:00Z", Some(&[("new", "Yes.")])));
    assert_ne!(claude_logged(&path)[1].key, first);
    std::fs::remove_file(path).unwrap();
}

const MAIN: &str = "11111111-2222-7333-8444-555555555555";

fn user(at: &str, text: &str) -> String {
    let item = serde_json::json!({ "type": "UserMessage", "content": [{ "type": "text", "text": text }] });
    format!("{}\n", serde_json::json!({ "timestamp": format!("2026-12-24T10:00:{at}.000Z"), "type": "event_msg", "payload": { "type": "item_completed", "item": item } }))
}

fn over(at: &str, answer: &str) -> String {
    format!("{}\n", serde_json::json!({ "timestamp": format!("2026-12-24T10:00:{at}.000Z"), "type": "event_msg", "payload": { "type": "task_complete", "last_agent_message": answer } }))
}

#[test]
fn codexs_chats_are_read_from_their_logs() {
    let home = std::env::temp_dir().join(format!("fugue-side-{}", uuid::Uuid::new_v4()));
    let day = home.join("sessions/2026/12/24");
    std::fs::create_dir_all(&day).unwrap();
    let log = |id: &str| day.join(format!("rollout-2026-12-24T10-00-05-{id}.jsonl"));
    let side = |n: u32| format!("11111111-2222-7333-8444-66666666666{n}");
    let meta = |id: &str, more: &str| format!(r#"{{"type":"session_meta","payload":{{"id":"{id}",{more}"base_instructions":{{"text":"\"forked_from_id\":\"x\""}}}}}}"#) + "\n";
    let main = log(MAIN);
    std::fs::write(&main, meta(MAIN, "") + &user("01", "do it")).unwrap();
    let head = |id: &str| meta(id, &format!(r#""forked_from_id":"{MAIN}","thread_source":"tui_side_chat","#)) + "{\"type\":\"event_msg\",\"payload\":{\"type\":\"turn_aborted\"}}\n";
    std::fs::write(log(&side(1)), head(&side(1)) + &user("06", "why?") + &over("09", "**So.**") + &user("10", "wait") + &user("11", "and the rest?")).unwrap();
    std::fs::write(log(&side(2)), head(&side(2)) + &user("30", "later one") + &over("31", "Yes.")).unwrap();
    std::fs::write(log(&side(3)), head(&side(3))).unwrap();
    let row = |n: u32| format!("INSERT INTO threads VALUES ('{}', '{}', '{MAIN}', 'tui_side_chat', 0, 1, {n});", side(n), log(&side(n)).display());
    rusqlite::Connection::open(home.join("state_5.sqlite"))
        .unwrap()
        .execute_batch(&format!(
            "CREATE TABLE threads (id TEXT, rollout_path TEXT, attached_thread_parent_id TEXT, thread_source TEXT, archived INTEGER, updated_at INTEGER, updated_at_ms INTEGER); {}{}{}",
            row(1), row(2), row(3)
        ))
        .unwrap();

    // The terminal names the side chat while that has the keys: the conversation is its parent.
    assert_eq!(crate::codex_lookup::main_rollout(log(&side(1))), main);
    assert_eq!(crate::codex_lookup::main_rollout(main.clone()), main);
    // Its lock may be the one found: a prompt for the conversation went into the side chat.
    for id in [side(1), side(3), MAIN.to_string()] {
        assert_eq!(crate::codex_lookup::main_thread(&home, id), MAIN);
    }
    assert_eq!(crate::codex_lookup::main_thread(&home, "no-log-yet".into()), "no-log-yet");

    std::fs::write(&main, meta(MAIN, "") + &user("01", "do it") + &user("20", "next")).unwrap();
    let chats = codex_logged(&main);
    let told: Vec<_> = chats.iter().map(|c| (c.key.clone(), c.followed, c.exchanges.iter().map(|e| (e.question.as_str(), e.answer.as_str())).collect::<Vec<_>>())).collect();
    assert_eq!(
        told,
        [(side(2), false, vec![("later one", "Yes.")]), (side(1), true, vec![("why?", "**So.**"), ("wait\nand the rest?", "")])],
        "the one written last first; one without a question is none"
    );
    // Both messages of the open question stand in the pane, each with its own mark.
    let mut kept = Chats::default();
    kept.refresh(&pane(&["why?", "wait", "and the rest?"], true), Some(chats), "codex", true, Instant::now());
    assert_eq!(said(&kept).len(), 2);
    std::fs::remove_dir_all(home).unwrap();
}

/// A terminal whose agent has side chats in a pane at the right, with what the stand-in needs of
/// it: clicks, typed text, Enter, the keys that move between pane and conversation.
struct Term {
    agent: &'static str,
    id: String,
    state: Mutex<Inside>,
    blocked: bool,
}

#[derive(Default)]
struct Inside {
    chats: Vec<Vec<(String, String)>>,
    /// What the pane's input holds, and the conversation's.
    side: String,
    main: String,
    focused: bool,
    /// Codex: asks whether to close a chat that answers.
    asks_to_close: bool,
    answering: bool,
    /// Codex: how many Escs its pane, which opens no chat yet, still takes.
    refuses: usize,
    /// Enter does nothing.
    deaf: bool,
    chord: bool,
    enters: usize,
    clicked: Option<(String, Instant)>,
}

const DIVIDER: usize = 60;
const ROWS: usize = 24;

impl Term {
    fn new(agent: &'static str, chats: &[&[(&str, &str)]]) -> Self {
        let id = format!("term-{}", uuid::Uuid::new_v4());
        LOGS.lock().insert(id.clone(), None);
        let chats = chats.iter().map(|c| pairs(c)).collect();
        Self { agent, id, state: Mutex::new(Inside { chats, ..Inside::default() }), blocked: false }
    }

    fn with<T>(&self, look: impl FnOnce(&mut Inside) -> T) -> T {
        look(&mut self.state.lock())
    }

    fn ask(&self, op: &str, id: &str, text: &str) -> (Option<String>, Option<serde_json::Value>) {
        let answer = side_question::request(self, &self.id, Request { op, id, text }).unwrap();
        let asked = answer["side_question"].clone();
        (answer["refused"].as_str().map(String::from), (!asked.is_null()).then_some(asked))
    }

    fn screen(&self) -> String {
        let s = self.state.lock();
        let claude = self.agent == "claude";
        let mut side = vec![String::new(); ROWS];
        let mut main = vec!["an answer".to_string(); ROWS];
        let inner = 120 - DIVIDER - 1;
        let rule = "─".repeat(inner);
        let shown = s.chats.last();
        if let Some(chat) = shown {
            // Codex leaves the row under its tabs to the question of a scrolled answer.
            let mut rows = vec![String::new(); if claude { 1 } else { 2 }];
            for (q, a) in chat {
                let (mark, indent) = if claude { (" ❯ ", "\n   ") } else { ("› ", "\n  ") };
                rows.extend(format!("{mark}{}", q.replace('\n', indent)).lines().map(String::from));
                rows.push(String::new());
                rows.extend([format!("{}{a}", if claude { " ⏺ " } else { "• " }), String::new()]);
            }
            if s.answering {
                rows.push(if claude { " ✻ Answering…".into() } else { "• Working (2s • esc to interrupt)".into() });
            }
            if claude {
                let tabs = if s.chats.len() > 1 { s.chats.iter().map(|_| "A tab").collect::<Vec<_>>().join("   ") } else { String::new() };
                rows[0] = format!(" {tabs:<width$}✕", width = inner - 3);
                let text = if s.side.is_empty() { "Ask a side question".into() } else { s.side.replace('\n', "\n   ") };
                rows.resize(ROWS - 7 - text.lines().count(), String::new());
                let keys = if !s.focused { "   ctrl+x tab to type here · /btw to hide" } else if s.answering { "   esc to stop" } else { "   esc to go back · ctrl+x c to copy" };
                rows.push(rule.clone());
                rows.extend(format!(" ❯ {text}").lines().map(String::from));
                rows.extend([rule.clone(), keys.into()]);
            } else {
                rows[0] = format!("{}    +  ›", s.chats.iter().map(|_| "A tab ×").collect::<Vec<_>>().join("   "));
                let text = if s.side.is_empty() { "Ask a follow-up question".into() } else { s.side.replace('\n', "\n  ") };
                rows.resize(ROWS - 5 - text.lines().count(), String::new());
                rows.push(rule.clone());
                rows.extend(format!("› {text}").lines().map(String::from));
                rows.push(rule);
            }
            if s.asks_to_close {
                rows = ["", " This will stop the running turn. Close", " “A tab”?", "", "  Cancel    Close", "", " ←/→ choose · Enter select · Esc cancel"].map(String::from).to_vec();
            }
            side = rows;
            side.resize(ROWS, String::new());
        }
        if s.refuses > 0 {
            let says: &[&str] = if s.refuses > 1 { &["", " '/side' is unavailable until the current", " conversation has started. Send a message first,", " then try /side again.", " enter retry · esc back"] } else { &["    +  ›", "", " Open in sidebar", "", " You can start a side chat after your first message"] };
            side = says.iter().map(|t| t.to_string()).collect();
            side.resize(ROWS, String::new());
            if s.refuses == 1 {
                side[ROWS - 1] = " esc back · ⌃x - hide pane".into();
            }
        }
        let shown = shown.map(|_| ()).or((s.refuses > 0).then_some(()));
        let whole = "─".repeat(120);
        let input = format!("{}{}", if claude { "❯ " } else { "› " }, s.main);
        let (mut out, bottom) = (Vec::new(), ROWS - 3);
        for i in 0..ROWS {
            if claude && i >= bottom - 1 {
                out.push([whole.as_str(), &input, whole.as_str(), "  status"][i + 1 - bottom].to_string());
                continue;
            }
            if i == 0 && !claude && shown.is_none() {
                out.push(format!("{:>119}‹", ""));
                continue;
            }
            if !claude && i >= bottom {
                main[i] = [input.as_str(), "", "  ? for shortcuts"][i - bottom].to_string();
            }
            out.push(if shown.is_some() { format!("{:<DIVIDER$}│{}", main[i], side[i]) } else { main[i].clone() });
        }
        let cursor = if s.focused { (ROWS - 5, DIVIDER + 6) } else { (bottom + 1, 4) };
        format!("\x1b[?1000h\x1b[?1006h\x1b[?2004h{}\x1b[?25h\x1b[{};{}H", out.join("\r\n"), cursor.0, cursor.1)
    }

    fn click(&self, row: usize, column: usize) {
        let screen = self.screen();
        let (rows, _) = cells(&screen);
        let hit = rows[row].get(column).copied().flatten();
        let mut s = self.state.lock();
        let place = format!("{row} {column}");
        let twice = s.clicked.as_ref().is_some_and(|(at, when)| *at == place && when.elapsed() < Duration::from_millis(500));
        s.clicked = Some((place, Instant::now()));
        if s.chats.is_empty() || twice {
            return;
        }
        if hit == Some('✕') {
            s.chats.pop();
            s.focused = false;
        } else if s.asks_to_close {
            let text: String = rows[row].iter().flatten().collect();
            assert!(text.trim_end().ends_with("Close") && column >= 115 - 45, "a click on Close: {row} {column}");
            s.chats.pop();
            (s.asks_to_close, s.answering, s.focused) = (false, false, !s.chats.is_empty());
        } else if !self.blocked {
            s.focused = column > DIVIDER && row < ROWS - 4;
        }
    }

    fn key(&self, key: &str) {
        let mut s = self.state.lock();
        if s.chord {
            s.chord = false;
            match key {
                "c" => s.focused = false,
                "w" if s.focused && s.answering => s.asks_to_close = true,
                "w" if s.focused => {
                    s.chats.pop();
                    s.focused = !s.chats.is_empty();
                }
                _ => {}
            }
            return;
        }
        match key {
            "\x1b" if s.refuses > 0 => {
                s.refuses -= 1;
                s.focused = s.refuses > 0;
            }
            _ if s.refuses > 0 => panic!("{key:?} into the pane that opens no chat"),
            "\x18" => s.chord = true,
            "\x1f" => s.focused = !s.focused && !s.chats.is_empty(),
            "\x15" if s.focused => {
                let line = s.side.rfind('\n');
                if s.side.ends_with('\n') { s.side.pop(); } else { s.side.truncate(line.map_or(0, |at| at + 1)); }
            }
            "\r" if s.focused => {
                s.enters += 1;
                if !s.deaf {
                    let text = std::mem::take(&mut s.side);
                    s.chats.last_mut().unwrap().push((text, "Sure.".into()));
                }
            }
            text => {
                let text = text.trim_start_matches("\x1b[200~").trim_end_matches("\x1b[201~");
                if s.focused { s.side.push_str(text) } else { s.main.push_str(text) }
            }
        }
    }
}

impl ServerBridge for Term {
    fn list_sessions(&self) -> Vec<SessionSnapshot> {
        Vec::new()
    }
    fn get_block(&self, id: &str) -> Option<BlockSnapshot> {
        let mut block = block(self.agent, id);
        if self.blocked {
            block.activity = Some(fugue_protocol::BlockActivity { phase: Phase::Blocked, ..fugue_protocol::BlockActivity::idle(0) });
        }
        Some(block)
    }
    fn create_block(&self, _: Option<&str>, _: Option<&str>, _: Option<Vec<String>>, _: Option<String>) -> anyhow::Result<BlockSnapshot> {
        anyhow::bail!("no")
    }
    fn write_block(&self, _: &str, data: &[u8]) -> anyhow::Result<()> {
        let text = String::from_utf8_lossy(data).into_owned();
        if let Some(press) = text.strip_prefix("\x1b[<0;") {
            let (column, rest) = press.split_once(';').unwrap();
            self.click(rest.split('M').next().unwrap().parse::<usize>().unwrap() - 1, column.parse::<usize>().unwrap() - 1);
        } else {
            self.key(&text);
        }
        Ok(())
    }
    fn resize_block(&self, _: &str, _: u16, _: u16) -> anyhow::Result<()> {
        Ok(())
    }
    fn capture_plain(&self, _: &str, _: bool) -> anyhow::Result<String> {
        Ok(String::new())
    }
    fn capture_viewport(&self, _: &str, _: bool) -> anyhow::Result<String> {
        Ok(String::new())
    }
    fn subscribe_raw_output(&self, _: &str) -> anyhow::Result<tokio::sync::broadcast::Receiver<Vec<u8>>> {
        anyhow::bail!("no")
    }
    fn capture_vt(&self, _: &str) -> anyhow::Result<Vec<u8>> {
        Ok(self.screen().into_bytes())
    }
}

#[test]
fn a_question_is_typed_into_the_pane_once_and_the_keys_go_back() {
    for agent in ["claude", "codex"] {
        let term = Term::new(agent, &[&[("why?", "So.")]]);
        term.with(|s| (s.main, s.side) = ("a draft".into(), "old words\nof the user".into()));
        let (_, shown) = term.ask("read", "", "");
        let id = shown.unwrap()["id"].as_str().unwrap().to_string();
        let (refused, shown) = term.ask("ask", &id, "and then?\nIn two lines");
        let shown = shown.unwrap();
        assert_eq!((refused, shown["id"].as_str()), (None, Some(id.as_str())), "{agent}");
        assert_eq!((shown["question"].as_str(), shown["exchanges"].as_array().unwrap().len()), (Some("and then?\nIn two lines"), 2), "{agent}");
        term.with(|s| {
            assert_eq!(s.chats[0][1].0, "and then?\nIn two lines", "{agent}");
            assert_eq!((s.enters, s.focused, s.main.as_str(), s.side.as_str()), (1, false, "a draft", ""), "{agent}");
        });
        // Not taken: said so, and Enter is not pressed again.
        term.with(|s| s.deaf = true);
        assert_eq!(term.ask("ask", &id, "once more").0.as_deref(), Some("unsent"), "{agent}");
        assert_eq!(term.with(|s| (s.enters, s.focused)), (2, false), "{agent}");
        // Another chat than the one that shows is left alone.
        assert_eq!(term.ask("ask", "btw-other", "hm?").0.as_deref(), Some("gone"), "{agent}");
        assert_eq!(term.with(|s| s.enters), 2);
    }
}

#[test]
fn nothing_is_typed_while_the_agent_asks_for_a_permission() {
    let mut term = Term::new("claude", &[&[("why?", "So.")]]);
    term.blocked = true;
    assert_eq!(term.ask("ask", "", "and then?").0.as_deref(), Some("blocked"));
    assert_eq!(term.with(|s| (s.main.clone(), s.side.clone(), s.enters)), (String::new(), String::new(), 0));
    // Its ✕ takes a click all the same.
    let (refused, shown) = term.ask("dismiss", "", "");
    assert_eq!((refused, shown.is_none(), term.with(|s| s.chats.len())), (None, true, 0));
}

#[test]
fn a_chat_closed_here_is_closed_in_the_terminal() {
    for agent in ["claude", "codex"] {
        let term = Term::new(agent, &[&[("why?", "So.")], &[("what?", "That.")]]);
        let (_, shown) = term.ask("read", "", "");
        let second = shown.unwrap();
        assert_eq!(second["question"], "what?", "{agent}");
        let (refused, shown) = term.ask("dismiss", second["id"].as_str().unwrap(), "");
        assert_eq!((refused, shown.unwrap()["question"].as_str()), (None, Some("why?")), "{agent}: the one before shows");
        assert_eq!(term.with(|s| s.chats.len()), 1, "{agent}");
        // A client that still showed the other one does not close this.
        term.ask("dismiss", second["id"].as_str().unwrap(), "");
        assert_eq!(term.with(|s| s.chats.len()), 1, "{agent}");
        // The last one, at once after it and while it answers.
        term.with(|s| s.answering = true);
        let (refused, shown) = term.ask("dismiss", "", "");
        assert_eq!((refused, shown), (None, None), "{agent}");
        assert_eq!(term.with(|s| (s.chats.len(), s.focused)), (0, false), "{agent}");
    }
}

#[test]
fn a_chat_closed_in_the_terminal_is_gone_here() {
    for agent in ["claude", "codex"] {
        let term = Term::new(agent, &[&[("why?", "So.")]]);
        assert!(term.ask("read", "", "").1.is_some());
        term.with(|s| s.chats.clear());
        assert_eq!(term.ask("read", "", "").1, None, "{agent}");
    }
}

#[test]
fn before_the_first_message_codex_opens_no_chat() {
    let mut term = Term::new("codex", &[]);
    term.with(|s| (s.refuses, s.focused) = (2, true));
    // Asked in the terminal: it is told there. A prompt from a client gets the conversation's input.
    assert_eq!(term.ask("read", "", ""), (None, None));
    side_question::leave(&term, &block("codex", &term.id)).unwrap();
    assert_eq!(term.with(|s| (s.refuses, s.focused)), (0, false));

    term.with(|s| (s.refuses, s.focused) = (2, true));
    side_question::submitted(&term, &block("codex", &term.id), "/btw why?");
    assert_eq!(term.with(|s| (s.refuses, s.focused)), (0, false), "put away");
    let told = term.ask("read", "", "").1.unwrap();
    assert_eq!((&told["question"], &told["state"], &told["waits"], &told["asks"]), (&"why?".into(), &"unanswered".into(), &"first_message".into(), &false.into()));
    let id = told["id"].as_str().unwrap().to_string();
    // The next one, after a message, is another chat.
    term.with(|s| s.chats.push(pairs(&[("why?", "So.")])));
    let next = term.ask("read", "", "").1.unwrap();
    assert!(next["id"] != id.as_str() && next["waits"].is_null() && next["asks"] == true, "{next}");
    // Closed from its card, one that never opened goes.
    let early = Term::new("codex", &[]);
    early.with(|s| (s.refuses, s.focused) = (1, true));
    side_question::submitted(&early, &block("codex", &early.id), "/btw why?");
    assert_eq!(early.ask("dismiss", "", ""), (None, None));
    term.blocked = true;
    assert_eq!(term.ask("dismiss", "", "").0.as_deref(), Some("blocked"), "a chat that shows stays");
    assert!(!codex_refused(&Term::new("codex", &[&[("'/side' is unavailable", "enter retry · esc back")]]).screen()), "not what a chat says of it");
}

#[test]
fn codexs_pane_is_read() {
    let term = Term::new("codex", &[&[("one", "1")], &[("why?", "So."), ("and a longer one?", "Then.")]]);
    let view = codex_view(&term.screen()).unwrap();
    assert_eq!((view.questions, view.tabs, view.focused, view.typed.as_str()), (vec!["why?".to_string(), "and a longer one?".into()], 2, false, ""));
    assert_eq!(codex_asks_to_close(&term.screen()), None);
    term.with(|s| s.asks_to_close = true);
    let (row, column) = codex_asks_to_close(&term.screen()).unwrap();
    let (rows, _) = cells(&term.screen());
    assert_eq!(rows[row][column], Some('o'), "inside the word");

    // An answer longer than the pane: its question stays in the first row, cut.
    let long = Term::new("codex", &[&[("one", "1")]]).screen().replacen("│\r\n", "│› and a longer question that…\r\n", 1).replace("│› one", "│  line 6").replace("│• 1", "│  line 7");
    let long = codex_view(&long).unwrap();
    assert_eq!(long.questions, ["and a longer question that…"]);
    let mut chats = Chats::default();
    let screen = Screen::Pane(Pane { questions: long.questions, answering: true, asks: true, ..Pane::default() });
    chats.opened("a", "why?");
    chats.refresh(&pane(&["why?", "and a longer question that goes on?"], true), Some(Vec::new()), "codex", false, Instant::now());
    chats.refresh(&screen, Some(Vec::new()), "codex", false, Instant::now());
    assert_eq!(now(&chats), Some(("a".into(), pairs(&[("why?", ""), ("and a longer question that goes on?", "")]))));

    let (cols, narrow) = (CODEX_BESIDE, CODEX_BESIDE - 20);
    let bare = |footer: &str| format!("{:>30}‹\r\nmain\r\n› \r\n  {footer}\x1b[?25h\x1b[3;3H", "");
    assert_eq!(codex_screen(&bare("? for shortcuts"), cols), Screen::Gone);
    assert_eq!(codex_screen(&bare("? for shortcuts · ⌃/ for side"), narrow), Screen::Behind);
    assert_eq!(codex_screen(&bare("? for shortcuts"), narrow), Screen::Gone);
    assert_eq!(codex_screen(&bare("tab to queue message"), narrow), Screen::Unknown);
    assert_eq!(codex_screen(&bare("? for shortcuts").replace("?25h", "?25l"), cols), Screen::Unknown, "it slides");
}
