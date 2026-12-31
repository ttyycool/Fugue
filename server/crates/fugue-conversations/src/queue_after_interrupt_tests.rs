use super::*;
use parking_lot::Mutex as PMutex;
use serde_json::json;

/// A Codex terminal as the server sees it: its activity, its conversation (`turns`), its screen
/// (the queue Codex draws above its input box, the box's text) and what Enter does there: with
/// the box empty and the agent resting, Enter starts the queue (the agent goes to work); with
/// text in the box, that text goes.
struct FakeCodex {
    id: String,
    phase: PMutex<&'static str>,
    turn: PMutex<u64>,
    turns: PMutex<Vec<Value>>,
    asking: PMutex<bool>,
    queue: PMutex<Vec<String>>,
    typed: PMutex<String>,
    /// The screen draws the queue (an agent that does not: no rows for it).
    draws_queue: bool,
    /// Enter on the empty box does nothing (an agent that does not start its queue so).
    enter_starts_queue: bool,
    /// `thread/queue/delete` gives a queued prompt back (Codex 0.180).
    gives_back: bool,
    /// What is typed never stands in the box.
    deaf: bool,
    /// The input box's width: longer text is drawn over several rows.
    box_width: usize,
    writes: PMutex<Vec<String>>,
    started: PMutex<Vec<String>>,
}

impl FakeCodex {
    fn new(id: &str) -> Self {
        Self {
            id: id.into(),
            phase: PMutex::new("working"),
            turn: PMutex::new(4),
            turns: PMutex::new(vec![json!({ "id": "u1", "kind": "user", "text": "write the essay" })]),
            asking: PMutex::new(false),
            queue: PMutex::new(Vec::new()),
            typed: PMutex::new(String::new()),
            draws_queue: true,
            enter_starts_queue: true,
            gives_back: false,
            deaf: false,
            box_width: 200,
            writes: PMutex::new(Vec::new()),
            started: PMutex::new(Vec::new()),
        }
    }

    /// The user presses Esc in the terminal: the turn ends interrupted.
    fn interrupt(&self) {
        *self.phase.lock() = "idle";
        self.turns.lock().push(json!({ "id": "codex-n-9", "kind": "notice", "text": INTERRUPTED_NOTICE }));
    }

    /// Codex puts its queue back into the input box on the interrupt (`extra`: what the user had
    /// typed there, kept after it).
    fn restore(&self, extra: &str) {
        let queued: Vec<String> = self.queue.lock().drain(..).collect();
        let mut text = queued.join("\n");
        text.push_str(extra);
        *self.typed.lock() = text;
    }

    /// The turn ends normally: Codex starts its queue itself.
    fn end_normally(&self) {
        self.turns.lock().push(json!({ "id": "a1", "kind": "assistant", "text": "done" }));
        self.start_queue();
    }

    fn start_queue(&self) {
        let queue: Vec<String> = self.queue.lock().drain(..).collect();
        if queue.is_empty() {
            return;
        }
        *self.phase.lock() = "working";
        *self.turn.lock() += 1;
        for (i, text) in queue.iter().enumerate() {
            self.turns.lock().push(json!({ "id": format!("q{i}-{}", text.len()), "kind": "user", "text": text }));
        }
        self.started.lock().extend(queue);
    }

    fn screen(&self) -> String {
        let mut rows = vec!["• Read the build log".to_string()];
        if self.turns.lock().last().and_then(|t| t.get("kind").and_then(Value::as_str).map(String::from)).as_deref() == Some("notice") {
            rows.push("■ Conversation interrupted - tell the model what to do differently.".into());
        }
        let queue = self.queue.lock().clone();
        if self.draws_queue && !queue.is_empty() {
            rows.push("  Queued follow-up inputs".into());
            for q in queue {
                rows.push(format!("    ↳ {q}"));
            }
            rows.push("      ⌥ + ↑ edit last queued message".into());
        }
        rows.push(String::new());
        // The box's rows: the text cut at its width (inside a word too, as a long word wraps).
        let typed: Vec<char> = self.typed.lock().chars().collect();
        let mut chunks: Vec<String> = typed.chunks(self.box_width).map(|c| c.iter().collect()).collect();
        if chunks.is_empty() {
            chunks.push(String::new());
        }
        for (i, chunk) in chunks.iter().enumerate() {
            rows.push(format!("{} {chunk}", if i == 0 { "›" } else { " " }));
        }
        rows.push(String::new());
        rows.push("  gpt-5.5 high · 62% left · ~/w".into());
        rows.join("\n")
    }

