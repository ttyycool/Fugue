//! `ControlCLIRunner`: runs a command line and returns the exit status.

use crate::client;
use crate::failure::{as_int, Failure, Result};
use crate::formatter as fmt;
use crate::help::{HELP, SKILL_HELP, TURN_HOOKS_HELP};
use crate::json;
use crate::parser::{self, Automation, GuiDelegation, Invocation, Output, Stdin};
use crate::request::{Request, PANE_ENV, PROTOCOL_VERSION, SOCKET_ENV, STATE_DIR_ENV, TERMINAL_CREATOR};
use crate::state_dir::{self, BundleInfo, Env};
use serde_json::{json, Map, Value};
use std::io::Write;
use std::time::{Duration, Instant};

pub fn out(text: &str) {
    let mut o = std::io::stdout().lock();
    let _ = o.write_all(text.as_bytes());
    let _ = o.flush();
}

/// `print(text)`.
pub fn println_out(text: &str) {
    out(&format!("{text}\n"));
}

/// `fputs(text, stderr)`.
pub fn err(text: &str) {
    let mut e = std::io::stderr().lock();
    let _ = e.write_all(text.as_bytes());
    let _ = e.flush();
}

pub fn stdout_is_terminal() -> bool {
    use std::io::IsTerminal;
    std::io::stdout().is_terminal()
}

/// `ControlCLIFormatter.writeJSON`.
pub fn write_json(value: &Value, pretty: bool) {
    out(&json::line(value, pretty));
}

/// The `--json` error envelope (`formatErrorJSON`).
pub fn error_json(failure: &Failure) -> String {
    let mut merged: Map<String, Value> = failure.details.clone().unwrap_or_default();
    merged.insert("ok".into(), Value::Bool(false));
    merged.insert("protocol".into(), Value::from(PROTOCOL_VERSION));
    merged.insert("error".into(), Value::from(failure.message.clone()));
    json::to_string(&Value::Object(merged), true, json::Style::Encoder)
}

