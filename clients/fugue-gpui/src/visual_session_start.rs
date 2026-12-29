//! SessionStart through the packaged command, private pipe, server event and native tab.
use super::*;
use std::io::Write;
use std::os::windows::process::CommandExt;
use std::process::{Command, Stdio};

fn deliver(pipe: &str, block: &str, source: &str, key: &str) -> Option<String> {
    let mut command = Command::new(std::env::var_os("FUGUE_TEST_SERVER").unwrap());
    for (name, _) in std::env::vars_os() {
        if name
            .to_string_lossy()
            .to_ascii_uppercase()
            .starts_with("FUGUE_")
        {
            command.env_remove(name);
        }
    }
    let mut child = command
        .args([
            "ctl",
            "__internal",
            "session-start",
            "--agent",
            "codex",
            "--feature-session-naming=false",
            "#",
            "fugue-managed-session-start-v1",
        ])
        .env("FUGUE_SERVER_SOCKET", pipe)
        .env("FUGUE_BLOCK", block)
        .creation_flags(0x08000000)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let msg = serde_json::json!({"source":source, "threadId":key, "ignored":"local test value"});
    child
        .stdin
        .take()
        .unwrap()
        .write_all(msg.to_string().as_bytes())
        .unwrap();
    let output = child.wait_with_output().unwrap();
    let context = String::from_utf8(output.stdout).unwrap();
    assert!(
        output.status.success() && context.contains(block),
        "hook must resolve its own pane"
    );
    assert!(!context.contains("local test value"));
    context
        .lines()
        .find_map(|l| l.strip_prefix("window_label: "))
        .map(str::to_string)
}

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    let mut server = host_roundtrip::Sandbox::new();
    let client = server.start();
    let snap = serde_json::from_value(client.launch_rpc("session.create", serde_json::json!({
        "label":"Studio", "cwd":server.dir.path(), "command":["cmd.exe", "/d", "/q", "/k", "prompt $G"],
        "cols":110, "rows":32
    })).unwrap()).unwrap();
    let session = SessionModel::from_server_snapshot(&snap, client.clone()).unwrap();
    let block = session.focused_pane().unwrap().block_id.clone().unwrap();
    let window = session
        .active_tab()
        .unwrap()
        .server_window_id
        .clone()
        .unwrap();
    let mut observer = client.subscribe_events();
    let (prefs, local, active, sessions, hwnd) = view
        .update_in(cx, |v, w, cx| {
            forward_events(
                None,
                client.subscribe_events(),
                v.async_tx.clone(),
                Arc::downgrade(&client),
            );
            let previous = (
                v.prefs.clone(),
                v.local_server.replace(client.clone()),
                v.active_session,
                std::mem::replace(&mut v.sessions, vec![session]),
                LightTarget::new(w).hwnd,
            );
            v.active_session = v.sessions[0].id;
            v.prefs.reset_tab_on_clear = false;
            v.prefs.clear_tab_template = crate::session_clear::DEFAULT.into();
            v.prefs.set_tab_style(TabStyle::Left);
            v.prefs.motion = Motion::Off;
            v.focus_handle.focus(w);
            cx.notify();
            previous
        })
        .unwrap();
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    macro_rules! verify_label {
        ($name:expr) => {{
            let mut seen = false;
            for _ in 0..30 {
                wait!(50);
                seen = view
                    .update_in(cx, |v, _, _| {
                        v.active_session()
                            .unwrap()
                            .active_tab()
                            .unwrap()
                            .label
                            .as_deref()
                            == $name
                    })
                    .unwrap();
                if seen {
                    break;
                }
            }
            assert!(
                seen,
                "tab label did not converge to {:?}",
                $name as Option<&str>
            );
        }};
    }
    macro_rules! hook {
        ($reason:literal,$id:literal,$rotated:literal) => {{
            let pipe = server.pipe.clone();
            let bid = block.clone();
            let label = cx.background_executor().spawn(async move { deliver(&pipe, &bid, $reason, $id) }).await;
            let mut found = false;
            for _ in 0..30 {
                wait!(35);
                while let Ok(note) = observer.try_recv() {
                    if let ClientNotification::Event(event) = note {
                        if event.event != "block.agent_session_started" {continue;}
                        assert_eq!(event.block_id.as_ref(), Some(&block));
                        let mut payload = event.payload;
                        if $reason.eq_ignore_ascii_case("clear") || $rotated {
                            let id = payload.as_object_mut().unwrap().remove("reply_id").expect("reply requested");
                            assert!(Uuid::parse_str(id.as_str().unwrap()).is_ok());
                            let reply = client.call_rpc("block.agent_session_label", serde_json::json!({
                                "block_id": block, "reply_id":id, "window_label":"too late"
                            })).unwrap();
                            assert_eq!(reply["handled"], false, "replies must be one-shot");
                        }
                        assert_eq!(payload, serde_json::json!({
                            "agent":"codex", "source":$reason.to_lowercase(), "rotated":$rotated
                        }));
                        found = true;
                    }
                }
                if found {break;}
            }
            assert!(found, "missing normalized hook event for {}", $reason);
            wait!(190);
            let actual = view.update_in(cx, |v,_,_|v.active_session().unwrap().active_tab().unwrap().label.clone()).unwrap();
            assert_eq!(label, actual, "hook output must reflect the visible label after {}", $reason);
        }};
    }
    wait!(900);
    hook!("clear", "first", false);
    verify_label!(None);
    view.update_in(cx, |v, _, _| v.prefs.reset_tab_on_clear = true)
        .unwrap();
    hook!("resume", "resumed", false);
    hook!("compact", "compacted", false);
    hook!("startup", "compacted", false);
    verify_label!(None);
    hook!("CLEAR", "next", false);
    verify_label!(Some("new · Studio · Codex"));
    wait!(260);
    cx.background_executor()
        .spawn(async move { capture(hwnd, "agent-session-clear") })
        .await;
    client
        .call_rpc(
            "window.rename",
            serde_json::json!({"window_id":window, "label":"Review changes"}),
        )
        .unwrap();
    verify_label!(Some("Review changes"));
    view.update_in(cx, |v, _, cx| {
        v.prefs.clear_tab_template = "[{{agent}}] {{group}}".into();
        v.prefs.set_tab_style(TabStyle::Above);
        cx.notify();
    })
    .unwrap();
    hook!("startup", "next", false);
    verify_label!(Some("Review changes"));
    hook!("startup", "rotation", true);
    verify_label!(Some("[Codex] Studio"));
    wait!(260);
    cx.background_executor()
        .spawn(async move { capture(hwnd, "agent-session-rotated") })
        .await;
    view.update_in(cx, |v, _, cx| {
        v.prefs = prefs;
        v.active_session = active;
        v.local_server = local;
        v.sessions = sessions;
        cx.notify();
    })
    .unwrap();
    drop(client);
    server.stop();
    wait!(300);
    eprintln!(
        "CLI SessionStart -> isolated server -> native tab passed: disabled, resume, compact, repeated startup, clear, rename, rotation"
    );
}
