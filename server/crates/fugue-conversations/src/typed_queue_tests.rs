use super::*;
use crate::queue_terminal_stand_in::QueueTerminal;
use std::sync::Arc;

/// The block poll's looks, a second apart, `n` times; what sending answered.
fn watch(term: &QueueTerminal, n: usize) -> Vec<Result<(), &'static str>> {
    (0..n)
        .filter_map(|_| {
            let sent = (has_waiting(&term.id) && due(term, &term.id)).then(|| send_left(term, &term.id));
            std::thread::sleep(SETTLE / 2 + Duration::from_millis(60));
            sent
        })
        .collect()
}

#[test]
fn what_an_interrupt_put_into_antigravitys_box_goes_once() {
    let term = QueueTerminal::new("agy", "tq-agy-1").busy_with(&["fix the login page", "two\n\nparagraphs"]);
    assert!(watch(&term, 4).is_empty(), "waiting behind the turn");
    term.write_block(&term.id, b"\x03").unwrap();
    assert_eq!(watch(&term, 5), [Ok(())]);
    assert_eq!(term.turns(), ["build it", "fix the login page\ntwo\n\nparagraphs"]);
    assert_eq!(term.writes(), ["\x03", "\r"]);
}

#[test]
fn a_long_queue_scrolled_in_antigravitys_box_goes_too() {
    let long = (1..=14).map(|n| format!("step {n}")).collect::<Vec<_>>().join("\n");
    let term = QueueTerminal::new("agy", "tq-agy-2").busy_with(&["fix the login page", &long]);
    term.write_block(&term.id, b"\x03").unwrap();
    assert_eq!(watch(&term, 5), [Ok(())]);
    assert_eq!(term.turns()[1], format!("fix the login page\n{long}"));
}

#[test]
fn other_text_in_antigravitys_box_is_not_sent() {
    let term = QueueTerminal::new("agy", "tq-agy-3").busy_with(&["fix the login page"]);
    term.write_block(&term.id, b"\x03").unwrap();
    term.write_block(&term.id, b" and the header").unwrap();
    assert!(watch(&term, 4).is_empty());
    assert_eq!(term.input(), "fix the login page and the header");
    // Nor deleted for the next prompt: it holds one that was never sent.
    assert_eq!(empty_agy_box(&term, &term.id), Err("input"));
    assert_eq!(agy_send_now(&term, &term.id), Err("input"));
}

#[test]
fn an_enter_that_does_nothing_is_not_repeated() {
    let mut term = QueueTerminal::new("agy", "tq-agy-4").busy_with(&["fix the login page"]);
    term.stuck = true;
    term.write_block(&term.id, b"\x03").unwrap();
    assert_eq!(watch(&term, 6), [Err("unsent")]);
    assert_eq!(term.writes().iter().filter(|w| *w == "\r").count(), 1);
}

#[test]
fn a_normal_end_leaves_nothing_to_watch() {
    for agent in ["agy", "cursor"] {
        let term = QueueTerminal::new(agent, &format!("tq-end-{agent}")).busy_with(&["fix the login page"]);
        assert!(has_waiting(&term.id));
        term.ends();
        assert!(watch(&term, 8).is_empty());
        assert!(!has_waiting(&term.id));
        assert!(term.writes().is_empty());
    }
}

/// A new prompt while the box holds what an interrupt left: that goes first, the prompt after it.
#[test]
fn antigravitys_box_is_emptied_for_a_prompt() {
    let term = QueueTerminal::new("agy", "tq-agy-5").busy_with(&["fix the login page"]);
    term.write_block(&term.id, b"\x03").unwrap();
    assert_eq!(empty_agy_box(&term, &term.id), Ok(true));
    assert_eq!(term.turns(), ["build it", "fix the login page"]);
    // A draft of the user's is deleted, as in every agent's box.
    let term = QueueTerminal::new("agy", "tq-agy-6");
    term.write_block(&term.id, "a draft\n\nof three rows".as_bytes()).unwrap();
    assert_eq!(empty_agy_box(&term, &term.id), Ok(true));
    assert_eq!((term.input().as_str(), term.turns().len()), ("", 0));
}

#[test]
fn antigravitys_queue_is_sent_now_or_taken_back() {
    let term = QueueTerminal::new("agy", "tq-agy-7").busy_with(&["fix the login page", "two\n\nparagraphs"]);
    assert_eq!(agy_edit(&term, &term.id).as_deref(), Ok("fix the login page\ntwo\n\nparagraphs"));
    assert_eq!((term.input().as_str(), term.turns().len()), ("", 1));
    assert_eq!(agy_send_now(&term, &term.id), Err("queue"), "nothing waits");
    term.send("fix the header");
    assert_eq!(agy_send_now(&term, &term.id), Ok(()));
    assert_eq!(term.turns(), ["build it", "fix the header"]);
}