/// Replaces this process with the app's GUI binary for commands only it runs (Lua, agent
/// installers, config checks). Returns only when that is impossible.
pub fn exec_sibling_gui(delegation: &GuiDelegation, bundle: &BundleInfo) -> i32 {
    let (forwarded, label): (Vec<String>, String) = match delegation {
        GuiDelegation::Direct(args) => (args.clone(), args.first().cloned().unwrap_or_else(|| "command".into())),
        GuiDelegation::Control(args) => {
            let mut f = vec!["--control".to_string()];
            f.extend(args.iter().cloned());
            (f, args.first().cloned().unwrap_or_else(|| "command".into()))
        }
    };
    let missing = || {
        err(&format!("fugue: '{label}' requires the Fugue app bundle (adjacent GUI binary was not found)\n"));
        1
    };
    let Some(gui) = &bundle.gui_executable else { return missing() };
    if let Some(me) = state_dir::current_executable() {
        if state_dir::refers_to_same_file(&me, gui) {
            return missing();
        }
    }
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        let error = std::process::Command::new(gui).arg0(gui).args(&forwarded).exec();
        err(&format!("fugue: failed to launch {}: {}\n", gui.display(), strerror_text(&error)));
        1
    }
    #[cfg(not(unix))]
    {
        match std::process::Command::new(gui).args(&forwarded).status() {
            Ok(s) => s.code().unwrap_or(1),
            Err(e) => {
                err(&format!("fugue: failed to launch {}: {e}\n", gui.display()));
                1
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn personal_wait_only_polls_status_and_reports_uncertainty() {
        let req = Request {
            op: "feishu".into(),
            action: Some("user_send".into()),
            args: json!({"action":"send","wait":true,"text":"body"}).as_object().cloned(),
            ..Default::default()
        };
        for status in ["sent", "rejected", "unknown", "expired", "cancelled", "failed"] {
            let mut calls = 0;
            let (out, code) =
                finish_user_send(&req, json!({"ticket_id":"id","status":"pending_confirmation"}), Duration::ZERO, |poll, _| {
                    assert_eq!(poll.args, json!({"action":"status","ticket_id":"id"}).as_object().cloned());
                    calls += 1;
                    Ok(json!({"status":if calls == 1 { "sending" } else { status }}))
                })
                .unwrap();
            assert_eq!(calls, 2);
            assert_eq!(out["status"], status);
            assert_eq!(code == 0, status == "sent");
        }
    }

    #[test]
    fn personal_cancel_succeeds_but_observing_cancellation_fails() {
        for (action, code) in [("cancel", 0), ("status", 1), ("send", 1)] {
            let req = Request {
                op: "feishu".into(),
                action: Some("user_send".into()),
                args: json!({"action":action,"ticket_id":"id"}).as_object().cloned(),
                ..Default::default()
            };
            let reply = json!({"ok":true,"ticket_id":"id","status":"cancelled","reason":"cancelled"});
            let (out, exit) = finish_user_send(&req, reply, Duration::ZERO, |_, _| unreachable!()).unwrap();
            assert_eq!(exit, code);
            assert_eq!(out["ok"], code == 0);
            assert_eq!(out["status"], "cancelled");
        }
    }

    fn personal_wait(seconds: u64) -> Request {
        Request {
            op: "feishu".into(),
            action: Some("user_send".into()),
            args: json!({"action":"status","ticket_id":"id","wait":true,"timeout":seconds}).as_object().cloned(),
            ..Default::default()
        }
    }

    #[test]
    fn personal_wait_checks_once_at_the_deadline_and_accepts_a_final_result() {
        let pending = json!({"ok":true,"ticket_id":"id","status":"pending_confirmation"});
        for status in ["sent", "sending"] {
            let mut calls = 0;
            // Zero budget puts the runner directly at the end of its last sleep.
            let (out, exit) = finish_user_send(&personal_wait(0), pending.clone(), Duration::from_millis(1500), |poll, budget| {
                calls += 1;
                assert_eq!(poll.args, json!({"action":"status","ticket_id":"id"}).as_object().cloned());
                assert_eq!(budget, Duration::from_millis(200));
                Ok(json!({"ok":true,"ticket_id":"id","status":status}))
            }).unwrap();
            assert_eq!(calls, 1);
            assert_eq!(out["ticket_id"], "id");
            if status == "sent" {
                assert_eq!(out["status"], "sent");
                assert_eq!(exit, 0);
            } else {
                assert_eq!(out["reason"], "wait_timeout");
                assert_eq!(exit, 1);
            }
        }
    }

    #[test]
    fn personal_wait_keeps_the_ticket_when_the_last_read_runs_out_of_time() {
        let pending = json!({"ok":true,"ticket_id":"id","status":"sending"});
        let (out, exit) = finish_user_send(&personal_wait(1), pending.clone(), Duration::from_millis(750), |_, left| {
            assert!(left > Duration::ZERO && left <= Duration::from_millis(250));
            std::thread::sleep(left);
            Err(Failure::new(client::REPLY_DEADLINE_ERROR))
        }).unwrap();
        assert_eq!(exit, 1);
        assert_eq!(out, json!({"ok":false,"ticket_id":"id","status":"timeout","reason":"wait_timeout"}));
        let err = finish_user_send(&personal_wait(0), pending, Duration::ZERO, |_, _| Err(Failure::new("Denied"))).unwrap_err();
        assert_eq!(err.message, "Denied");
        let err = finish_user_send(&personal_wait(1), json!({"status":"sending"}), Duration::ZERO, |_, _| unreachable!()).unwrap_err();
        assert_eq!(err.message, "Missing confirmation ID");
    }

    #[test]
    fn send_enter_types_the_text_then_presses_return_on_its_own() {
        let env: Env = [("FUGUE_PANE".to_string(), "block:1".to_string())].into_iter().collect();
        let inv = parser::parse(&["send".into(), "--enter".into(), "hello".into()], &env, &Stdin::real()).unwrap();
        assert!(inv.enter);
        assert_eq!(inv.request.to_value(), json!({"op": "send", "block": "block:1", "text": "hello"}));
        let mut sent = Vec::new();
        let started = Instant::now();
        press_enter_after(&inv.request, |r| {
            sent.push(r.to_value());
            Ok(())
        })
        .unwrap();
        assert!(started.elapsed() >= ENTER_DELAY);
        assert_eq!(sent, vec![json!({"op": "send-key", "block": "block:1", "text": "enter"})]);
        let plain = parser::parse(&["send".into(), "hi".into()], &env, &Stdin::real()).unwrap();
        assert!(!plain.enter);
    }

    fn fake_listing(ids: &[(&str, &str)]) -> Value {
        json!({
            "sessions": ids.iter().map(|(sid, bid)| json!({
                "session_id": sid,
                "windows": [{
                    "window_id": format!("window:{bid}"),
                    "blocks": [{ "block_id": bid }],
                }],
            })).collect::<Vec<_>>()
        })
    }

    #[test]
    fn session_move_calls_server_method_directly_when_supported() {
        let mut calls: Vec<(String, Value)> = Vec::new();
        let listing = fake_listing(&[
            ("session:AAA", "block:1"),
            ("session:BBB", "block:2"),
            ("session:CCC", "block:3"),
        ]);

        // --before goes straight to session.move without listing first.
        let reply = move_session(
            Some("session:CCC"),
            Some("session:AAA"),
            None,
            None,
            None,
            |method, args| {
                calls.push((method.to_string(), Value::Object(args)));
                Ok(json!({ "session_id": "session:CCC", "index": 1 }))
            },
        )
        .unwrap();
        assert_eq!(reply, json!({ "session_id": "session:CCC", "index": 1 }));
        assert_eq!(
            calls,
            vec![(
                "session.move".to_string(),
                json!({ "session_id": "session:CCC", "before_session_id": "session:AAA" }),
            )]
        );

        // --after resolves the next session (case-insensitively) and calls session.move.
        calls.clear();
        let reply = move_session(
            Some("session:aaa"),
            None,
            Some("session:bbb"),
            None,
            None,
            |method, args| {
                calls.push((method.to_string(), Value::Object(args)));
                if method == "session.list" {
                    Ok(listing.clone())
                } else {
                    Ok(json!({ "session_id": "session:AAA", "index": 2 }))
                }
            },
        )
        .unwrap();
        assert_eq!(reply, json!({ "session_id": "session:AAA", "index": 2 }));
        assert_eq!(calls.len(), 2);
        assert_eq!(calls[0].0, "session.list");
        assert_eq!(
            calls[1],
            (
                "session.move".to_string(),
                json!({ "session_id": "session:aaa", "before_session_id": "session:CCC" }),
            )
        );

        // Non-method_not_found errors propagate directly without falling back.
        calls.clear();
        let err = move_session(
            Some("session:MISSING"),
            None,
            None,
            Some(1),
            None,
            |method, args| {
                calls.push((method.to_string(), Value::Object(args)));
                Err(Failure::new("session_not_found: session:MISSING"))
            },
        )
        .unwrap_err();
        assert_eq!(err.message, "session_not_found: session:MISSING");
        assert_eq!(calls.len(), 1);
    }

    #[test]
    fn session_move_falls_back_to_reorder_on_older_servers() {
        let mut order = vec![
            ("session:AAA".to_string(), "block:1".to_string()),
            ("session:BBB".to_string(), "block:2".to_string()),
            ("session:CCC".to_string(), "block:3".to_string()),
        ];

        let run_move = |order: &mut Vec<(String, String)>,
                        session: Option<&str>,
                        before: Option<&str>,
                        after: Option<&str>,
                        index: Option<i64>,
                        pane: Option<&str>|
         -> (Result<Value>, Vec<String>) {
            let mut methods = Vec::new();
            let res = move_session(session, before, after, index, pane, |method, args| {
                methods.push(method.to_string());
                match method {
                    "session.move" => Err(Failure::new("method_not_found: session.move")),
                    "session.list" => {
                        let pairs: Vec<(&str, &str)> = order.iter().map(|(s, b)| (s.as_str(), b.as_str())).collect();
                        Ok(fake_listing(&pairs))
                    }
                    "session.reorder" => {
                        let ids: Vec<String> = args
                            .get("session_ids")
                            .and_then(Value::as_array)
                            .unwrap()
                            .iter()
                            .map(|v| v.as_str().unwrap().to_string())
                            .collect();
                        let mut next = Vec::new();
                        for id in &ids {
                            if let Some(item) = order.iter().find(|(s, _)| s == id) {
                                next.push(item.clone());
                            }
                        }
                        *order = next;
                        Ok(json!({ "session_ids": ids }))
                    }
                    other => panic!("unexpected rpc {other}"),
                }
            });
            (res, methods)
        };
        fn ids_of(order: &[(String, String)]) -> Vec<&str> {
            order.iter().map(|(s, _)| s.as_str()).collect()
        }

        // --before: forward and backward, plus self no-op.
        let (res, methods) = run_move(&mut order, Some("session:AAA"), Some("session:CCC"), None, None, None);
        assert_eq!(res.unwrap(), json!({ "session_id": "session:AAA", "index": 2 }));
        assert_eq!(ids_of(&order), vec!["session:BBB", "session:AAA", "session:CCC"]);
        assert_eq!(methods, vec!["session.move", "session.list", "session.reorder"]);

        let (res, _) = run_move(&mut order, Some("session:CCC"), Some("session:BBB"), None, None, None);
        assert_eq!(res.unwrap(), json!({ "session_id": "session:CCC", "index": 1 }));
        assert_eq!(ids_of(&order), vec!["session:CCC", "session:BBB", "session:AAA"]);

        let (res, methods) = run_move(&mut order, Some("session:CCC"), Some("session:CCC"), None, None, None);
        assert_eq!(res.unwrap(), json!({ "session_id": "session:CCC", "index": 1 }));
        assert_eq!(methods, vec!["session.move", "session.list"], "no-op skips session.reorder");

        // --after: middle, end (reuses the first session.list), and case-insensitive match.
        let (res, methods) = run_move(&mut order, Some("session:ccc"), None, Some("session:bbb"), None, None);
        assert_eq!(res.unwrap(), json!({ "session_id": "session:CCC", "index": 2 }));
        assert_eq!(ids_of(&order), vec!["session:BBB", "session:CCC", "session:AAA"]);
        assert_eq!(methods, vec!["session.list", "session.move", "session.reorder"]);

        let (res, methods) = run_move(&mut order, Some("session:BBB"), None, Some("session:AAA"), None, None);
        assert_eq!(res.unwrap(), json!({ "session_id": "session:BBB", "index": 3 }));
        assert_eq!(ids_of(&order), vec!["session:CCC", "session:AAA", "session:BBB"]);
        assert_eq!(methods, vec!["session.list", "session.move", "session.reorder"]);

        // --index: 1, out-of-range past end clamps to last, and < 1 rejected.
        let (res, _) = run_move(&mut order, Some("session:BBB"), None, None, Some(1), None);
        assert_eq!(res.unwrap(), json!({ "session_id": "session:BBB", "index": 1 }));
        assert_eq!(ids_of(&order), vec!["session:BBB", "session:CCC", "session:AAA"]);

        let (res, _) = run_move(&mut order, Some("session:BBB"), None, None, Some(99), None);
        assert_eq!(res.unwrap(), json!({ "session_id": "session:BBB", "index": 3 }));
        assert_eq!(ids_of(&order), vec!["session:CCC", "session:AAA", "session:BBB"]);

        let (res, _) = run_move(&mut order, Some("session:BBB"), None, None, Some(0), None);
        assert!(res.unwrap_err().message.contains("index counts from one"));

        // Missing target, missing --before, missing --after.
        let (res, _) = run_move(&mut order, Some("session:NOPE"), None, None, Some(1), None);
        assert_eq!(res.unwrap_err().message, "session_not_found: session:NOPE");

        let (res, _) = run_move(&mut order, Some("session:AAA"), Some("session:NOPE"), None, None, None);
        assert_eq!(res.unwrap_err().message, "session_not_found: session:NOPE");

        let (res, _) = run_move(&mut order, Some("session:AAA"), None, Some("session:NOPE"), None, None);
        assert_eq!(res.unwrap_err().message, "No session session:NOPE");

        // Omitting session_id resolves the session from FUGUE_PANE, or errors when ambiguous.
        let (res, _) = run_move(&mut order, None, None, None, Some(1), Some("block:2"));
        assert_eq!(res.unwrap(), json!({ "session_id": "session:BBB", "index": 1 }));
        assert_eq!(ids_of(&order), vec!["session:BBB", "session:CCC", "session:AAA"]);

        let (res, _) = run_move(&mut order, None, None, None, Some(1), None);
        assert_eq!(res.unwrap_err().message, "session_id required");
    }

    #[cfg(unix)]
    #[test]
    fn session_move_cli_fallback_over_unix_socket_stub() {
        use std::io::{BufRead, BufReader};
        use std::os::unix::fs::PermissionsExt;
        use std::os::unix::net::UnixListener;
        use std::sync::{Arc, Mutex};

        let dir = std::env::temp_dir().join(format!("fg-cli-smove-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
        let sock = dir.join("control.sock");
        let listener = UnixListener::bind(&sock).unwrap();
        std::fs::set_permissions(&sock, std::fs::Permissions::from_mode(0o600)).unwrap();

        let state = Arc::new(Mutex::new(vec![
            "session:11111111-1111-4111-8111-111111111111".to_string(),
            "session:22222222-2222-4222-8222-222222222222".to_string(),
            "session:33333333-3333-4333-8333-333333333333".to_string(),
        ]));
        let server_state = Arc::clone(&state);
        let handle = std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                if reader.read_line(&mut line).unwrap_or(0) == 0 {
                    continue;
                }
                let req: Value = serde_json::from_str(&line).unwrap();
                let method = req.get("method").and_then(Value::as_str).unwrap_or("");
                let reply = match method {
                    "session.move" => json!({ "ok": false, "protocol": 1, "error": "method_not_found: session.move" }),
                    "session.list" => {
                        let list = server_state.lock().unwrap();
                        json!({
                            "ok": true,
                            "protocol": 1,
                            "result": {
                                "sessions": list.iter().map(|s| json!({ "session_id": s })).collect::<Vec<_>>()
                            }
                        })
                    }
                    "session.reorder" => {
                        let ids: Vec<String> = req["args"]["session_ids"]
                            .as_array()
                            .unwrap()
                            .iter()
                            .map(|v| v.as_str().unwrap().to_string())
                            .collect();
                        *server_state.lock().unwrap() = ids.clone();
                        json!({ "ok": true, "protocol": 1, "result": { "session_ids": ids } })
                    }
                    "__stop" => break,
                    other => json!({ "ok": false, "protocol": 1, "error": format!("method_not_found: {other}") }),
                };
                let mut s = stream;
                let _ = writeln!(s, "{reply}");
            }
        });

        let env: Env = [("FUGUE_SOCKET".to_string(), sock.to_string_lossy().into_owned())].into_iter().collect();
        let a = |items: &[&str]| items.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let bundle = state_dir::BundleInfo::default();

        // Move S3 before S1.
        assert_eq!(
            run_with(
                a(&["session", "move", "33333333-3333-4333-8333-333333333333", "--before", "11111111-1111-4111-8111-111111111111"]),
                env.clone(),
                &bundle,
            ),
            0
        );
        assert_eq!(
            *state.lock().unwrap(),
            vec![
                "session:33333333-3333-4333-8333-333333333333",
                "session:11111111-1111-4111-8111-111111111111",
                "session:22222222-2222-4222-8222-222222222222",
            ]
        );

        // Move S3 past the end via --index 99.
        assert_eq!(
            run_with(
                a(&["session", "move", "session:33333333-3333-4333-8333-333333333333", "--index", "99"]),
                env.clone(),
                &bundle,
            ),
            0
        );
        assert_eq!(
            *state.lock().unwrap(),
            vec![
                "session:11111111-1111-4111-8111-111111111111",
                "session:22222222-2222-4222-8222-222222222222",
                "session:33333333-3333-4333-8333-333333333333",
            ]
        );

        // Missing session exits non-zero.
        assert_eq!(run_with(a(&["session", "move", "session:missing", "--index", "1"]), env.clone(), &bundle), 1);

        // Stop the stub thread cleanly.
        let _ = client::exchange(&Request::call("__stop", Map::new()), &sock.to_string_lossy());
        let _ = handle.join();
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#[cfg(unix)]
fn strerror_text(error: &std::io::Error) -> String {
    let text = error.to_string();
    // "No such file or directory (os error 2)" → "No such file or directory", as strerror says it.
    match text.rfind(" (os error") {
        Some(i) => text[..i].to_string(),
        None => text,
    }
}

/// The packaged agent guide with the session naming text filled in.
pub fn load_guide(bundle: &BundleInfo, naming: bool) -> Result<String> {
    let missing = || Failure::new("The packaged Fugue agent guide is missing");
    let resources = bundle.resource_bundle.as_ref().ok_or_else(missing)?;
    let path = resources.join("AgentIntegration").join("guide.md");
    let template = std::fs::read_to_string(&path).map_err(|_| missing())?;
    Ok(template.replace("{{SESSION_NAMING_GUIDANCE}}", parser::session_naming_instructions(naming)))
}

pub fn run(raw: Vec<String>, env: Env) -> i32 {
    run_with(raw, env, &state_dir::locate(None))
}

pub fn run_with(raw: Vec<String>, env: Env, bundle: &BundleInfo) -> i32 {
    // `--host NAME`: the command runs on another machine's fugue-server.
    match crate::remote::extract_host_flag(&raw) {
        Ok((Some(host), rest)) => return crate::remote::run(&host, &rest, &env),
        Ok((None, _)) => {}
        Err(e) => {
            err(&format!("fugue: {}\n", e.message));
            return 2;
        }
    }
    if raw.first().map(String::as_str) == Some("remote") {
        return crate::remote::run_remote(&raw[1..], &env);
    }
    // Before reading stdin: `do -` and `--check-config` pass it to the GUI binary intact.
    if let Some(delegation) = parser::gui_delegation_if_needed(&raw) {
        return exec_sibling_gui(&delegation, bundle);
    }
    let own_cli = bundle.bundle.as_ref().map(|b| b.join("Contents/Resources/bin/fugue"));
    let env = state_dir::pinned_environment(&env, bundle.pinned_state_dir.as_deref(), own_cli.as_deref());

    // Before the state directory is resolved or `--help` is looked at (as in the Swift CLI): an
    // agent runs these two on every status line and question, and shows one that fails.
    if let Ok((flag, rest)) = state_dir::extract_flag(&raw) {
        let head: Vec<&str> = rest.iter().take(2).map(String::as_str).collect();
        if head == ["__internal", "statusline"] {
            let dir = flag
                .or_else(|| env.get(STATE_DIR_ENV).cloned())
                .filter(|raw| !raw.is_empty())
                .and_then(|raw| state_dir::resolve(&raw, false).ok());
            return crate::statusline::run(&rest[2..], dir.as_deref(), &env);
        }
        if head == ["__internal", "ask-hook"] {
            return crate::ask_hook::run(&rest[2..], &env);
        }
    }

    let args: Vec<String>;
    match state_dir::extract_flag(&raw) {
        Ok((flag, stripped)) => {
            args = stripped;
            let rawdir = flag.or_else(|| env.get(STATE_DIR_ENV).cloned()).filter(|s| !s.is_empty());
            if let Some(rawdir) = rawdir {
                if let Err(e) = state_dir::resolve(&rawdir, true) {
                    err(&format!("fugue: {}\n", e.message));
                    return 1;
                }
            }
        }
        Err(e) => {
            err(&format!("fugue: {}\n", e.message));
            return 1;
        }
    }
    let first = args.first().map(String::as_str);
    if first == Some("skill") && (args.len() == 1 || args.iter().any(|a| a == "--help")) {
        println_out(SKILL_HELP);
        return 0;
    }
    if first == Some("hooks") && (args.len() == 1 || args.iter().any(|a| a == "--help")) {
        println_out(TURN_HOOKS_HELP);
        return 0;
    }
    if first == Some("hooks") && args.len() > 1 && !["setup", "status", "remove"].contains(&args[1].as_str()) {
        println_out(TURN_HOOKS_HELP);
        return 2;
    }
    if first == Some("open") {
        return crate::open_url::run(&args[1..], &env);
    }
    if first == Some("browser") {
        return crate::browser::run(&args[1..], &env);
    }
    if args.is_empty()
        || args == ["--help"]
        || args == ["help"]
        || args.iter().take_while(|a| *a != "--").any(|a| a == "--help")
    {
        println_out(HELP);
        return 0;
    }

    if let Some(code) = crate::edition::try_run(&args, &env, bundle) {
        return code;
    }

    let head: Vec<&str> = args.iter().take(2).map(String::as_str).collect();
    if head == ["skill", "show"] || head == ["__internal", "skill"] {
        let result = (|| -> Result<String> {
            if args.len() != 2 && args.len() != 3 {
                return Err(Failure::new("Unexpected guide arguments"));
            }
            let naming = if args.len() == 2 {
                false
            } else if args[0] == "skill" {
                match args[2].as_str() {
                    "--session-naming" | "--session-naming=true" => true,
                    "--session-naming=false" => false,
                    _ => return Err(Failure::new("Use --session-naming[=true|false]")),
                }
            } else {
                parser::parse_session_naming_flag(&args[2])?
            };
            load_guide(bundle, naming)
        })();
        return match result {
            Ok(guide) => {
                println_out(&guide);
                0
            }
            Err(e) => {
                err(&format!("fugue: {}\n", e.message));
                1
            }
        };
    }

    if head == ["__internal", "session-start"] {
        return crate::session_start::run(&args, &env);
    }

    let personal = args.iter().any(|a| a == "feishu") && args.iter().any(|a| matches!(a.as_str(), "--as-user" | "user-send"));
    let mut json_output = personal && args.iter().any(|a| a == "--json");
    let result = (|| -> Result<i32> {
        let invocation = parser::parse(&raw, &env, &Stdin::real())?;
        json_output = invocation.json;
        if let Some(automation) = invocation.automation.clone() {
            return run_automation(&invocation, &automation, &raw, &env, bundle);
        }
        if invocation.request.op == "version" {
            let mut value = json!({
                "ok": true,
                "protocol": PROTOCOL_VERSION,
                "version": bundle.version,
                "build": bundle.build,
            });
            if let Some(explicit) = &invocation.socket {
                value = client::exchange(&invocation.request, explicit)?;
            } else if let Ok(found) = client::discover(&env) {
                if let Ok(live) = client::exchange(&invocation.request, &found) {
                    value = live;
                }
            }
            if invocation.json {
                out(&format!("{}\n", json::to_string(&value, true, json::Style::Serialization)));
            } else {
                println_out(&fmt::format_version(&value, &bundle.version, &bundle.build));
            }
            return Ok(0);
        }
        let path = match &invocation.socket {
            Some(s) => s.clone(),
            None => client::discover(&env)?,
        };
        let (target_path, value) = match client::exchange(&invocation.request, &path) {
            Ok(v) => (path.clone(), v),
            Err(failure) if invocation.socket.is_none() => {
                // A terminal fugue-server hosts points FUGUE_SOCKET at the server's control
                // socket, which has no app-only commands: ask the app instead.
                match (client::is_server_only_refusal(&failure), client::discover_app(&path, &env)) {
                    (true, Some(app)) => (app.clone(), client::exchange(&invocation.request, &app)?),
                    _ => return Err(failure),
                }
            }
            Err(failure) => return Err(failure),
        };
        if invocation.enter {
            press_enter_after(&invocation.request, |r| client::exchange(r, &target_path).map(|_| ()))?;
        }
        let value = if !invocation.json && stdout_is_terminal() && invocation.request.action.as_deref() == Some("user_send")
            && value["status"] == "qr_required" {
            interactive_login(&value, &target_path)?
        } else { value };
        let (value, code) = finish_user_send(&invocation.request, value, Duration::from_millis(1500), |req, timeout| {
            poll_user_send(req, &target_path, timeout)
        })?;
        emit(value, &invocation)?;
        Ok(code)
    })();
    match result {
        Ok(code) => code,
        Err(mut failure) => {
            if json_output && personal && failure.details.is_none() {
                failure.details = json!({"status":"error","reason":"request_failed"}).as_object().cloned();
            }
            if json_output {
                out(&format!("{}\n", error_json(&failure)));
            } else {
                err(&format!("fugue: {}\n", failure.message));
            }
            1
        }
    }
}

fn interactive_login(login: &Value, path: &str) -> Result<Value> {
    use qrcode::{render::unicode::Dense1x2, QrCode};
    let id = login["login_id"].as_str().ok_or_else(|| Failure::new("Missing sign-in ID"))?;
    if login["dm_card_sent"] == true {
        println_out("Scan the QR code in your bot DM. Press Ctrl-C to cancel.");
    } else {
        let content = login["qr_content"].as_str().ok_or_else(|| Failure::new("Missing sign-in QR code"))?;
        let qr = QrCode::new(content.as_bytes()).map_err(|_| Failure::new("Invalid sign-in QR code"))?;
        println_out("Scan with your phone. Press Ctrl-C to cancel.");
        println_out(&format!("\x1b[30;47m{}\x1b[0m", qr.render::<Dense1x2>().build()));
    }
    let interval = Duration::from_millis(login["poll_interval_ms"].as_u64().unwrap_or(2000).clamp(250, 10000));
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build()
        .map_err(|_| Failure::new("Unable to wait for sign-in"))?;
    runtime.block_on(async {
        let signal = tokio::signal::ctrl_c();
        tokio::pin!(signal);
        loop {
            let cancel = tokio::select! {
                _ = &mut signal => true,
                _ = tokio::time::sleep(interval) => false,
            };
            let action = if cancel { "auth_cancel" } else { "auth_poll" };
            let req = Request {
                op: "feishu".into(), action: Some("user_send".into()),
                args: json!({"action":action,"login_id":id}).as_object().cloned(),
                ..Default::default()
            };
            let reply = client::exchange(&req, path)?;
            if cancel || !matches!(reply["status"].as_str(), Some("pending" | "scanned")) {
                return Ok(reply);
            }
        }
    })
}

/// The Windows named pipe has no socket read timeout. Bound the read-only poll there too.
fn poll_user_send(request: &Request, path: &str, budget: Duration) -> Result<Value> {
    if !cfg!(windows) {
        return client::exchange_within(request, path, budget);
    }
    let (tx, rx) = std::sync::mpsc::channel();
    let (request, path) = (request.clone(), path.to_owned());
    std::thread::spawn(move || {
        let _ = tx.send(client::exchange_within(&request, &path, budget));
    });
    rx.recv_timeout(budget).map_err(|_| Failure::new(client::REPLY_DEADLINE_ERROR))?
}

/// Poll on fresh connections. A local timeout leaves the ticket available for status or cancellation.
fn finish_user_send(
    request: &Request,
    mut value: Value,
    interval: Duration,
    mut exchange: impl FnMut(&Request, Duration) -> Result<Value>,
) -> Result<(Value, i32)> {
    if request.op != "feishu" || request.action.as_deref() != Some("user_send") {
        return Ok((value, 0));
    }
    let args = request.args.as_ref();
    let is_cancel = args.and_then(|a| a.get("action")).and_then(Value::as_str) == Some("cancel");
    if args.and_then(|a| a.get("wait")).and_then(Value::as_bool) == Some(true) {
        let seconds = args.and_then(|a| a.get("timeout")).and_then(Value::as_u64).unwrap_or(300).min(600);
        let deadline = Instant::now() + Duration::from_secs(seconds);
        let id = value["ticket_id"]
            .as_str()
            .filter(|id| !id.trim().is_empty())
            .ok_or_else(|| Failure::new("Missing confirmation ID"))?
            .to_string();
        let poll = Request {
            op: "feishu".into(),
            action: Some("user_send".into()),
            args: json!({"action":"status","ticket_id":id}).as_object().cloned(),
            ..Default::default()
        };
        let pending = |reply: &Value| matches!(reply["status"].as_str(), Some("pending_confirmation" | "approved" | "sending"));
        while pending(&value) {
            std::thread::sleep(interval.min(deadline.saturating_duration_since(Instant::now())));
            let left = deadline.saturating_duration_since(Instant::now());
            // A short wait or the last partial interval still gets one bounded status read.
            let budget = if left.is_zero() {
                Duration::from_millis(200)
            } else {
                left.min(Duration::from_secs(client::FEISHU_REPLY_SECONDS))
            };
            match exchange(&poll, budget) {
                Ok(reply) => value = reply,
                Err(e) if e.message == client::REPLY_DEADLINE_ERROR && Instant::now() >= deadline => {}
                Err(e) => return Err(e),
            }
            if Instant::now() >= deadline && pending(&value) {
                value["ticket_id"] = id.into();
                value["status"] = "timeout".into();
                value["reason"] = "wait_timeout".into();
                break;
            }
        }
    }
    let failed = matches!(value["status"].as_str(), Some("rejected" | "expired" | "failed" | "unknown" | "timeout"))
        || (value["status"] == "cancelled" && !is_cancel);
    if failed {
        value["ok"] = false.into();
    }
    Ok((value, i32::from(failed)))
}

/// Pause between `send --enter`'s paste-encoded text write and its separate `send-key enter`:
/// both requests are fire-and-forget (aligned with Ghostty's `input text` + `send key "enter"`),
/// and the short gap lets TUIs finish reading the paste frame before Return arrives.
pub const ENTER_DELAY: Duration = Duration::from_millis(150);

/// The `send-key enter` that follows `send --enter`'s text, to the same terminal.
pub fn enter_request(send: &Request) -> Request {
    Request {
        op: "send-key".into(),
        block: send.block.clone(),
        session: send.session.clone(),
        window: send.window.clone(),
        text: Some("enter".into()),
        ..Default::default()
    }
}

pub fn press_enter_after(send: &Request, mut exchange: impl FnMut(&Request) -> Result<()>) -> Result<()> {
    std::thread::sleep(ENTER_DELAY);
    exchange(&enter_request(send))
}

/// Prints a command's reply the way the local command does (shared with `--host`).
pub fn emit(reply: Value, inv: &Invocation) -> Result<()> {
    let mut value = reply;
    if inv.listing != "sessions" {
        if let Some(sessions) = fmt::object_array(&value, "sessions") {
            let windows: Vec<Value> = sessions
                .iter()
                .flat_map(|s| fmt::object_array(s, "windows").unwrap_or_default())
                .cloned()
                .collect();
            let listed: Vec<Value> = if inv.listing == "windows" {
                windows
            } else {
                windows
                    .iter()
                    .flat_map(|w| fmt::object_array(w, "blocks").unwrap_or_default())
                    .cloned()
                    .collect()
            };
            let mut m = Map::new();
            m.insert("ok".into(), Value::Bool(true));
            m.insert("protocol".into(), Value::from(PROTOCOL_VERSION));
            m.insert(inv.listing.clone(), Value::Array(listed));
            value = Value::Object(m);
        }
    }
    let op = inv.request.op.as_str();
    if inv.json {
        out(&format!("{}\n", json::to_string(&value, true, json::Style::Serialization)));
    } else if op == "capture" {
        let text = value.get("text").and_then(Value::as_str).unwrap_or("");
        out(&fmt::format_capture(text, inv.trim));
    } else if op == "actions" && fmt::object_array(&value, "actions").is_some() {
        let actions: Vec<Value> = fmt::object_array(&value, "actions").unwrap_or_default().into_iter().cloned().collect();
        for line in fmt::format_actions(&actions) {
            println_out(&line);
        }
    } else if op == "web" {
        let o = fmt::format_web(&value, inv.request.action.as_deref().unwrap_or("url"));
        if !o.is_empty() {
            println_out(&o);
        }
    } else if op == "feishu" {
        let action = inv.request.action.clone().unwrap_or_default();
        let o = if action.to_lowercase() == "auth" {
            let auth_action = inv
                .request
                .args
                .as_ref()
                .and_then(|a| a.get("auth_action"))
                .and_then(Value::as_str)
                .unwrap_or("status")
                .to_string();
            fmt::format_feishu_auth(&value, &auth_action)
        } else {
            fmt::format_feishu(&value, inv.request.action.as_deref().unwrap_or("status"))
        };
        if !o.is_empty() {
            println_out(&o);
        }
    } else if let Some(records) = fmt::object_array(&value, &inv.listing) {
        let records: Vec<Value> = records.into_iter().cloned().collect();
        for line in fmt::format_listing(&records) {
            println_out(&line);
        }
    } else {
        out(&format!("{}\n", json::to_string(&value, false, json::Style::Serialization)));
    }
    Ok(())
}

fn resolve_path(inv: &Invocation, env: &Env) -> Result<String> {
    match &inv.socket {
        Some(s) => Ok(s.clone()),
        None => client::discover(env),
    }
}

fn call(inv: &Invocation, env: &Env, method: &str, args: Map<String, Value>) -> Result<Value> {
    let path = resolve_path(inv, env)?;
    let reply = client::exchange(&Request::call(method, args), &path)?;
    Ok(reply.get("result").cloned().unwrap_or(Value::Null))
}

fn args_of(pairs: &[(&str, Value)]) -> Map<String, Value> {
    pairs.iter().map(|(k, v)| (k.to_string(), v.clone())).collect()
}

pub fn run_automation(inv: &Invocation, automation: &Automation, raw: &[String], env: &Env, bundle: &BundleInfo) -> Result<i32> {
    match automation {
        Automation::Script(_) | Automation::ConfigCheck(_) => {
            Ok(exec_sibling_gui(&GuiDelegation::Control(raw.to_vec()), bundle))
        }
        Automation::Events { session, all } => {
            let mut request = Request::op("events");
            request.session = session.clone();
            request.scope = Some(if *all { "all" } else if session.is_none() { "server" } else { "session" }.into());
            let (reader, _) = client::open_stream(&request, &resolve_path(inv, env)?)?;
            loop {
                let Ok(Some(line)) = reader.next(None) else { return Ok(0) };
                if inv.json {
                    let mut data = line.clone();
                    data.push(b'\n');
                    let mut o = std::io::stdout().lock();
                    let _ = o.write_all(&data);
                    let _ = o.flush();
                } else if let Ok(event) = serde_json::from_slice::<Value>(&line) {
                    if event.is_object() {
                        let now = chrono::Local::now().format("%H:%M:%S").to_string();
                        println_out(&format!("{now}  {}", fmt::format_event(&event)));
                    }
                }
            }
        }
        Automation::Wait { target, session, duration } => {
            wait(target, session.as_deref(), *duration, inv.json, &resolve_path(inv, env)?)
        }
        Automation::Api { method, args, output } => {
            let result = call(inv, env, method, args.clone())?;
            match output {
                Output::Json => write_json(&result, inv.json || stdout_is_terminal()),
                Output::Quiet => {
                    if inv.json {
                        write_json(&result, true);
                    }
                }
                Output::ConfigReload | Output::Keymap => {
                    let value = if result.is_object() { result.clone() } else { json!({}) };
                    let diagnostics = fmt::object_array(&value, "diagnostics").unwrap_or_default();
                    if inv.json {
                        write_json(&result, true);
                    } else {
                        let lines = if *output == Output::Keymap { fmt::format_keymap(&value) } else { fmt::format_config_reload(&value) };
                        for l in lines {
                            println_out(&l);
                        }
                    }
                    let failed = diagnostics.iter().any(|d| d.get("severity").and_then(Value::as_str) == Some("error"))
                        || value.get("error").is_some_and(Value::is_string);
                    return Ok(if failed { 1 } else { 0 });
                }
            }
            Ok(0)
        }
        Automation::ApiList { quiet } => {
            if inv.json {
                write_json(&crate::catalog::help(), true);
                return Ok(0);
            }
            for l in fmt::format_api_list(*quiet) {
                println_out(&l);
            }
            Ok(0)
        }
        Automation::ApiDescribe(name) => {
            let Some((n, summary, args)) = crate::catalog::method_named(name) else {
                return Err(Failure::new(format!("Unknown method: {name}")));
            };
            if inv.json {
                write_json(&crate::catalog::describe(&n, &summary, &args), true);
                return Ok(0);
            }
            println_out(&fmt::format_api_describe(&n, &summary, &args));
            Ok(0)
        }
        Automation::BlockTypes => {
            if inv.json {
                let methods: Vec<&str> = crate::catalog::BLOCK_METHODS.iter().map(|m| m.name).collect();
                write_json(
                    &json!({"block_types": [{
                        "creator_name": TERMINAL_CREATOR,
                        "flavors": [crate::request::shell_flavor()],
                        "methods": methods,
                    }]}),
                    true,
                );
            } else {
                println_out(&format!("{TERMINAL_CREATOR}  {}", crate::request::shell_flavor()));
            }
            Ok(0)
        }
        Automation::Requests(requests) => {
            for session in &inv.sessions {
                call(inv, env, "session.destroy", args_of(&[("session_id", Value::from(session.clone()))]))?;
            }
            for request in requests {
                client::exchange(request, &resolve_path(inv, env)?)?;
            }
            Ok(0)
        }
        Automation::SessionMove { session, before, after, index } => {
            let inherit_pane = inv.socket.is_none() || inv.socket.as_deref() == env.get(SOCKET_ENV).map(String::as_str);
            let pane = if inherit_pane { env.get(PANE_ENV).map(String::as_str) } else { None };
            let result = move_session(session.as_deref(), before.as_deref(), after.as_deref(), *index, pane, |method, args| {
                call(inv, env, method, args)
            })?;
            if inv.json {
                write_json(&result, true);
            }
            Ok(0)
        }
        Automation::WindowMove { window, session, before, after, index } => {
            let mut args = Map::new();
            if let Some(s) = session {
                args.insert("session_id".into(), Value::from(s.clone()));
            }
            let target = match window {
                Some(w) => w.clone(),
                None => current_window(inv, env, session.as_deref())?,
            };
            args.insert("window_id".into(), Value::from(target.clone()));
            if let Some(b) = before {
                args.insert("before_window_id".into(), Value::from(b.clone()));
            }
            if let Some(i) = index {
                args.insert("index".into(), json::encoder_number(*i as f64));
            }
            if let Some(after) = after {
                let view = call(inv, env, "session.view", args.clone())?;
                let windows: Vec<String> = fmt::object_array(&view, "windows")
                    .unwrap_or_default()
                    .iter()
                    .filter_map(|w| w.get("window_id").and_then(Value::as_str).map(String::from))
                    .collect();
                let Some(position) = windows.iter().position(|w| w == after) else {
                    return Err(Failure::new(format!("No window {after}")));
                };
                if let Some(next) = windows.iter().skip(position + 1).find(|w| **w != target) {
                    args.insert("before_window_id".into(), Value::from(next.clone()));
                }
            }
            let result = call(inv, env, "session.move_window", args)?;
            if inv.json {
                write_json(&result, true);
            }
            Ok(0)
        }
        Automation::WindowInspect { window, session } => {
            let target = match window {
                Some(w) => w.clone(),
                None => current_window(inv, env, session.as_deref())?,
            };
            if inv.focus_window {
                call(inv, env, "session.focus_window", args_of(&[("window_id", Value::from(target))]))?;
                return Ok(0);
            }
            let mut args = args_of(&[("window_id", Value::from(target.clone()))]);
            if let Some(s) = session {
                args.insert("session_id".into(), Value::from(s.clone()));
            }
            let view = call(inv, env, "session.view", args)?;
            let view = if view.is_object() { view } else { json!({}) };
            let windows = fmt::object_array(&view, "windows").unwrap_or_default();
            let Some(found) = windows.iter().find(|w| w.get("window_id").and_then(Value::as_str) == Some(target.as_str())) else {
                return Err(Failure::new(format!("No window {target}")));
            };
            let mut value = (*found).clone();
            if let Some(m) = value.as_object_mut() {
                match view.get("session_id") {
                    Some(sid) => {
                        m.insert("session_id".into(), sid.clone());
                    }
                    None => {
                        m.remove("session_id");
                    }
                }
                let blocks: Vec<Value> = fmt::object_array(&view, "blocks")
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|b| b.get("window_id").and_then(Value::as_str) == Some(target.as_str()))
                    .cloned()
                    .collect();
                m.insert("blocks".into(), Value::Array(blocks));
            }
            write_json(&value, true);
            Ok(0)
        }
    }
}

fn session_id_matches(actual: &str, query: &str) -> bool {
    if actual == query || actual.eq_ignore_ascii_case(query) {
        return true;
    }
    if !query.starts_with("session:") {
        let prefixed = format!("session:{query}");
        return actual == prefixed || actual.eq_ignore_ascii_case(&prefixed);
    }
    false
}

fn find_session_position(sessions: &[String], query: &str) -> Option<usize> {
    sessions
        .iter()
        .position(|s| s == query)
        .or_else(|| sessions.iter().position(|s| session_id_matches(s, query)))
}

fn extract_session_ids(listed: &Value) -> Vec<String> {
    fmt::object_array(listed, "sessions")
        .unwrap_or_default()
        .iter()
        .filter_map(|s| s.get("session_id").and_then(Value::as_str).map(String::from))
        .collect()
}

fn session_for_pane(listed: &Value, pane: &str) -> Option<String> {
    let pane_id = parser::prefixed(pane, "block");
    for s in fmt::object_array(listed, "sessions").unwrap_or_default() {
        let Some(sid) = s.get("session_id").and_then(Value::as_str) else { continue };
        for w in fmt::object_array(s, "windows").unwrap_or_default() {
            for b in fmt::object_array(w, "blocks").unwrap_or_default() {
                if let Some(bid) = b.get("block_id").and_then(Value::as_str) {
                    if bid == pane_id || bid.eq_ignore_ascii_case(&pane_id) {
                        return Some(sid.to_string());
                    }
                }
            }
        }
    }
    None
}

/// Computes the target session order for a `session.reorder` fallback.
/// Returns `(new_order, canonical_session_id, one_based_index, changed)`.
fn plan_session_reorder(
    sessions: &[String],
    target: &str,
    before: Option<&str>,
    after: Option<&str>,
    index: Option<i64>,
) -> Result<(Vec<String>, String, usize, bool)> {
    let Some(from) = find_session_position(sessions, target) else {
        return Err(Failure::new(format!("session_not_found: {target}")));
    };
    let canonical = sessions[from].clone();
    let len = sessions.len();
    let destination = if let Some(b) = before {
        let Some(other) = find_session_position(sessions, b) else {
            return Err(Failure::new(format!("session_not_found: {b}")));
        };
        if other == from {
            from
        } else if other > from {
            other - 1
        } else {
            other
        }
    } else if let Some(a) = after {
        let Some(other) = find_session_position(sessions, a) else {
            return Err(Failure::new(format!("No session {a}")));
        };
        if other == from {
            from
        } else if other > from {
            other
        } else {
            other + 1
        }
    } else if let Some(pos) = index {
        if pos < 1 {
            return Err(Failure::new("bad_request: index counts from one"));
        }
        usize::try_from(pos - 1).unwrap_or(usize::MAX).min(len - 1)
    } else {
        len - 1
    };
    let mut next = sessions.to_vec();
    let changed = destination != from;
    if changed {
        let item = next.remove(from);
        next.insert(destination, item);
    }
    Ok((next, canonical, destination + 1, changed))
}

fn move_session_via_reorder(
    listed: &Value,
    session: Option<&str>,
    before: Option<&str>,
    after: Option<&str>,
    index: Option<i64>,
    pane: Option<&str>,
    mut rpc: impl FnMut(&str, Map<String, Value>) -> Result<Value>,
) -> Result<Value> {
    let sessions = extract_session_ids(listed);
    let target_query = match session {
        Some(s) => s.to_string(),
        None => {
            if let Some(p) = pane {
                session_for_pane(listed, p).ok_or_else(|| Failure::new(format!("not_found: block {p}")))?
            } else if sessions.len() == 1 {
                sessions[0].clone()
            } else if sessions.is_empty() {
                return Err(Failure::new("session_not_found: no live sessions"));
            } else {
                return Err(Failure::new("session_id required"));
            }
        }
    };
    let (new_order, canonical_target, target_index, changed) =
        plan_session_reorder(&sessions, &target_query, before, after, index)?;
    let final_index = if changed {
        let reply = rpc(
            "session.reorder",
            args_of(&[("session_ids", Value::Array(new_order.into_iter().map(Value::String).collect()))]),
        )?;
        reply
            .get("session_ids")
            .and_then(Value::as_array)
            .and_then(|arr| arr.iter().position(|v| v.as_str() == Some(canonical_target.as_str())))
            .map(|i| i + 1)
            .unwrap_or(target_index)
    } else {
        target_index
    };
    Ok(json!({
        "session_id": canonical_target,
        "index": final_index,
    }))
}

/// Calls `session.move` on the app or a fugue-server that serves it, falling back to
/// `session.list` + `session.reorder` on an older fugue-server that only serves `session.reorder`.
fn move_session(
    session: Option<&str>,
    before: Option<&str>,
    after: Option<&str>,
    index: Option<i64>,
    pane: Option<&str>,
    mut rpc: impl FnMut(&str, Map<String, Value>) -> Result<Value>,
) -> Result<Value> {
    let mut args = Map::new();
    if let Some(s) = session {
        args.insert("session_id".into(), Value::from(s));
    } else if let Some(p) = pane {
        args.insert("block_id".into(), Value::from(parser::prefixed(p, "block")));
    }
    if let Some(b) = before {
        args.insert("before_session_id".into(), Value::from(b));
    }
    if let Some(i) = index {
        args.insert("index".into(), json::encoder_number(i as f64));
    }
    let mut cached_list: Option<Value> = None;
    if let Some(after_id) = after {
        let listed = rpc("session.list", Map::new())?;
        let sessions = extract_session_ids(&listed);
        let Some(position) = find_session_position(&sessions, after_id) else {
            return Err(Failure::new(format!("No session {after_id}")));
        };
        let resolved_self = session.map(String::from).or_else(|| pane.and_then(|p| session_for_pane(&listed, p)));
        if let Some(next) = sessions
            .iter()
            .skip(position + 1)
            .find(|s| resolved_self.as_deref().map_or(true, |t| !session_id_matches(s, t)))
        {
            args.insert("before_session_id".into(), Value::from(next.clone()));
        }
        cached_list = Some(listed);
    }
    match rpc("session.move", args) {
        Ok(result) => Ok(result),
        Err(err) if err.message.starts_with("method_not_found") => {
            let listed = match cached_list {
                Some(v) => v,
                None => rpc("session.list", Map::new())?,
            };
            move_session_via_reorder(&listed, session, before, after, index, pane, rpc)
        }
        Err(err) => Err(err),
    }
}

/// The window holding `FUGUE_PANE`, else the session's active window.
fn current_window(inv: &Invocation, env: &Env, session: Option<&str>) -> Result<String> {
    if session.is_none() {
        if let Some(pane) = env.get(PANE_ENV) {
            let block = if pane.starts_with("block:") || !parser::is_uuid(pane) { pane.clone() } else { format!("block:{pane}") };
            let view = call(inv, env, "session.describe_block", args_of(&[("block_id", Value::from(block))]))?;
            if let Some(w) = view.get("window_id").and_then(Value::as_str) {
                return Ok(w.to_string());
            }
        }
    }
    let mut args = Map::new();
    if let Some(s) = session {
        args.insert("session_id".into(), Value::from(s.to_string()));
    }
    let view = call(inv, env, "session.view", args)?;
    view.get("active_window_id")
        .and_then(Value::as_str)
        .map(String::from)
        .ok_or_else(|| Failure::new("The session has no windows"))
}

fn exit_status(code: i64) -> i32 {
    (code % 256) as i32
}

pub fn wait(raw: &str, session: Option<&str>, duration: Option<f64>, json_out: bool, path: &str) -> Result<i32> {
    let mut events = Request::op("events");
    events.scope = Some("all".into());
    let (reader, _) = client::open_stream(&events, path)?;
    let mut list = Request::op("list");
    list.session = session.map(String::from);
    let listing = client::exchange(&list, path)?;
    let sessions = fmt::object_array(&listing, "sessions").unwrap_or_default();
    let bare = raw.split(':').filter(|p| !p.is_empty()).next_back().unwrap_or(raw).to_string();
    let matches = |id: &str| id == raw || id.ends_with(&format!(":{bare}")) || (bare.chars().count() >= 4 && id.ends_with(&bare));
    let emit = |value: &Value| {
        if json_out {
            write_json(value, false);
        }
    };
    #[derive(Clone)]
    enum Kind {
        Block(String),
        Window(String),
        Session(String),
    }
    let label_is = |v: &Value| v.get("label").and_then(Value::as_str).is_some_and(|l| l.to_lowercase() == raw.to_lowercase());
    let mut kind: Option<Kind> = None;
    let mut matched: Vec<String> = Vec::new();
    for record in &sessions {
        if let Some(sid) = record.get("session_id").and_then(Value::as_str) {
            if matches(sid) || label_is(record) {
                kind = Some(Kind::Session(sid.to_string()));
                matched.push(sid.to_string());
            }
        }
        let windows = fmt::object_array(record, "windows").unwrap_or_default();
        for (position, window) in windows.iter().enumerate() {
            if let Some(wid) = window.get("window_id").and_then(Value::as_str) {
                if matches(wid) || label_is(window) || (session.is_some() && raw.parse::<i64>().ok() == Some(position as i64 + 1)) {
                    kind = Some(Kind::Window(wid.to_string()));
                    matched.push(wid.to_string());
                }
            }
            for block in fmt::object_array(window, "blocks").unwrap_or_default() {
                let Some(id) = block.get("block_id").and_then(Value::as_str) else { continue };
                if !matches(id) {
                    continue;
                }
                matched.push(id.to_string());
                if let Some(code) = block.get("exited").and_then(as_int) {
                    emit(&json!({"block_id": id, "exit_code": code}));
                    return Ok(exit_status(code));
                }
                kind = Some(Kind::Block(id.to_string()));
            }
        }
    }
    let (true, Some(kind)) = (matched.len() == 1, kind) else {
        let why = if matched.is_empty() { format!("target \"{raw}\" was not found") } else { format!("target \"{raw}\" is ambiguous") };
        err(&format!("fugue: {why}\n"));
        return Ok(3);
    };
    let deadline = duration.map(|d| Instant::now() + Duration::from_secs_f64(d.min(1e9)));
    loop {
        let remaining = client::remaining(deadline);
        if let Some(r) = remaining {
            if r.is_zero() {
                err(&format!("fugue: timed out waiting for {raw}\n"));
                return Ok(1);
            }
        }
        let Some(line) = reader.next(remaining)? else { continue };
        let Ok(event) = serde_json::from_slice::<Value>(&line) else { continue };
        if !event.is_object() {
            continue;
        }
        let empty = json!({});
        let payload = event.get("payload").filter(|p| p.is_object()).unwrap_or(&empty);
        let inner = payload.get("event").filter(|e| e.is_object());
        let inner_payload = inner.and_then(|i| i.get("payload")).filter(|p| p.is_object()).unwrap_or(&empty);
        let inner_type = inner.and_then(|i| i.get("type")).and_then(Value::as_str);
        let id_is = |k: &str, id: &str| inner_payload.get(k).and_then(Value::as_str) == Some(id);
        match &kind {
            Kind::Block(id) => {
                if inner_type == Some("block_event") && id_is("block_id", id) && inner_payload.get("name").and_then(Value::as_str) == Some("child_exited") {
                    let exit = inner_payload.get("payload").filter(|p| p.is_object()).cloned().unwrap_or(json!({}));
                    emit(&exit);
                    return Ok(exit_status(exit.get("exit_code").and_then(as_int).unwrap_or(1)));
                }
                if inner_type == Some("block_closed") && id_is("block_id", id) {
                    emit(inner_payload);
                    return Ok(1);
                }
            }
            Kind::Window(id) => {
                if inner_type == Some("window_closed") && id_is("window_id", id) {
                    emit(inner_payload);
                    return Ok(0);
                }
            }
            Kind::Session(id) => {
                if event.get("type").and_then(Value::as_str) == Some("session_destroyed")
                    && payload.get("session_id").and_then(Value::as_str) == Some(id.as_str())
                {
                    emit(payload);
                    return Ok(0);
                }
            }
        }
    }
}
