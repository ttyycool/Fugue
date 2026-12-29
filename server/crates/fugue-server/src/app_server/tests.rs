use super::rewrite::{attach_argv, attach_line, wants_attach};
use super::rpc::response_for;
use super::supervisor::listening_url;
use super::*;
use crate::agent_launch::shell::{CommandLine, ShellKind, Word};
use fugue_agents::app_server::{PendingRequest, RequestKind};

fn v(words: &[&str]) -> Vec<String> {
    words.iter().map(|s| s.to_string()).collect()
}

const URL: &str = "ws://127.0.0.1:4100";

#[test]
fn the_terminal_ui_is_attached_with_the_users_arguments_after() {
    assert_eq!(
        attach_argv(&v(&["codex", "-m", "gpt-x", "say hi"]), URL, Some("/w")).unwrap(),
        v(&["codex", "--remote", URL, "--remote-auth-token-env", "FUGUE_APP_SERVER_TOKEN", "-C", "/w", "-m", "gpt-x", "say hi"])
    );
    // resume and fork are the terminal UI too; a folder the user named stays.
    assert_eq!(
        attach_argv(&v(&["/opt/bin/traex", "-C", "/x", "resume", "abc"]), URL, Some("/w")).unwrap(),
        v(&["/opt/bin/traex", "--remote", URL, "--remote-auth-token-env", "FUGUE_APP_SERVER_TOKEN", "-C", "/x", "resume", "abc"])
    );
    assert!(attach_argv(&v(&["codex"]), URL, None).is_some());
    // A first prompt after `--` (Fugue Agents' new conversations), even one naming a subcommand,
    // is the terminal UI's: attached, the options before `--`.
    assert_eq!(
        attach_argv(&v(&["codex", "-c", "check_for_update_on_startup=false", "--", "exec "]), URL, Some("/w")).unwrap(),
        v(&["codex", "--remote", URL, "--remote-auth-token-env", "FUGUE_APP_SERVER_TOKEN", "-C", "/w",
            "-c", "check_for_update_on_startup=false", "--", "exec "])
    );
}

#[test]
fn other_invocations_run_as_typed() {
    for args in [
        &["exec", "do it"][..],
        &["login"],
        &["mcp", "list"],
        &["app-server"],
        &["--help"],
        &["-V"],
        &["--remote", "ws://elsewhere:1"],
        &["--remote=ws://elsewhere:1"],
        &["-c", "model=x", "exec", "go"],
    ] {
        assert!(!wants_attach(&v(args)), "{args:?}");
    }
    // A value option's value is not a subcommand; a prompt that only starts like one is a prompt.
    assert!(wants_attach(&v(&["-m", "exec", "hello"])));
    assert!(wants_attach(&v(&["help me"])));
}

#[test]
fn a_launch_line_gets_the_same_words() {
    let mut line = CommandLine {
        env: vec![],
        words: vec![Word::Lit("codex".into()), Word::Lit("--model".into()), Word::IfNeeded("gpt-x".into())],
    };
    assert!(attach_line(&mut line, URL, Some("/my dir")));
    assert_eq!(
        line.render(ShellKind::Posix),
        "codex --remote ws://127.0.0.1:4100 --remote-auth-token-env FUGUE_APP_SERVER_TOKEN -C '/my dir' --model gpt-x"
    );
    // Not twice.
    assert!(!attach_line(&mut line, URL, Some("/my dir")));
}

#[test]
fn providers_from_program_names() {
    assert_eq!(Provider::from_program("/usr/local/bin/codex"), Some(Provider::Codex));
    assert_eq!(Provider::from_program("C:\\tools\\codex.exe"), Some(Provider::Codex));
    assert_eq!(Provider::from_program("codex.cmd"), Some(Provider::Codex));
    assert_eq!(Provider::from_program("traecli"), Some(Provider::Traex));
    assert_eq!(Provider::from_program("claude"), None);
}

#[test]
fn the_app_servers_listening_line_gives_its_url() {
    assert_eq!(listening_url("  listening on: ws://127.0.0.1:55989").as_deref(), Some("ws://127.0.0.1:55989"));
    assert_eq!(listening_url("  readyz: http://127.0.0.1:55989/readyz"), None);
}

fn request(kind: RequestKind, method: &str) -> PendingRequest {
    PendingRequest {
        instance: uuid::Uuid::new_v4(),
        grant_root: None,
        id: serde_json::json!(3),
        method: method.into(),
        kind,
        turn_id: None,
        item_id: None,
        message: String::new(),
        command: None,
        reason: None,
        cwd: None,
        questions: vec![],
        available_decisions: vec![],
        permissions: Some(serde_json::json!({ "network": { "enabled": true } })),
    }
}