    fn block(&self) -> BlockSnapshot {
        serde_json::from_value(json!({
            "block_id": self.id, "window_id": "window:a", "session_id": "session:a", "title": "", "label": null,
            "program_name": "codex", "cwd": "/w", "cols": 100, "rows": 30, "cell_width": 0, "cell_height": 0, "pid": 1,
            "foreground_group": 2, "starting": false, "exited": null, "output_seq": 0, "statuses": {}, "agent": "codex",
            "activity": { "v": 1, "rev": 1, "phase": *self.phase.lock(), "since_ms": 0, "turn": *self.turn.lock(),
                          "seen": true, "source": "log", "confidence": "derived" }
        }))
        .unwrap()
    }
}

impl ServerBridge for FakeCodex {
    fn list_sessions(&self) -> Vec<fugue_protocol::SessionSnapshot> {
        Vec::new()
    }
    fn get_block(&self, id: &str) -> Option<BlockSnapshot> {
        (id == self.id).then(|| self.block())
    }
    fn create_block(&self, _: Option<&str>, _: Option<&str>, _: Option<Vec<String>>, _: Option<String>) -> anyhow::Result<BlockSnapshot> {
        anyhow::bail!("no")
    }
    fn write_block(&self, _: &str, data: &[u8]) -> anyhow::Result<()> {
        let data = String::from_utf8_lossy(data).into_owned();
        self.writes.lock().push(data.clone());
        if self.deaf {
            anyhow::bail!("the terminal is gone");
        }
        if data != "\r" {
            self.typed.lock().push_str(&data);
        } else {
            let typed = std::mem::take(&mut *self.typed.lock());
            if !typed.is_empty() {
                *self.phase.lock() = "working";
                self.turns.lock().push(json!({ "id": "typed", "kind": "user", "text": typed }));
            } else if self.enter_starts_queue && *self.phase.lock() != "working" {
                self.start_queue();
            }
        }
        Ok(())
    }
    fn resize_block(&self, _: &str, _: u16, _: u16) -> anyhow::Result<()> {
        Ok(())
    }
    fn capture_plain(&self, _: &str, _: bool) -> anyhow::Result<String> {
        Ok(self.screen())
    }
    fn capture_viewport(&self, _: &str, _: bool) -> anyhow::Result<String> {
        Ok(self.screen())
    }
    fn capture_vt(&self, _: &str) -> anyhow::Result<Vec<u8>> {
        Ok(Vec::new())
    }
    fn subscribe_raw_output(&self, _: &str) -> anyhow::Result<tokio::sync::broadcast::Receiver<Vec<u8>>> {
        anyhow::bail!("no")
    }
    fn take_queued_prompt(&self, _: &str, prompts: &[String]) -> anyhow::Result<Option<String>> {
        let mut queue = self.queue.lock();
        let at = queue.iter().position(|text| self.gives_back && prompts.contains(text));
        Ok(at.map(|at| queue.remove(at)))
    }
    fn queue_agent_prompt(&self, _: &str, text: &str) -> anyhow::Result<bool> {
        self.queue.lock().push(text.into());
        Ok(true)
    }
    fn deck_transcript(&self, _: &str, _: &Value) -> anyhow::Result<Value> {
        let question = if *self.asking.lock() { json!({ "tool_use_id": "q" }) } else { Value::Null };
        Ok(json!({ "source": "track_a_codex", "turns": self.turns.lock().clone(), "pending_question": question }))
    }
}

/// Queues `text` as `try_queue` does once the agent's queue took it.
fn queue(term: &FakeCodex, text: &str) {
    term.queue.lock().push(text.into());
    note_queued(term, &term.id, text);
}

