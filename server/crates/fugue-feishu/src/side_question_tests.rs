use super::*;
use fugue_protocol::SessionSnapshot;

fn block(agent: &str, id: &str) -> BlockSnapshot {
    serde_json::from_value(serde_json::json!({
        "block_id": id, "window_id": "w", "session_id": "s", "title": "", "program_name": agent, "cwd": "/", "cols": 60, "rows": 24,
        "cell_width": 8, "cell_height": 16, "pid": 1, "foreground_group": 1, "starting": false, "output_seq": 0, "agent": agent,
    }))
    .unwrap()
}

/// A terminal that draws a panel over an answer of `rows`, scrolled and closed as its agent does.
struct Panels {
    agent: &'static str,
    question: &'static str,
    rows: Vec<String>,
    view: Mutex<View>,
    writes: Mutex<Vec<String>>,
    /// Takes no key.
    stuck: bool,
}

#[derive(Default)]
struct View {
    open: bool,
    expanded: bool,
    top: usize,
}

const SHOWN: usize = 6;

impl Panels {
    fn new(agent: &'static str, question: &'static str, rows: Vec<String>) -> Self {
        let top = if agent == "traex" { rows.len().saturating_sub(SHOWN) } else { 0 };
        Self { agent, question, rows, view: Mutex::new(View { open: true, expanded: false, top }), writes: Mutex::default(), stuck: false }
    }

    fn screen(&self) -> String {
        let view = self.view.lock();
        let mut out = vec!["  an answer of the conversation".to_string(), String::new()];
        let window = |top: usize, n: usize| self.rows[top.min(self.rows.len())..(top + n).min(self.rows.len())].to_vec();
        let rule = "─".repeat(60);
        match (self.agent, view.open) {
            ("agy", true) => {
                out.push(format!(" \x1b[33m┃\x1b[0m \x1b[1m/btw \x1b[0m{}", self.question));
                out.push(" ┃ ".into());
                let count = self.rows.len();
                let (rows, keys) = if count <= SHOWN {
                    (window(0, SHOWN), "Tab to expand · ←/→ to navigate · Enter/Esc to dismiss".to_string())
                } else if view.expanded {
                    let end = (view.top + SHOWN).min(count);
                    (window(view.top, SHOWN), format!("↑/↓ to scroll ({}-{end} of {count}) — Tab to collapse · Enter/Esc to dismiss", view.top + 1))
                } else {
                    (window(0, SHOWN), "... (truncated) — Tab to expand · ←/→ to navigate · Enter/Esc to dismiss".to_string())
                };
                out.extend(rows.iter().map(|r| format!(" ┃   {r}")));
                out.push(format!(" ┃ {keys}"));
            }
            ("traex", true) => {
                out.push("  \x1b[1m\x1b[2m/btw \x1b[0m\x1b[2man earlier one\x1b[0m".into());
                out.push(format!("  \x1b[1m/btw \x1b[0m\x1b[48;2;52;43;52m{}\x1b[0m", self.question));
                out.push(String::new());
                out.extend(window(view.top, SHOWN).iter().map(|r| format!("  {r}")));
                out.push("  ←/→ switch  |  ↑/↓ scroll  |  c copy  |  x clear history  |  esc close".into());
            }
            ("claude", true) => {
                out.push("▔".repeat(60));
                out.push("  \x1b[38;2;168;168;168m(+3 earlier /btw)\x1b[0m".into());
                out.push("\x1b[38;2;168;168;168m  /btw an earlier one\x1b[0m".into());
                out.push(format!("  \x1b[1m/btw \x1b[0m\x1b[38;2;168;168;168m{}\x1b[0m", self.question));
                out.push(String::new());
                let rows = window(view.top, SHOWN);
                for (i, row) in rows.iter().enumerate() {
                    let mark = if i == 0 && view.top > 0 { "↑" } else if i + 1 == rows.len() && view.top + SHOWN < self.rows.len() { "↓" } else { "" };
                    out.push(format!("    {row:<55}{mark}").trim_end().to_string());
                }
                out.extend([String::new(), "  ↑/↓ to scroll · tab to browse · x to clear history · esc to".into(), "  close".into()]);
                return out.join("\r\n");
            }
            ("cursor", true) => {
                out.push(format!(" \x1b[48;2;51;51;51m \x1b[0m /btw {}", self.question));
                out.push(" \x1b[48;2;51;51;51m \x1b[0m".into());
                out.extend(self.rows.iter().map(|r| format!(" \x1b[48;2;51;51;51m \x1b[0m {r}")));
                out.extend([String::new(), " \x1b[2mPress any key to dismiss\x1b[0m".into(), String::new()]);
                return out.join("\r\n");
            }
            _ => {}
        }
        out.extend([rule.clone(), "❯ ".into(), rule, "  status".into()]);
        out.join("\r\n")
    }
}