#[test]
fn decisions_become_the_responses_each_request_expects() {
    let cmd = request(RequestKind::Command, "item/commandExecution/requestApproval");
    assert_eq!(response_for(&cmd, Some("accept"), None).unwrap(), serde_json::json!({ "decision": "accept" }));
    assert_eq!(response_for(&cmd, Some("accept_for_session"), None).unwrap(), serde_json::json!({ "decision": "acceptForSession" }));
    assert_eq!(response_for(&cmd, Some("decline"), None).unwrap(), serde_json::json!({ "decision": "decline" }));
    assert!(response_for(&cmd, Some("maybe"), None).is_err());
    // A request listing its decisions gets the nearest one it offers.
    let mut offered = request(RequestKind::Command, "item/commandExecution/requestApproval");
    let amendment = serde_json::json!({ "acceptWithExecpolicyAmendment": { "execpolicy_amendment": ["touch", "a"] } });
    offered.available_decisions = vec![serde_json::json!("accept"), amendment.clone(), serde_json::json!("cancel")];
    assert_eq!(response_for(&offered, Some("decline"), None).unwrap(), serde_json::json!({ "decision": "cancel" }));
    assert_eq!(response_for(&offered, Some("accept_for_session"), None).unwrap(), serde_json::json!({ "decision": amendment }));
    assert_eq!(response_for(&offered, Some("accept"), None).unwrap(), serde_json::json!({ "decision": "accept" }));
    let legacy = request(RequestKind::Command, "execCommandApproval");
    assert_eq!(response_for(&legacy, Some("accept"), None).unwrap(), serde_json::json!({ "decision": "approved" }));
    let perms = request(RequestKind::Permissions, "item/permissions/requestApproval");
    assert_eq!(
        response_for(&perms, Some("accept"), None).unwrap(),
        serde_json::json!({ "permissions": { "network": { "enabled": true } }, "scope": "turn" })
    );
    assert_eq!(response_for(&perms, Some("decline"), None).unwrap(), serde_json::json!({ "permissions": {} }));
    let q = request(RequestKind::UserInput, "item/tool/requestUserInput");
    assert_eq!(
        response_for(&q, None, Some(&serde_json::json!({ "color": "Red", "size": ["L"] }))).unwrap(),
        serde_json::json!({ "answers": { "color": { "answers": ["Red"] }, "size": { "answers": ["L"] } } })
    );
}

#[test]
fn tokens_name_their_block_and_cannot_be_forged() {
    let dir = std::env::temp_dir().join(format!("fg-as-unit-{}", uuid::Uuid::new_v4().simple()));
    let state = crate::state::ServerState::new(dir.clone(), None);
    let hub = state.app_server();
    let token = hub.token_for(&TokenSubject::Block("block:A".into()));
    assert_eq!(hub.verify_token(&token), Some(TokenSubject::Block("block:A".into())));
    let forged = token.replace("block:A", "block:B");
    assert_eq!(hub.verify_token(&forged), None);
    assert_eq!(hub.verify_token("fgas1.client.00"), None);
    assert_eq!(hub.verify_token(&hub.token_for(&TokenSubject::Client)), Some(TokenSubject::Client));
    // No runtime here: hosting is off, commands stay as typed.
    assert!(!hub.enabled());
    let _ = std::fs::remove_dir_all(dir);
}

/// The next server in the same runtime directory (a restart that kept the terminals, or one after
/// a crash) knows the tokens in the terminals' environments, and so the block each belongs to;
/// another runtime directory's server does not.
#[test]
fn a_later_server_in_the_same_runtime_dir_knows_the_tokens() {
    let dir = std::env::temp_dir().join(format!("fg-as-tok-{}", uuid::Uuid::new_v4().simple()));
    let token = crate::state::ServerState::new(dir.clone(), None).app_server().token_for(&TokenSubject::Block("block:A".into()));
    let next = crate::state::ServerState::new(dir.clone(), None);
    assert_eq!(next.app_server().verify_token(&token), Some(TokenSubject::Block("block:A".into())));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(dir.join("app-server/token-secret")).unwrap().permissions().mode();
        assert_eq!(mode & 0o077, 0, "the key is private");
    }
    let other_dir = std::env::temp_dir().join(format!("fg-as-tok-{}", uuid::Uuid::new_v4().simple()));
    let other = crate::state::ServerState::new(other_dir.clone(), None);
    assert_eq!(other.app_server().verify_token(&token), None);
    let _ = std::fs::remove_dir_all(dir);
    let _ = std::fs::remove_dir_all(other_dir);
}