/// The watcher's looks, a second apart as the block poll makes them, `n` times; what it sent.
fn watch(term: &FakeCodex, n: usize) -> Vec<String> {
    let mut sent = Vec::new();
    for _ in 0..n {
        if has_waiting(&term.id) {
            if let Some((block, text)) = due(term, &term.id) {
                if send_now(term, &block, &text, true).is_ok() {
                    sent.push(text);
                }
            }
        }
        std::thread::sleep(SETTLE + Duration::from_millis(50));
    }
    sent
}

fn enters(term: &FakeCodex) -> usize {
    term.writes.lock().iter().filter(|w| *w == "\r").count()
}

#[test]
fn the_decision() {
    assert_eq!(step(true, Some(Phase::Idle), false, true), Step::Forget, "in the log: delivered");
    assert_eq!(step(false, Some(Phase::Working), false, true), Step::Wait);
    assert_eq!(step(false, Some(Phase::Blocked), false, true), Step::Wait, "asking for approval");
    assert_eq!(step(false, Some(Phase::Idle), true, true), Step::Wait, "a question is open");
    assert_eq!(step(false, Some(Phase::Done), false, false), Step::Wait, "a normal end: Codex starts the queue");
    assert_eq!(step(false, Some(Phase::Done), false, true), Step::Send);
    assert_eq!(step(false, None, false, true), Step::Send);

    assert_eq!(press(Some(""), true, true, "p"), Press::Enter);
    assert_eq!(press(Some("  "), true, true, "p"), Press::Enter);
    assert_eq!(press(Some("typed there"), true, true, "p"), Press::Leave("input"), "never Enter on the user's text");
    assert_eq!(press(Some("typed there"), true, false, "p"), Press::Leave("input"));
    assert_eq!(press(None, true, false, "p"), Press::Leave("input"), "no input box: a dialog or menu");
    assert_eq!(press(Some(""), false, true, "p"), Press::Leave("queue"), "the watcher needs the queue on screen");
    assert_eq!(press(Some(""), false, false, "p"), Press::Enter, "立即发送 clicked does not");
    // Put back into the box by the interrupt: the prompt alone, no longer queued.
    assert_eq!(press(Some("fix the login page"), false, true, "fix the login page"), Press::Enter);
    assert_eq!(press(Some("fix the login\npage"), false, true, "fix the login page"), Press::Enter, "wrapped");
    assert_eq!(press(Some("fix the lo\ngin page"), false, true, "fix the login page"), Press::Enter, "wrapped inside a word");
    assert_eq!(press(Some("fix the login page"), true, true, "fix the login page"), Press::Leave("input"), "still queued too: typed by the user");
    assert_eq!(press(Some("fix the login page and the header"), false, true, "fix the login page"), Press::Leave("input"));
    assert_eq!(press(Some("fix the login"), false, false, "fix the login page"), Press::Leave("input"));
    assert!(restored("  a\n b  ", "a b") && !restored("", "") && !restored("ab", "abc"));
}

