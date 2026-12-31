//! Local pipe integration uses the disposable WebSocket fixture daemon.
//! Relay commands are replaced by the visual-test echo in relay_ui.
use super::*;
use std::path::Path;

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    main: LightTarget,
    local: &Arc<FugueClient>,
    host: &RemoteHostRecord,
    base: &Path,
    dest: &Path,
) {
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    macro_rules! shot {
        ($name:literal) => {{
            let hwnd = main.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    macro_rules! inspect {
        ($f:expr) => {
            view.update_in(cx, |v, _, _| ($f)(v)).unwrap()
        };
    }
    macro_rules! until {
        ($label:literal, $f:expr) => {{
            let mut ok = false;
            for _ in 0..110 {
                if inspect!($f) {
                    ok = true;
                    break;
                }
                wait!(70);
            }
            if !ok {
                inspect!(|v: &FugueWorkspace| {
                    for s in &v.sessions {
                        if s.name != "Launch review" { continue; }
                        for p in s.panes.values() {
                            eprintln!("Relay diagnostics tabs={} writable={} epoch={} prompt={} command={} result={} toast={}",
                                s.tabs.len(), p.accepts_input(), p.input_epoch(), p.has_prompt_text(),
                                p.search("fixture-").total(), p.search("fixture-42").total(), v.status_toast.is_some());
                        }
                    }
                });
            }
            assert!(ok, $label);
        }};
    }
    let keys = |cx: &mut gpui::AsyncWindowContext, strokes: &str| {
        for stroke in strokes.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(stroke).unwrap(), cx))
                .unwrap();
        }
    };
    assert!(local.supports_submit_prompt());
    let created = local
        .create_session(Some("Build"), base.to_str(), 100, 30)
        .unwrap();
    local
        .new_window(&created.session_id, dest.to_str(), 100, 30)
        .unwrap();
    let state = local.fetch_state().unwrap();
    let snapshot = state
        .sessions
        .iter()
        .find(|s| s.session_id == created.session_id)
        .unwrap();
    let seed = SessionModel::from_server_snapshot(snapshot, local.clone()).unwrap();
    let seed_id = seed.id;
    let first = seed.tabs[0].focused_pane;
    let seed_first = seed.panes[&first].clone();
    assert_eq!(seed.selected_tab, seed.tabs[1].id);
    let (old, count) = view
        .update_in(cx, |v, w, cx| {
            let initial = (v.active_session, v.sessions.len());
            v.sessions.push(seed);
            v.active_session = seed_id;
            v.session_launches.hold = true;
            v.focus_handle.focus(w);
            cx.notify();
            initial
        })
        .unwrap();
    wait!(850);
    keys(cx, "ctrl-shift-n ctrl-tab 6 7 8 9 - 1 2 3 4 enter");
    until!(
        "input while a session creation is pending",
        |_: &FugueWorkspace| seed_first.search("5555").total() > 0
    );
    let mut extra = None;
    for _ in 0..80 {
        let state = local.fetch_state().unwrap();
        if let Some(s) = state
            .sessions
            .into_iter()
            .find(|s| s.session_id != created.session_id)
        {
            extra = Some(s);
            break;
        }
        wait!(70);
    }
    let extra = extra.expect("server session not created");
    assert_eq!(Path::new(&extra.cwd), dest);
    assert_eq!(Path::new(&extra.windows[0].blocks[0].cwd), dest);
    // Another observer can attach the very same session before our reply.
    let existing = SessionModel::from_server_snapshot(&extra, local.clone()).unwrap();
    let existing_pane = existing.focused_pane().unwrap();
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.sessions.len(), count + 1);
        v.sessions.push(existing);
        v.session_launches.hold = false;
        cx.notify();
    })
    .unwrap();
    wait!(400);
    inspect!(|v: &FugueWorkspace| {
        assert_eq!(v.sessions.len(), count + 2);
        assert_eq!(v.active_session, seed_id);
        assert_eq!(v.focused_pane().unwrap().id, first);
        assert!(Arc::ptr_eq(
            &v.sessions.last().unwrap().focused_pane().unwrap(),
            &existing_pane
        ));
    });
    shot!("session-late-reply");
    keys(cx, "ctrl-shift-n ctrl-shift-n");
    until!("two consecutive sessions", |v: &FugueWorkspace| v
        .sessions
        .len()
        == count + 4);
    let state = local.fetch_state().unwrap();
    inspect!(|v: &FugueWorkspace| {
        assert_eq!(v.active_session, v.sessions.last().unwrap().id);
        assert!(v.sessions[count..]
            .iter()
            .map(|s| s.server_session_id.as_ref().unwrap())
            .eq(state.sessions.iter().map(|s| &s.session_id)));
        assert_eq!(Path::new(&v.active_session().unwrap().cwd), base);
    });
    keys(cx, "ctrl-k");
    wait!(260);
    view.update_in(cx, |v, _, cx| {
        assert!(matches!(v.overlay, ActiveOverlay::SessionSwitcher { .. }));
        v.insert_committed_text("Launch review");
        cx.notify();
    })
    .unwrap();
    wait!(300);
    shot!("session-create-review");
    keys(cx, "enter");
    until!("named local session", |v: &FugueWorkspace| v
        .active_session()
        .unwrap()
        .name
        == "Launch review");
    wait!(900);
    let (relay_id, source, session) = inspect!(|v: &FugueWorkspace| {
        let s = v.active_session().unwrap();
        assert_eq!(Path::new(&s.cwd), base);
        (
            s.id,
            s.focused_pane().unwrap(),
            s.server_session_id.clone().unwrap(),
        )
    });
    // The action must be dispatched through the palette so the normal
    // source and destination validation is exercised too.
    let (release, hold) = tokio::sync::oneshot::channel();
    view.update_in(cx, |v, _, _| v.tab_launches.hold = Some(hold))
        .unwrap();
    keys(cx, "ctrl-alt-r t r a e down");
    wait!(340);
    shot!("session-relay-choice");
    keys(cx, "enter");
    until!("relay queued", |v: &FugueWorkspace| v
        .tab_launches
        .hold
        .is_none());
    view.update_in(cx, |v, _, cx| {
        v.active_session = seed_id;
        cx.notify();
    })
    .unwrap();
    release.send(()).unwrap();
    until!("relay went to its requested tab", |v: &FugueWorkspace| {
        v.sessions
            .iter()
            .find(|s| s.id == relay_id)
            .is_some_and(|s| {
                s.tabs.len() == 2
                    && s.panes[&s.tabs[1].focused_pane]
                        .search("fixture-42 traex")
                        .total()
                        > 0
            })
    });
    until!("relay recorded on confirmation", |_: &FugueWorkspace| {
        !local.relay_partners(&session, source.id).is_empty()
    });
    let relayed = view
        .update_in(cx, |v, _, cx| {
            assert_eq!(v.active_session, seed_id);
            assert_eq!(v.focused_pane().unwrap().id, first);
            assert_eq!(seed_first.search("fixture-42").total(), 0);
            assert_eq!(source.search("fixture-42").total(), 0);
            v.active_session = relay_id;
            let s = v.active_session().unwrap();
            assert_eq!(s.focused_pane().unwrap().id, source.id);
            let target = s.panes[&s.tabs[1].focused_pane].clone();
            assert!(s.tabs[1].label.as_ref().unwrap().contains("TRAE"));
            assert_eq!(v.relay_partner(source.id).unwrap().id, target.id);
            cx.notify();
            target
        })
        .unwrap();
    keys(cx, "ctrl-tab");
    wait!(600);
    shot!("session-relay-target");
    keys(cx, "ctrl-tab ctrl-alt-r t r a e enter");
    until!("relay to a new split", |v: &FugueWorkspace| {
        v.active_session().unwrap().tabs[0].pane_ids().len() == 2
            && v.focused_pane().unwrap().search("fixture-42 traex").total() > 0
    });
    until!("split relay recorded", |_: &FugueWorkspace| local
        .relay_partners(&session, source.id)
        .len()
        == 2);
    let split = inspect!(|v: &FugueWorkspace| v.focused_pane().unwrap());
    assert_ne!(split.id, relayed.id);
    wait!(650);
    shot!("session-relay-split");
    let notes = local
        .call_rpc("relay.list", serde_json::json!({"session_id":session}))
        .unwrap();
    let records = notes["relays"].as_array().unwrap();
    assert_eq!(records.len(), 2);
    for (expected, kind) in [(&relayed, "newTab"), (&split, "splitRight")] {
        let record = records.iter().find(|r| r["disposition"] == kind).unwrap();
        assert_eq!(
            record["sourceBlockId"],
            source.block_id.as_ref().unwrap().as_str()
        );
        assert_eq!(
            record["targetBlockId"],
            expected.block_id.as_ref().unwrap().as_str()
        );
        assert_eq!(record["targetHarness"], "traex");
        assert!(base.join(record["packetPath"].as_str().unwrap()).is_file());
    }
    view.update_in(cx, |v, _, cx| {
        v.active_session = old;
        for mut s in v.sessions.drain(count..) {
            s.detach_all();
        }
        cx.notify();
    })
    .unwrap();
    // Reattach from an independent WebSocket client. The relationship
    // must survive the lifetime of the window that sent the handoff.
    let (peer, _events) = FugueClient::connect_remote(host).unwrap();
    let info = peer.fetch_info().unwrap();
    let snapshot = peer
        .fetch_state()
        .unwrap()
        .sessions
        .into_iter()
        .find(|s| s.session_id == session)
        .unwrap();
    assert!(peer.supports_relay_prepare());
    let attached = SessionModel::from_server_snapshot(&snapshot, peer.clone()).unwrap();
    assert!(attached.panes[&relayed.id]
        .label
        .lock()
        .unwrap()
        .as_deref()
        .unwrap()
        .contains("TRAE"));
    assert!(attached.tabs[1].label.as_deref().unwrap().contains("TRAE"));
    view.update_in(cx, |v, _, cx| {
        v.remote_hosts.push(RemoteHostRuntime {
            record: host.clone(),
            status: RemoteHostStatus::Connected(info),
            client: Some(peer.clone()),
        });
        v.active_session = attached.id;
        v.sessions.push(attached);
        cx.notify();
    })
    .unwrap();
    until!("reattach loads the latest partner", |v: &FugueWorkspace| v
        .relay_partner(source.id)
        .is_some_and(|p| p.id == split.id));
    assert_eq!(peer.relay_partners(&session, source.id).len(), 2);
    local
        .call_rpc(
            "relay.note",
            serde_json::json!({
                "sourceBlockId":source.block_id,"targetBlockId":relayed.block_id,
                "targetHarness":"traex","sourceAgentLabel":"Shell","role":"continueTask",
                "disposition":"siblingPane"
            }),
        )
        .unwrap();
    until!("live relay.noted updates the peer", |v: &FugueWorkspace| v
        .relay_partner(source.id)
        .is_some_and(|p| p.id == relayed.id));
    assert_eq!(peer.relay_partners(&session, source.id).len(), 3);
    assert_eq!(local.relay_partners(&session, source.id).len(), 3);
    // A stale cwd from a remote picker must not redirect the write. The
    // daemon derives the real path from the live PTY, never the request.
    let mismatch = peer.call_rpc(
        "relay.prepare",
        serde_json::json!({
            "block_id":source.block_id,"cwd":dest.to_str().unwrap(),"targets":[
                {"target":"codex","disposition":"newTab"}],"role":"continueTask"
        }),
    );
    assert!(mismatch.is_err());
    assert!(!dest.join(".fugue/relay/latest.md").exists());
    let previous_role = view
        .update_in(cx, |v, w, cx| {
            let prev = v.prefs.relay_role;
            v.prefs.relay_role = crate::relay::Role::DebugFailure;
            let s = v.active_session_mut().unwrap();
            s.selected_tab = s.tabs[1].id;
            v.return_findings(relayed.id, source.id, w, cx);
            prev
        })
        .unwrap();
    until!(
        "return across tabs used the original remote pane",
        |v: &FugueWorkspace| v
            .focused_pane()
            .is_some_and(|p| p.id == source.id && p.search("fixture-42 codex").total() == 1)
            && local.relay_partners(&session, source.id).len() == 4
    );
    let records = local
        .call_rpc("relay.list", serde_json::json!({"session_id":session}))
        .unwrap();
    let feedback = &records["relays"][0];
    assert_eq!(
        feedback["sourceBlockId"],
        relayed.block_id.as_deref().unwrap()
    );
    assert_eq!(
        feedback["targetBlockId"],
        source.block_id.as_deref().unwrap()
    );
    assert_eq!(feedback["role"], "continueTask");
    assert!(feedback["customInstruction"]
        .as_str()
        .unwrap()
        .starts_with("Apply the review findings"));
    let archive = base.join(feedback["packetPath"].as_str().unwrap());
    let returned = std::fs::read_to_string(archive).unwrap();
    assert!(returned.contains("Apply the review findings"));
    assert_eq!(
        returned,
        std::fs::read_to_string(base.join(".fugue/relay/latest.md")).unwrap()
    );
    wait!(320);
    shot!("remote-return");
    // One sibling precedes the filtered split and new tab rows.
    keys(cx, "ctrl-alt-r t r a e down down");
    wait!(320);
    shot!("remote-palette");
    keys(cx, "enter");
    until!(
        "remote relay created a new tab in this session",
        |v: &FugueWorkspace| v
            .active_session()
            .is_some_and(|s| s.tabs.len() == 3 && s.selected_tab == s.tabs[2].id)
            && v.focused_pane()
                .is_some_and(|p| p.search("fixture-42 traex").total() == 1)
            && local.relay_partners(&session, source.id).len() == 5
    );
    let records = peer
        .call_rpc("relay.list", serde_json::json!({"session_id":session}))
        .unwrap();
    let newest = &records["relays"][0];
    assert_eq!(newest["role"], "debugFailure");
    assert_eq!(newest["disposition"], "newTab");
    assert_ne!(newest["packetPath"], feedback["packetPath"]);
    assert!(base.join(newest["packetPath"].as_str().unwrap()).is_file());
    wait!(300);
    shot!("remote-tab");
    view.update_in(cx, |v, _, _| v.prefs.relay_role = previous_role)
        .unwrap();
    eprintln!("Host-side handoff rejected a stale folder, persisted labels, returned across tabs with Continue, and used the chosen role for the next remote tab.");
    // New Session is scoped to the current host. Changing tabs while
    // the reply is pending should leave focus on the newly selected tab.
    view.update_in(cx, |v, _, _| v.session_launches.hold = true)
        .unwrap();
    keys(cx, "ctrl-shift-n ctrl-tab");
    let selected = inspect!(|v: &FugueWorkspace| v.focused_pane().unwrap().id);
    wait!(450);
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.sessions.len(), count + 1);
        v.session_launches.hold = false;
        cx.notify();
    })
    .unwrap();
    until!("remote create added a session", |v: &FugueWorkspace| v
        .sessions
        .len()
        == count + 2);
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.focused_pane().unwrap().id, selected);
        assert_eq!(v.active_session, relay_id);
        assert_eq!(v.sessions.last().unwrap().remote_host_id, Some(host.id));
        v.active_session = old;
        for mut s in v.sessions.drain(count..) {
            s.detach_all();
        }
        v.remote_hosts.retain(|h| h.record.id != host.id);
        cx.notify();
    })
    .unwrap();
    peer.disconnect();
    for s in local.fetch_state().unwrap().sessions {
        local.destroy_session(&s.session_id);
    }
    eprintln!("Independent WebSocket attach loaded relay.list, live relay.noted updated the partner, local echoes did not duplicate, and remote New Session kept the new tab selected.");
    eprintln!("Pipe sessions inherited the focused directory, preserved typing, deduplicated an early attach and followed repeated creation. Relay tab and split reached only the intended PTYs and relay.list matched both records.");
}