/// The proxy port of a server that just stopped is free for the next one at once, although the
/// connections it closed wait out TIME_WAIT on it. (Linux refuses a plain bind there and the next
/// server would move to another port, out of reach of the CLIs left running; macOS allows it.)
#[cfg(unix)]
#[test]
fn the_proxy_port_binds_again_right_after_its_server_closed_connections() {
    use std::io::Read;
    use std::os::fd::AsRawFd;
    // A free port, bound as a saved one (another test may take it between the two binds: retry).
    let first = (0..20)
        .find_map(|_| {
            let port = super::supervisor::bind_loopback(0).ok()?.local_addr().ok()?.port();
            super::supervisor::bind_loopback(port).ok()
        })
        .expect("a saved port to bind");
    let port = first.local_addr().unwrap().port();
    let mut on: libc::c_int = 0;
    let mut len = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(first.as_raw_fd(), libc::SOL_SOCKET, libc::SO_REUSEADDR, (&mut on as *mut libc::c_int).cast(), &mut len)
    };
    assert!(rc == 0 && on != 0, "SO_REUSEADDR is set");
    let client = std::net::TcpStream::connect(("127.0.0.1", port)).unwrap();
    let (accepted, _) = first.accept().unwrap();
    // The server side closes first: TIME_WAIT on the listener's port.
    drop(accepted);
    let mut buf = [0u8; 1];
    let _ = (&client).read(&mut buf);
    drop(client);
    drop(first);
    // (Another test running at the same time may take the port meanwhile: a few tries.)
    let again = (0..20)
        .find_map(|_| super::supervisor::bind_loopback(port).ok().or_else(|| {
            std::thread::sleep(std::time::Duration::from_millis(50));
            None
        }))
        .unwrap_or_else(|| panic!("port {port} again"));
    assert_eq!(again.local_addr().unwrap().port(), port);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn codex_defaults_to_terminal_mode_while_traex_stays_hosted_and_switch_toggles() {
    let dir = std::env::temp_dir().join(format!("fg-as-toggle-{}", uuid::Uuid::new_v4().simple()));
    let state = crate::state::ServerState::new(dir.clone(), None);
    let hub = state.app_server();

    // Default: TRAE stays hosted; Codex runs directly in the terminal shell.
    assert!(hub.enabled());
    assert!(!hub.enabled_for(Provider::Codex));
    assert!(hub.enabled_for(Provider::Traex));
    assert!(hub.url_for(Provider::Codex, None).is_none());
    assert!(hub.url_for(Provider::Traex, None).is_some());
    assert_eq!(hub.status_json()["providers"], serde_json::json!({ "codex": false, "traex": true }));

    // Opting Codex back into hosted app-server via config.
    state
        .update_server_config(&serde_json::json!({ "codex_hosted_app_server": true, "allow_lan": false, "http_port": 0 }))
        .unwrap();
    assert!(hub.enabled_for(Provider::Codex));
    assert!(hub.enabled_for(Provider::Traex));
    assert!(hub.url_for(Provider::Codex, None).is_some());
    assert_eq!(hub.status_json()["providers"], serde_json::json!({ "codex": true, "traex": true }));

    // Turning Codex hosting back off leaves TRAE hosted.
    state
        .update_server_config(&serde_json::json!({ "codex_hosted_app_server": false }))
        .unwrap();
    assert!(!hub.enabled_for(Provider::Codex));
    assert!(hub.enabled_for(Provider::Traex));
    assert!(hub.url_for(Provider::Codex, None).is_none());

    // Turning the master switch off disables both even when codex_hosted_app_server is true.
    state
        .update_server_config(&serde_json::json!({ "codex_app_server": false, "codex_hosted_app_server": true }))
        .unwrap();
    assert!(!hub.enabled());
    assert!(!hub.enabled_for(Provider::Codex));
    assert!(!hub.enabled_for(Provider::Traex));
    assert!(hub.url_for(Provider::Traex, None).is_none());

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn an_argument_names_an_endpoint_only_by_its_whole_url() {
    let url = "ws://127.0.0.1:5000";
    assert!(names_url(url, url));
    assert!(names_url("ws://127.0.0.1:5000/", url));
    assert!(names_url("--remote=ws://127.0.0.1:5000", url));
    assert!(!names_url("ws://127.0.0.1:50001", url));
    assert!(!names_url("--remote=ws://127.0.0.1:50001", url));
    assert!(!names_url("xws://127.0.0.1:5000", url));
}