#[test]
fn the_queue_and_the_interrupt_are_read() {
    let screen = "• Ran tests\n■ Conversation interrupted - tell the model what to do differently.\n  Queued follow-up inputs\n    ↳ 顺便修一下登录页的样式，然后跑一遍测试\n      ⌥ + ↑ edit last queued message\n\n› \n";
    assert!(queue_shows("顺便修一下登录页的样式，然后跑一遍测试", screen));
    let cut = "  Queued follow-up inputs\n    ↳ please refactor the parser and keep the old te…\n› ";
    assert!(queue_shows("please refactor the parser and keep the old tests passing", cut), "cut at the edge");
    assert!(!queue_shows("another message", screen));
    // Above the interrupt line: the conversation, not the queue.
    let history = "› fix the build\n• Done\n■ Conversation interrupted\n\n› ";
    assert!(!queue_shows("fix the build", history));
    // Wrapped over two rows.
    let wrapped = "  Messages to be submitted at end of turn\n    ↳ please refactor the parser and\n      keep the old tests\n› ";
    assert!(queue_shows("please refactor the parser and keep the old tests", wrapped));
    assert!(!queue_shows("x", "no input box here"));
    assert!(!queue_shows("", wrapped));

    let turns = |t: Value| json!({ "turns": t });
    assert!(interrupted(&turns(json!([{ "kind": "user", "text": "a" }, { "kind": "notice", "text": INTERRUPTED_NOTICE }]))));
    assert!(!interrupted(&turns(json!([{ "kind": "notice", "text": INTERRUPTED_NOTICE }, { "kind": "assistant", "text": "b" }]))));
    assert!(!interrupted(&turns(json!([{ "kind": "notice", "text": "上下文已压缩" }]))));
    assert!(!interrupted(&Value::Null));
    assert_eq!(user_turns_with(&turns(json!([{ "kind": "user", "text": "fix  the\nbuild" }, { "kind": "user", "text": "x" }])), "fix the build"), 1);
    // Prompts that waited together make one turn; a part of a line is not the prompt.
    let joined = turns(json!([{ "id": "u1", "kind": "user", "text": "fix the login page\ntwo\n\nparagraphs\nok" }, { "id": "deck-queued-1", "kind": "user", "text": "ok" }]));
    for (text, n) in [("fix the login page", 1), ("two\n\nparagraphs", 1), ("two  paragraphs", 1), ("ok", 1), ("login page", 0), ("paragraphs\nfix", 0), ("", 0)] {
        assert_eq!(user_turns_with(&joined, text), n, "{text:?}");
    }
}

/// Interrupted with the prompt queued: sent once, by one Enter, after the agent rested a moment.
#[test]
fn an_interrupt_sends_the_waiting_prompt_once() {
    let term = FakeCodex::new("block:qa-1");
    queue(&term, "fix the login page");
    assert!(watch(&term, 1).is_empty(), "working: nothing");
    term.interrupt();
    let sent = watch(&term, 3);
    assert_eq!(sent, ["fix the login page"]);
    assert_eq!(enters(&term), 1);
    assert_eq!(term.started.lock().clone(), ["fix the login page"]);
    // It is in the log now: forgotten, so a second interrupt right after presses nothing.
    term.interrupt();
    assert!(watch(&term, 3).is_empty());
    assert_eq!(enters(&term), 1);
    assert!(!has_waiting(&term.id));
}

/// A normal end: Codex starts its queue itself, Fugue presses nothing.
#[test]
fn a_normal_end_is_left_to_codex() {
    let term = FakeCodex::new("block:qa-2");
    queue(&term, "fix the login page");
    term.end_normally();
    *term.phase.lock() = "done";
    assert!(watch(&term, 3).is_empty());
    assert_eq!(enters(&term), 0);
    assert_eq!(term.started.lock().clone(), ["fix the login page"]);
    assert!(!has_waiting(&term.id));
}

/// Text in the input box: never Enter; the prompt waits, and is not tried again for this
/// interrupt once the box is emptied.
#[test]
fn text_in_the_box_is_never_sent() {
    let term = FakeCodex::new("block:qa-3");
    queue(&term, "fix the login page");
    *term.typed.lock() = "my own words".into();
    term.interrupt();
    assert!(watch(&term, 3).is_empty());
    assert_eq!(enters(&term), 0);
    assert_eq!(term.typed.lock().clone(), "my own words");
    assert_eq!(term.queue.lock().clone(), ["fix the login page"]);
    // Clicked 立即发送 while the text is there: refused the same way.
    assert_eq!(send_now(&term, &term.block(), "fix the login page", false), Err("input"));
    assert_eq!(enters(&term), 0);
}

/// An open question or approval: the agent asks, nothing is pressed.
#[test]
fn a_question_holds_it() {
    let term = FakeCodex::new("block:qa-4");
    queue(&term, "fix the login page");
    term.interrupt();
    *term.asking.lock() = true;
    assert!(watch(&term, 3).is_empty());
    *term.phase.lock() = "blocked";
    *term.asking.lock() = false;
    assert!(watch(&term, 2).is_empty());
    assert_eq!(enters(&term), 0);
}