impl ServerBridge for Panels {
    fn list_sessions(&self) -> Vec<SessionSnapshot> {
        Vec::new()
    }
    fn get_block(&self, id: &str) -> Option<BlockSnapshot> {
        Some(block(self.agent, id))
    }
    fn create_block(&self, _: Option<&str>, _: Option<&str>, _: Option<Vec<String>>, _: Option<String>) -> anyhow::Result<BlockSnapshot> {
        anyhow::bail!("no")
    }
    fn write_block(&self, _: &str, data: &[u8]) -> anyhow::Result<()> {
        let data = String::from_utf8_lossy(data).into_owned();
        let mut view = self.view.lock();
        let end = self.rows.len().saturating_sub(SHOWN);
        if view.open && !self.stuck {
            match (self.agent, data.as_str()) {
                ("agy", "\t") => (view.expanded, view.top) = (!view.expanded, 0),
                ("agy", "\x1b[6~") => view.top = (view.top + SHOWN).min(end),
                ("agy", "\x1b[5~") => view.top = view.top.saturating_sub(SHOWN),
                ("traex", keys) if keys.starts_with("\x1b[A") => view.top = view.top.saturating_sub(keys.len() / 3),
                ("traex", keys) if keys.starts_with("\x1b[B") => view.top = (view.top + keys.len() / 3).min(end),
                ("claude", "\x1b[6~") => view.top = (view.top + SHOWN / 2).min(end),
                ("claude", "\x1b[H") => view.top = 0,
                ("traex" | "agy" | "claude", "\x1b") | ("cursor", " ") => view.open = false,
                _ => {}
            }
        }
        self.writes.lock().push(data);
        Ok(())
    }
    fn resize_block(&self, _: &str, _: u16, _: u16) -> anyhow::Result<()> {
        Ok(())
    }
    fn capture_plain(&self, _: &str, _: bool) -> anyhow::Result<String> {
        Ok(crate::web_terminal::vt_rows(&self.screen()).0)
    }
    fn capture_viewport(&self, id: &str, trim: bool) -> anyhow::Result<String> {
        // The end of it, as a screen that a long answer ran out of.
        let all = self.capture_plain(id, trim)?;
        let rows: Vec<&str> = all.lines().collect();
        Ok(rows[rows.len().saturating_sub(24)..].join("\n"))
    }
    fn capture_vt(&self, _: &str) -> anyhow::Result<Vec<u8>> {
        Ok(self.screen().into_bytes())
    }
    fn subscribe_raw_output(&self, _: &str) -> anyhow::Result<tokio::sync::broadcast::Receiver<Vec<u8>>> {
        anyhow::bail!("no")
    }
    fn app_server_thread(&self, _: &str) -> Option<serde_json::Value> {
        None
    }
}

fn numbered(n: usize) -> Vec<String> {
    // Blank rows and equal ones among them.
    (1..=n).map(|i| if i % 5 == 0 { String::new() } else if i % 7 == 0 { "- the same".into() } else { format!("- line {i}") }).collect()
}