#[test]
fn cursors_follow_ups_go_on_after_an_interrupt() {
    let mut term = QueueTerminal::new("cursor", "tq-cur-1").busy_with(&["fix the login page", "fix the header"]);
    term.empty_rows = 40;
    assert!(watch(&term, 4).is_empty(), "waiting behind the turn");
    term.write_block(&term.id, b"\x03").unwrap();
    assert_eq!(watch(&term, 4), [Ok(())]);
    assert_eq!(term.turns(), ["build it", "fix the login page"]);
    term.ends();
    assert_eq!(term.turns()[2], "fix the header", "Cursor's own doing");
}

#[test]
fn follow_ups_fugue_did_not_type_are_left() {
    let term = QueueTerminal::new("cursor", "tq-cur-2").busy_with(&["fix the login page"]);
    term.inside.lock().queue = vec!["typed in the terminal".into()];
    term.write_block(&term.id, b"\x03").unwrap();
    assert!(watch(&term, 4).is_empty());
    assert_eq!(term.writes(), ["\x03"]);
}

/// The agent gets to the interrupt's key late, as on a busy machine: what is typed before that
/// would be glued to the queue in Antigravity's box, and Cursor would read key and prompt as one
/// text and work on.
#[test]
fn a_prompt_waits_until_the_agent_has_stopped() {
    for (agent, turns) in [
        ("agy", ["build it", "fix the login page", "something else"].as_slice()),
        ("cursor", ["build it", "something else"].as_slice()),
    ] {
        let mut term = QueueTerminal::new(agent, &format!("tq-late-{agent}"));
        term.stalls = Duration::from_millis(500);
        let term = Arc::new(term.busy_with(&["fix the login page"]));
        let started = Instant::now();
        crate::interrupt::interrupt(Arc::clone(&term) as Arc<dyn ServerBridge>, &term.id, b"\x03").unwrap();
        assert!(started.elapsed() < Duration::from_millis(300), "the stop itself waits for nothing");
        let timing = crate::agent_input::SubmitTiming::immediate();
        crate::agent_input::submit_prompt(term.as_ref(), &term.id, "something else", None, true, &timing).unwrap();
        assert!(started.elapsed() >= Duration::from_millis(500), "{agent}");
        assert!(started.elapsed() < STOP_WAIT, "{agent}");
        if agent == "agy" {
            // The queue's turn runs: the prompt waits behind it.
            assert_eq!(term.inside.lock().queue, ["something else"]);
            term.ends();
        }
        assert_eq!(term.turns(), turns, "{agent}");
    }
    // At rest there is nothing to wait for.
    let term = Arc::new(QueueTerminal::new("agy", "tq-late-rest"));
    crate::interrupt::interrupt(Arc::clone(&term) as Arc<dyn ServerBridge>, &term.id, b"\x03").unwrap();
    let started = Instant::now();
    term.send("fix it");
    assert!(started.elapsed() < Duration::from_millis(300), "{:?}", started.elapsed());
}

/// Stopped before its answer: the prompt in the bar would hold the follow-ups up.
#[test]
fn the_prompt_cursor_puts_back_makes_way_for_the_follow_ups() {
    let mut term = QueueTerminal::new("cursor", "tq-cur-3");
    (term.early, term.empty_rows) = (true, 40);
    let term = Arc::new(term.busy_with(&["fix the login page"]));
    crate::interrupt::interrupt(Arc::clone(&term) as Arc<dyn ServerBridge>, &term.id, b"\x03").unwrap();
    assert_eq!(watch(&term, 6), [Ok(())]);
    assert_eq!(term.turns(), ["fix the login page"]);
    // Other text in the bar stays, and what waits with it.
    let mut term = QueueTerminal::new("cursor", "tq-cur-4");
    term.early = true;
    let term = Arc::new(term.busy_with(&["fix the login page"]));
    term.inside.lock().turns = vec!["typed in the terminal".into()];
    crate::interrupt::interrupt(Arc::clone(&term) as Arc<dyn ServerBridge>, &term.id, b"\x03").unwrap();
    assert!(watch(&term, 4).is_empty());
    assert_eq!(term.input(), "typed in the terminal");
}

#[test]
fn cursor_sends_its_first_follow_up_now() {
    let term = QueueTerminal::new("cursor", "tq-cur-5").busy_with(&["fix the login page", "fix the header"]);
    assert_eq!(cursor_send_now(&term, &term.id, "fix the header"), Err("first"));
    assert_eq!(cursor_send_now(&term, &term.id, "fix the login page"), Ok(()));
    assert_eq!(term.turns()[1], "fix the login page");
    term.write_block(&term.id, b"a draft").unwrap();
    assert_eq!(cursor_send_now(&term, &term.id, "fix the header"), Err("input"));
}

#[test]
fn a_command_is_not_watched() {
    let term = QueueTerminal::new("cursor", "tq-cur-6");
    term.send("/model");
    assert!(!has_waiting(&term.id));
}