/// Two actors: the desktop's Enter (its own prompt) took the queue just before the watcher's turn;
/// the watcher reads again, finds the agent at work, and presses nothing.
#[test]
fn a_second_actor_finds_the_queue_taken() {
    let term = FakeCodex::new("block:qa-5");
    term.queue.lock().push("the desktop's prompt".into());
    queue(&term, "the page's prompt");
    term.interrupt();
    assert!(watch(&term, 1).is_empty(), "settling");
    let (block, text) = due(&term, &term.id).expect("due");
    // The desktop presses first.
    term.write_block(&term.id, b"\r").unwrap();
    assert_eq!(send_now(&term, &block, &text, true), Err("busy"));
    assert_eq!(enters(&term), 1, "only the desktop's");
    assert_eq!(term.started.lock().clone(), ["the desktop's prompt", "the page's prompt"]);
}

/// Enter that does not start the queue (an agent that wants something else): pressed once, and
/// never again for the same interrupt.
#[test]
fn a_press_that_does_nothing_is_not_repeated() {
    let mut term = FakeCodex::new("block:qa-6");
    term.enter_starts_queue = false;
    queue(&term, "fix the login page");
    term.interrupt();
    assert!(watch(&term, 4).is_empty());
    assert_eq!(enters(&term), 1);
    assert!(has_waiting(&term.id), "still waiting: the page says so, 立即发送 stays");
}

/// The watcher needs the screen to show the prompt queued; 立即发送 clicked does not.
#[test]
fn no_queue_on_screen_leaves_it_to_the_user() {
    let mut term = FakeCodex::new("block:qa-7");
    term.draws_queue = false;
    queue(&term, "fix the login page");
    term.interrupt();
    assert!(watch(&term, 3).is_empty());
    assert_eq!(enters(&term), 0);
    assert_eq!(send_now(&term, &term.block(), "fix the login page", false), Ok(()));
    assert_eq!(enters(&term), 1);
    assert_eq!(term.started.lock().clone(), ["fix the login page"]);
}

/// 立即发送 only after an interrupt: while the agent works, or after a normal end, it is refused.
#[test]
fn send_now_needs_an_interrupted_resting_agent() {
    let term = FakeCodex::new("block:qa-8");
    term.queue.lock().push("fix the login page".into());
    assert_eq!(send_now(&term, &term.block(), "fix the login page", false), Err("busy"));
    *term.phase.lock() = "done";
    assert_eq!(send_now(&term, &term.block(), "fix the login page", false), Err("queue"));
    assert_eq!(enters(&term), 0);
}

/// Codex put the queued prompt back into its input box on the interrupt: the box holds it alone,
/// the queue is empty. Enter sends exactly it, once.
#[test]
fn a_prompt_put_back_in_the_box_is_sent() {
    let term = FakeCodex::new("block:qa-9");
    queue(&term, "fix the login page");
    term.interrupt();
    term.restore("");
    assert_eq!(watch(&term, 3), ["fix the login page"]);
    assert_eq!(enters(&term), 1);
    assert!(term.typed.lock().is_empty());
    assert_eq!(user_turns_with(&term.deck_transcript(&term.id, &json!({})).unwrap(), "fix the login page"), 1);
    term.interrupt();
    assert!(watch(&term, 2).is_empty());
    assert_eq!(enters(&term), 1, "once");
}

/// The prompt put back after what the user had typed there: never Enter.
#[test]
fn a_put_back_prompt_with_the_users_words_is_not_sent() {
    let term = FakeCodex::new("block:qa-10");
    queue(&term, "fix the login page");
    term.interrupt();
    term.restore("\nand also the header");
    assert!(watch(&term, 3).is_empty());
    assert_eq!(enters(&term), 0);
    assert_eq!(term.typed.lock().clone(), "fix the login page\nand also the header");
    assert_eq!(send_now(&term, &term.block(), "fix the login page", false), Err("input"), "nor on 立即发送");
}

/// A long prompt put back is drawn over several rows of the box (cut inside words): still the
/// prompt, sent.
#[test]
fn a_wrapped_long_prompt_put_back_is_sent() {
    let mut term = FakeCodex::new("block:qa-11");
    term.box_width = 23;
    let long = "please refactor the configuration parser so that nested tables keep their order, then run the whole test suite";
    queue(&term, long);
    term.interrupt();
    term.restore("");
    assert!(term.screen().lines().filter(|l| l.starts_with("  ")).count() >= 3, "{}", term.screen());
    assert_eq!(watch(&term, 3), [long]);
    assert_eq!(enters(&term), 1);
}