fn settled(term: &Panels, id: &str) -> SideQuestion {
    let block = block(term.agent, id);
    for _ in 0..80 {
        let item = current(term, &block).expect("a side question");
        if !item.streaming {
            return item;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    panic!("still streaming");
}

/// An answer longer than its panel is read whole by scrolling, once, and the panel is left as the
/// user had it; closed, its card keeps the answer.
#[test]
fn a_long_answer_is_read_whole() {
    for agent in ["agy", "traex", "cursor", "claude"] {
        let term = Panels::new(agent, "why is it so?", numbered(43));
        let before = term.screen();
        let id = format!("block:long-{agent}");
        let item = settled(&term, &id);
        assert_eq!(item.answer, numbered(43).join("\n"), "{agent}");
        assert_eq!((item.question.as_str(), item.state, item.partial, item.panel_open), ("why is it so?", State::Answered, false, true), "{agent}");
        assert_eq!(term.screen(), before, "{agent}: the panel as it was");
        let writes = term.writes.lock().len();
        assert_eq!(settled(&term, &id), item);
        assert_eq!(term.writes.lock().len(), writes, "{agent}: read once");
        close(&term, &block(agent, &id)).unwrap();
        let closed = current(&term, &block(agent, &id)).unwrap();
        assert_eq!((closed.id, closed.answer, closed.panel_open), (item.id, item.answer, false));
    }
}

#[test]
fn a_short_answer_needs_no_scrolling() {
    for agent in ["agy", "traex", "cursor", "claude"] {
        let term = Panels::new(agent, "why?", vec!["because".into()]);
        let item = settled(&term, &format!("block:short-{agent}"));
        assert_eq!((item.answer.as_str(), item.partial), ("because", false), "{agent}");
        // TRAE does not say whether there is more.
        assert_eq!(term.writes.lock().len(), usize::from(agent == "traex"), "{agent}");
    }
}

/// The keys go back to the conversation before anything is typed for it: the panel of TRAE, Cursor
/// and Claude Code takes every key, Antigravity's input box is in use beside its card.
#[test]
fn the_panel_is_closed_before_a_prompt() {
    for (agent, keys) in [("traex", "\x1b"), ("claude", "\x1b"), ("cursor", "\x7f")] {
        let term = Panels::new(agent, "why?", vec!["because".into()]);
        let id = format!("block:leave-{agent}");
        leave(&term, &block(agent, &id)).unwrap();
        assert_eq!(term.writes.lock().last().map(String::as_str), Some(keys));
        assert_eq!(current(&term, &block(agent, &id)).unwrap().answer, "because", "read before it closed");
        let count = term.writes.lock().len();
        leave(&term, &block(agent, &id)).unwrap();
        assert_eq!(term.writes.lock().len(), count, "no key without a panel");
        submitted(&term, &block(agent, &id), "go on");
        assert!(current(&term, &block(agent, &id)).unwrap().followed);
    }
    let agy = Panels::new("agy", "why?", vec!["because".into()]);
    leave(&agy, &block("agy", "block:leave-agy")).unwrap();
    assert!(agy.writes.lock().is_empty());
    let stuck = Panels { stuck: true, ..Panels::new("cursor", "why?", vec!["because".into()]) };
    assert!(leave(&stuck, &block("cursor", "block:leave-stuck")).is_err());
}

#[test]
fn what_was_asked_shows_until_its_panel_does() {
    for agent in ["agy", "claude"] {
        let old = Panels::new(agent, "an older one", vec!["old".into()]);
        let b = block(agent, &format!("block:asked-{agent}"));
        submitted(&old, &b, "/btw a new one");
        let asked = current(&old, &b).unwrap();
        assert_eq!((asked.question.as_str(), asked.state), ("a new one", State::Asking), "{agent}: not the panel of the one before");
        let new = Panels::new(agent, "a new one", vec!["new".into()]);
        let answered = current(&new, &b).unwrap();
        assert_eq!((answered.id, answered.answer.as_str(), answered.chat), (asked.id, "new", false), "{agent}");
    }
}

/// A panel closed in the terminal takes its card with it, and the other way round.
#[test]
fn a_panel_and_its_card_go_together() {
    for agent in ["agy", "traex", "cursor", "claude"] {
        let id = format!("block:together-{agent}");
        let term = Panels::new(agent, "why?", vec!["because".into()]);
        let ask = |op, item| request(&term, &id, Request { op, id: item, ..Request::default() }).unwrap()["side_question"].clone();
        let shown = ask("read", "");
        assert_eq!((&shown["answer"], &shown["panel_open"]), (&"because".into(), &true.into()), "{agent}");
        term.view.lock().open = false;
        assert!(ask("read", "").is_null(), "{agent}: closed in the terminal");

        // Opened there again: a card again.
        term.view.lock().open = true;
        let again = ask("read", "");
        assert!(again["id"].is_string() && again["id"] != shown["id"], "{agent}");
        assert!(!ask("dismiss", "btw-other").is_null(), "{agent}: another one is left alone");
        assert!(term.view.lock().open);
        assert!(ask("dismiss", again["id"].as_str().unwrap()).is_null(), "{agent}");
        assert!(!term.view.lock().open, "{agent}: closed here");
        assert!(ask("read", "").is_null(), "{agent}");
    }
}

#[test]
fn panels_are_read_off_the_screens() {
    let card = " ┃ /btw 用中文写两段话介绍一下冒泡排序算法，每段大约八十个\n ┃ 字\n ┃ \n ┃   half of it\n ┃ ⢿  Generating... (Enter/Esc to cancel)\n────\n>\n────";
    let p = agy_card(card, 60).unwrap();
    assert_eq!(p.question, "用中文写两段话介绍一下冒泡排序算法，每段大约八十个字");
    assert_eq!((p.answering, p.rows), (Some(true), vec!["half of it".to_string()]));
    // Its keys take two rows of a narrow terminal.
    let narrow = " ┃ /btw list them\n ┃ \n ┃   1. one\n ┃   2. two\n ┃ ↑/↓ to scroll (1-2 of 40) — Tab to\n ┃ collapse · ←/→ to navigate · Enter/Esc to\n ┃ dismiss\n────";
    let p = agy_card(narrow, 46).unwrap();
    assert_eq!((p.range, p.rows), (Some((1, 2, 40)), vec!["1. one".to_string(), "2. two".to_string()]));
    assert!(agy_card(" ┃ a quote in an answer\n ┃ /btw no\nmore", 60).is_none());

    let p = cursor_panel("  before\n   /btw why\n  \n   ⠰⠰ Thinking\n\n Press any key to dismiss\n\n", 60).unwrap();
    assert_eq!((p.question.as_str(), p.answering, p.rows.len()), ("why", Some(true), 0));
    assert!(cursor_panel("   /btw why\n\n   x\n\n Press any key to dismiss\n\n  → Add a follow-up", 60).is_none(), "scrolled away");

    let cut = "  /btw first\n  /btw a question that is cut where the row of the panel en\n\n  ✶ Answering…\n  ←/→ switch  |  esc close\n───\n❯\n";
    let p = trae_panel(cut, cut, 60).unwrap();
    assert!(p.cut_question && p.answering == Some(true));
    let narrow = "  /btw why\n\n  so\n  ←/→ switch  |  ↑/↓ scroll  |  c copy\n  f fork  |  x clear history\n  esc close\n\n───\n❯\n";
    assert_eq!(trae_panel(narrow, narrow, 46).unwrap().rows, ["so"]);
    let one = "  /btw why\n\n  s, so\n  ↑/↓ scroll  |  c copy  |  f fork  |  s side\n  x clear history  |  esc close\n\n───\n❯\n";
    assert_eq!(trae_panel(one, one, 46).unwrap().rows, ["s, so"]);
    let rule = "▔".repeat(40);
    let claude = |rows: &str| claude_panel(&format!("⏺ before\n{rule}\n{rows}"), &format!("⏺ before\n{rule}\n{rows}"));
    let p = claude("  /btw why is a question so lo…\n\n    ✢ Answering…\n\n  esc to close\n").unwrap();
    assert_eq!((p.question.as_str(), p.cut_question, p.answering, p.rows.len()), ("why is a question so lo…", true, Some(true), 0));
    let old = claude("  /btw why\n\n    So.\n\n    - that                             ↓\n\n  ↑/↓ to scroll · Esc to close").unwrap();
    assert_eq!((old.rows, old.below, old.width), (vec!["So.".to_string(), String::new(), "- that".into()], true, 34));
    assert!(claude("  /btw why\n\n    So.\n\n  esc to close\n\n❯ typed").is_none(), "scrolled away");
    assert!(same_question("a question that is cut where the row of the panel ends, no?", &p.question.replace("why is a question so lo", "a question that is cut"), true));
    assert!(!same_question("a question that is cut where", &p.question, true));
    assert_eq!(asked_in(" /btw  why? "), Some("why?"));
    assert_eq!((asked_in("/btw"), asked_in("/btwx y"), asked_in("say /btw x")), (None, None, None));
}

#[test]
fn wrapped_rows_are_joined() {
    let rows = |t: &[&str]| t.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    assert_eq!(unwrap(&rows(&["one two three four", "five six", "", "next"]), 20), "one two three four five six\n\nnext");
    assert_eq!(unwrap(&rows(&["一二三四五六七八九", "十"]), 20), "一二三四五六七八九十");
    assert_eq!(unwrap(&rows(&["one two three fours", "five"]), 19), "one two three fours five", "a full row that ends with a word");
    assert_eq!(unwrap(&rows(&["https://example.com", "/a/long/path"]), 19), "https://example.com/a/long/path");
    assert_eq!(unwrap(&rows(&["- one two three four", "- five", "1. six"]), 20), "- one two three four\n- five\n1. six");
}

fn codex_screen(wide: bool, inside: bool) -> String {
    let mut rows = Vec::new();
    for i in 0..12 {
        let main = if i < 2 { "" } else { "main" };
        let side = if i == 0 { " Side chat  ×      +  ›" } else { "" };
        rows.push(if wide { format!("{main:<30}│{side}") } else if inside { side.to_string() } else if i == 0 { format!("{:>50}‹", "") } else { main.into() });
    }
    format!("{}\x1b[{}H", rows.join("\r\n"), if inside && wide { "9;34" } else { "9;3" })
}

#[test]
fn codex_says_who_has_the_keys() {
    assert_eq!(codex_pane(&codex_screen(true, true)), Some(true));
    assert_eq!(codex_pane(&codex_screen(true, false)), Some(false));
    assert_eq!(codex_pane(&codex_screen(false, true)), Some(true));
    assert_eq!(codex_pane(&codex_screen(false, false)), None);
    assert_eq!(codex_pane("a × b\r\n"), None);
}

/// A Codex sliding its side chat in: frames with the cursor hidden and anywhere, then the pane with
/// the keys. The first ⌃X c gets lost.
struct Sliding {
    frames: Mutex<Vec<String>>,
    writes: Mutex<Vec<String>>,
}

impl ServerBridge for Sliding {
    fn list_sessions(&self) -> Vec<SessionSnapshot> {
        Vec::new()
    }
    fn get_block(&self, id: &str) -> Option<BlockSnapshot> {
        Some(block("codex", id))
    }
    fn create_block(&self, _: Option<&str>, _: Option<&str>, _: Option<Vec<String>>, _: Option<String>) -> anyhow::Result<BlockSnapshot> {
        anyhow::bail!("no")
    }
    fn write_block(&self, _: &str, data: &[u8]) -> anyhow::Result<()> {
        let mut writes = self.writes.lock();
        writes.push(String::from_utf8_lossy(data).into_owned());
        if writes.concat() == "\x18c\x18c" {
            *self.frames.lock() = vec![codex_screen(true, false)];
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
        let mut frames = self.frames.lock();
        Ok(if frames.len() > 1 { frames.remove(0) } else { frames[0].clone() }.into_bytes())
    }
}

#[test]
fn codexs_keys_are_told_once_its_pane_is_in_place() {
    let moving = format!("{}\x1b[?25l", codex_screen(true, false));
    let codex = Sliding { frames: Mutex::new(vec![moving.clone(), moving.clone(), moving, codex_screen(true, true)]), writes: Mutex::default() };
    leave(&codex, &block("codex", "sliding")).unwrap();
    assert_eq!(codex.writes.lock().concat(), "\x18c\x18c");
    leave(&codex, &block("codex", "sliding")).unwrap();
    assert_eq!(codex.writes.lock().len(), 4, "the conversation has the keys: none typed");
}
