//! Isolated server-side history lookup. The two rollouts have the same
//! working directory, with different explicit thread IDs and messages.
use super::*;
use serde_json::json;

fn long_record() -> String {
    format!("Anchor/中文/Ro\u{301}le/{}-Anchor", "component/".repeat(13))
}

pub(super) fn server_pane() -> (host_roundtrip::Sandbox, Arc<TerminalPane>) {
    server_pane_with_history(0)
}

pub(super) fn server_pane_with_history(rounds: usize) -> (host_roundtrip::Sandbox, Arc<TerminalPane>) {
    let mut server = host_roundtrip::Sandbox::new();
    let root = server.dir.path().to_owned();
    let sessions = root.join("sessions");
    std::fs::create_dir_all(&sessions).unwrap();
    let first = Uuid::new_v4();
    for (id, word) in [(first, "Meridian"), (Uuid::new_v4(), "OtherThread")] {
        let mut lines = String::new();
        for (kind, payload) in [
            ("session_meta", json!({"id":id.to_string(),"cwd":root})),
            ("turn_context", json!({"model":"demo"})),
            (
                "event_msg",
                json!({"type":"user_message","message":format!("{}\nAnchor second\nEarlier topic\n---\n===\n___\nCafe\u{301} report\n⠋\n---\nSummary ready\n---\n===\n___\nCheck {word} launch",long_record())}),
            ),
            (
                "event_msg",
                json!({"type":"agent_message","message":format!("{word} tests passed.")}),
            ),
            (
                "event_msg",
                json!({"type":"task_complete","turn_id":"t1","last_agent_message":format!("{word} tests passed.")}),
            ),
        ] {
            lines.push_str(
                &json!({"type":kind,"timestamp":"2026-12-15T10:00:00Z","payload":payload})
                    .to_string(),
            );
            lines.push('\n');
        }
        for n in 0..rounds {
            for payload in [
                json!({"type":"user_message","message":format!("Review change {n}")}),
                json!({"type":"agent_message","message":format!("Checked change {n}")}),
                json!({"type":"task_complete","turn_id":format!("review-{n}"),"last_agent_message":format!("Checked change {n}")}),
            ] {
                lines.push_str(&json!({"type":"event_msg","timestamp":"2026-12-15T10:01:00Z","payload":payload}).to_string());
                lines.push('\n');
            }
        }
        std::fs::write(
            sessions.join(format!("rollout-2026-12-15T10-00-00-{id}.jsonl")),
            lines,
        )
        .unwrap();
    }
    // Launch the visual fixture's console entrypoint as a foreground program.
    let exe = root.join("codex.exe");
    std::fs::copy(std::env::current_exe().unwrap(), &exe).unwrap();
    let client = server.start_isolated(true);
    assert!(client.supports_transcript());
    let session: fugue_protocol::SessionSnapshot = serde_json::from_value(
        client
            .call_rpc(
                "session.create",
                json!({"cwd":root,"cols":110,"rows":28,
            "command":[exe,"--fugue-test-history",first.to_string()]}),
            )
            .unwrap(),
    )
    .unwrap();
    let mut block = session.windows[0].blocks[0].clone();
    for _ in 0..80 {
        if block.title.contains(&first.to_string())
            && crate::program::normalize(&block.program_name) == "codex"
        {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
        block = serde_json::from_value(
            client
                .call_rpc("block.inspect", json!({"block_id":block.block_id}))
                .unwrap(),
        )
        .unwrap();
    }
    assert!(
        block.title.contains(&first.to_string()),
        "missing thread title {:?}, program {:?}, exited {:?}, VT {:?}",
        block.title,
        block.program_name,
        block.exited,
        client
            .capture_vt(&block.block_id)
            .map(|vt| vt.chars().take(400).collect::<String>())
    );
    let pane = TerminalPane::attach_server_block(client, &block).unwrap();
    assert!(
        pane.transcript_target().is_some(),
        "unexpected program {}",
        block.program_name
    );
    (server, pane)
}

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    macro_rules! keys {
        ($seq:expr) => {{
            for k in $seq.split_whitespace() {
                cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(), cx))
                    .unwrap();
            }
            wait!(150);
        }};
    }
    let t = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    t.send(WM_MOUSEMOVE, 510., 413., false);
    macro_rules! shot {
        ($name:literal) => {{
            wait!(200);
            let hwnd = t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("find-agent-", $name)) })
                .await;
        }};
    }
    let (server, pane) = cx
        .background_executor()
        .spawn(async { std::panic::catch_unwind(server_pane) })
        .await
        .unwrap();
    let id = pane.id;
    let (old, active, prefs, original_copy) = view
        .update_in(cx, |v, w, cx| {
            let session =
                SessionModel::local_with_pane("Saved conversation".into(), pane.clone()).unwrap();
            let active = std::mem::replace(&mut v.active_session, session.id);
            let old = std::mem::replace(&mut v.sessions, vec![session]);
            let prefs = v.prefs.clone();
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.language = Language::English;
            v.focus_handle.focus(w);
            cx.notify();
            (old, active, prefs, v.fixture_copy.take())
        })
        .unwrap();
    wait!(470);
    keys!("ctrl-f m e r i d i a n");
    for _ in 0..45 {
        if view
            .update_in(cx, |v, _, _| v.find_bars[&id].search.history.total > 0)
            .unwrap()
        {
            break;
        }
        wait!(110);
    }
    shot!("conversation");
    view.update_in(cx, |v, _, _| {
        let b = &v.find_bars[&id];
        assert_eq!(b.count(), "History 1 of 2");
        let results = &b.search.history;
        assert!(!results.alternate);
        assert_eq!(results.agent.as_deref(), Some("Codex"));
        assert_eq!(&*results.hits[0].text, "Meridian tests passed.");
    })
    .unwrap();
    keys!("ctrl-f a n c h o r");
    shot!("long");
    let bounds = view.update_in(cx, |v, _, _| {
        let bar = &v.find_bars[&id];
        assert_eq!(bar.count(), "History 1 of 2");
        assert_eq!(bar.search.history.hits[1].highlights.len(), 2);
        bar.bounds.get()
    }).unwrap();
    // The selected, shorter row has both context lines. Copy the unselected
    // two-line preview beneath it, preserving even the decomposed accent.
    t.click(f32::from(bounds.right()) - 23., f32::from(bounds.bottom()) + 114.);
    wait!(140);
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.fixture_copy.as_deref(), Some(long_record().as_str()));
        assert_eq!(v.find_bars[&id].count(), "History 1 of 2");
    }).unwrap();
    keys!("enter");
    shot!("long-selected");
    keys!("ctrl-f m e r i d i a n");
    keys!("enter");
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.find_bars[&id].count(), "History 2 of 2");
        v.prefs.dark_mode = true;
        v.prefs.language = Language::SimplifiedChinese;
        cx.notify();
    })
    .unwrap();
    shot!("previous-zh");
    keys!("ctrl-f");
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "CAFÉ", w, cx))
        .unwrap();
    shot!("nearby-zh");
    let b = view
        .update_in(cx, |v, _, _| {
            let b = &v.find_bars[&id];
            assert_eq!(b.count(), "History 1 of 1");
            let hit = &b.search.history.hits[0];
            assert!(hit.before.is_none());
            assert_eq!(hit.after.as_deref(), Some("Summary ready"));
            b.bounds.get()
        })
        .unwrap();
    t.click(f32::from(b.right()) - 23., f32::from(b.bottom()) + 55.);
    shot!("copied-zh");
    view.update_in(cx, |v, _, _| {
        assert_eq!(
            v.fixture_copy.as_deref(),
            Some("Cafe\u{301} report\nSummary ready")
        );
        v.fixture_copy = original_copy;
    })
    .unwrap();
    keys!("ctrl-f o t h e r t h r e a d");
    shot!("isolated");
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.find_bars[&id].count(), "No matches")
    })
    .unwrap();
    keys!("ctrl-f m e r i d i a n");
    wait!(230);
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.find_bars[&id].count(), "History 1 of 2")
    })
    .unwrap();
    pane.write_input(b"live\r");
    for _ in 0..35 {
        if view
            .update_in(cx, |v, _, _| v.find_bars[&id].search.total() > 0)
            .unwrap()
        {
            break;
        }
        wait!(100);
    }
    shot!("live");
    view.update_in(cx, |v, _, _| {
        let b = &v.find_bars[&id];
        assert_eq!(b.search.total(), 1);
        assert_eq!(b.search.history.total, 0);
    })
    .unwrap();
    keys!("escape");
    view.update_in(cx, |v, w, cx| {
        assert!(v.find_bars.is_empty());
        v.sessions = old;
        v.active_session = active;
        v.prefs = prefs;
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    pane.write_input(b"done\r");
    wait!(155);
    drop(pane);
    drop(server);
    eprintln!("Isolated server transcript, source, same-directory isolation, Chinese and live VT precedence passed");
}