/// The desktop submitted the put-back prompt first (its own, with ours in the same box): the
/// watcher reads again and presses nothing, also before the agent's activity says it works.
#[test]
fn a_second_actor_finds_the_put_back_prompt_gone() {
    let term = FakeCodex::new("block:qa-12");
    queue(&term, "fix the login page");
    term.interrupt();
    term.restore("");
    assert!(watch(&term, 1).is_empty(), "settling");
    let (block, text) = due(&term, &term.id).expect("due");
    term.write_block(&term.id, b"\r").unwrap();
    *term.phase.lock() = "idle";
    assert!(send_now(&term, &block, &text, true).is_err());
    assert_eq!(enters(&term), 1, "only the desktop's");
}

/// Codex 0.180 stops its queue at an interrupt, draws nothing of it, and Enter does not start it.
fn stopped_queue(id: &str) -> FakeCodex {
    let mut term = FakeCodex::new(id);
    (term.draws_queue, term.enter_starts_queue, term.gives_back) = (false, false, true);
    term
}

/// The first one is taken out of the stopped queue and typed; the rest is Codex's, which goes on
/// with its queue after that turn.
#[test]
fn a_stopped_queue_goes_on_with_its_first_prompt_typed() {
    let term = stopped_queue("block:qa-13");
    queue(&term, "fix the login page");
    queue(&term, "fix the header");
    term.interrupt();
    assert_eq!(watch(&term, 4), ["fix the login page"]);
    assert_eq!(term.writes.lock().concat(), "fix the login page\r");
    assert_eq!(term.queue.lock().clone(), ["fix the header"]);
}

/// 立即发送 takes the prompt it was clicked on.
#[test]
fn send_now_types_the_clicked_prompt_of_a_stopped_queue() {
    let term = stopped_queue("block:qa-14");
    queue(&term, "fix the login page");
    queue(&term, "fix the header");
    term.interrupt();
    assert_eq!(send_now(&term, &term.block(), "fix the header", false), Ok(()));
    assert_eq!(term.writes.lock().concat(), "fix the header\r");
    assert_eq!(term.queue.lock().clone(), ["fix the login page"]);
}

#[test]
fn a_prompt_taken_out_and_not_typed_goes_back() {
    let mut term = stopped_queue("block:qa-15");
    term.deaf = true;
    queue(&term, "fix the login page");
    term.interrupt();
    assert_eq!(send_now(&term, &term.block(), "fix the login page", false), Err("unsent"));
    assert_eq!(term.queue.lock().clone(), ["fix the login page"]);
    // Text of the user's in the box: nothing is taken out.
    let term = stopped_queue("block:qa-16");
    queue(&term, "fix the login page");
    *term.typed.lock() = "my own words".into();
    term.interrupt();
    assert_eq!(send_now(&term, &term.block(), "fix the login page", false), Err("input"));
    assert_eq!(term.queue.lock().clone(), ["fix the login page"]);
}

/// A resting Codex gets a prompt typed, not queued: what waits in a stopped queue is not sent, and
/// the queue is looked at only every few seconds.
#[test]
fn a_prompt_is_queued_only_while_codex_works() {
    use crate::agent_input::try_queue;
    let term = stopped_queue("block:qa-17");
    assert!(try_queue(&term, &term.block(), "fix the login page", false), "at work");
    term.interrupt();
    assert!(!try_queue(&term, &term.block(), "fix the header", false));
    assert_eq!(term.queue.lock().clone(), ["fix the login page"]);
    // Text in its box: queued, unless the caller empties the box first.
    *term.typed.lock() = "my own words".into();
    assert!(!try_queue(&term, &term.block(), "fix the header", true));
    assert!(try_queue(&term, &term.block(), "fix the header", false));
    let traex: BlockSnapshot = { let mut block = term.block(); block.agent = Some("traex".into()); block };
    *term.typed.lock() = String::new();
    assert!(try_queue(&term, &traex, "fix the footer", false), "TRAE as before");
}
