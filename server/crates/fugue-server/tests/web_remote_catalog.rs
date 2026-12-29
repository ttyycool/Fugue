//! Deck mode's model picker on a remote host's thread (`deckCatalog {host}` through `remote_web`):
//! the owner page gets the host's installed agents with their models, read from the host's own
//! `agent.catalog`, as Fugue Agents reads them. Two scratch servers in this process; HOME and PATH
//! point at a temp folder with stub agents (a stub `codex` answers `debug models`), so no real
//! agent CLI runs. This binary changes its own environment, so it is a file of its own.
#![cfg(unix)]

use fugue_feishu::web_terminal::page_id;
use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::server_config::CliOverrides;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

fn stub(dir: &Path, name: &str, body: &str) {
    let p = dir.join(name);
    std::fs::write(&p, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
}

fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

async fn start(dir: &Path, overrides: CliOverrides) -> (Arc<ServerState>, String) {
    let state = ServerState::new(dir.to_path_buf(), None);
    state.init_server_config(overrides).unwrap();
    state.start_http_listener().await.unwrap();
    let base = state.http_base_url().unwrap();
    (state, base)
}

async fn nav_post(base: &str, page: &str, token: &str, body: Value) -> (u16, Value) {
    let resp = reqwest::Client::new()
        .post(format!("{base}/s/{page}/nav"))
        .header("X-Fugue-Token", token)
        .header("Origin", base)
        .json(&body)
        .send()
        .await
        .unwrap();
    let status = resp.status().as_u16();
    (status, resp.json().await.unwrap_or(Value::Null))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_model_picker_of_a_remote_hosts_thread_lists_the_hosts_models() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = PathBuf::from(format!("/tmp/fg-rcat-{short}"));
    let (home, bin) = (root.join("home"), root.join("home/.local/bin"));
    std::fs::create_dir_all(&bin).unwrap();
    stub(&bin, "claude", r#"printf 'FAKE-CLAUDE[%s]\n' "$@""#);
    stub(
        &bin,
        "codex",
        // OpenAI's models are the bundled ones, any other provider's what `debug models` reads.
        r#"case "$*" in
*debug*--bundled*) echo '{"models":[{"slug":"stub-gpt","display_name":"Stub GPT","supported_reasoning_levels":[{"effort":"low"},{"effort":"high"}]}]}';;
*debug*) echo '{"models":[{"slug":"gate-model","display_name":"Gate Model"}]}';;
*) printf 'FAKE-CODEX[%s]\n' "$@";;
esac"#,
    );
    std::env::remove_var("CODEX_HOME");
    std::env::set_var("HOME", &home);
    std::env::set_var("PATH", format!("{}:/usr/bin:/bin", bin.display()));

    let token = format!("remote-secret-{}", uuid::Uuid::new_v4().simple());
    let (remote, remote_base) = start(&root.join("far"), CliOverrides { auth_token: Some(token.clone()), ..Default::default() }).await;
    let (local, base) = start(&root.join("here"), CliOverrides::default()).await;
    let here = rpc(&local, "session.create", json!({ "label": "Here", "command": ["/bin/cat"] }));
    let page = page_id(here["windows"][0]["blocks"][0]["block_id"].as_str().unwrap());
    let added = rpc(&local, "remote_hosts.add", json!({ "name": "devbox", "address": remote_base, "token": token }));
    let host = added["host"]["id"].as_str().unwrap().to_string();
    let gone = rpc(&local, "remote_hosts.add", json!({ "name": "nobody", "address": format!("http://127.0.0.1:{}", free_port()), "token": "nobody-secret" }));
    let url = rpc(&local, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let entry = reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).build().unwrap().get(&url).send().await.unwrap();
    let owner = entry.headers().get("set-cookie").unwrap().to_str().unwrap().split(';').next().unwrap().split_once('=').unwrap().1.to_string();

    // The host's agents, with the models its codex lists (and its efforts).
    let (status, body) = nav_post(&base, &page, &owner, json!({ "action": "deckCatalog", "host": host, "refresh": true })).await;
    assert_eq!(status, 200, "{body}");
    let agents = body["agents"].as_array().unwrap_or_else(|| panic!("no agents: {body}"));
    let codex = agents.iter().find(|a| a["id"] == "codex").unwrap_or_else(|| panic!("no codex: {body}"));
    assert_eq!(codex["models"][0]["id"], "stub-gpt", "{codex}");
    assert_eq!(codex["models"][0]["efforts"], json!(["low", "high"]), "{codex}");
    assert!(agents.iter().any(|a| a["id"] == "claude"), "{body}");
    // The same as this machine's own picker reads it (both run the same stubs here).
    let (status, mine) = nav_post(&base, &page, &owner, json!({ "action": "deckCatalog" })).await;
    assert_eq!(status, 200);
    assert_eq!(mine["agents"], body["agents"]);
    // The config names a gateway now: its models for a new conversation, while the picker of a
    // conversation started on OpenAI keeps OpenAI's, here and on the host.
    std::fs::create_dir_all(home.join(".codex/sessions/2026/12/22")).unwrap();
    std::fs::write(home.join(".codex/config.toml"), "model_provider = \"gate\"\n[model_providers.gate]\nname = \"Gate\"\n").unwrap();
    let thread = "01a27ead-6014-7a5c-8761-ef427c7fc2e3";
    std::fs::write(
        home.join(format!(".codex/sessions/2026/12/22/rollout-2026-12-22T10-00-00-{thread}.jsonl")),
        format!("{}\n", json!({ "type": "session_meta", "payload": { "id": thread, "cwd": "/w", "model_provider": "openai" } })),
    )
    .unwrap();
    let codex_tab = |state: &Arc<ServerState>| {
        let made = rpc(state, "session.create", json!({ "label": "Codex", "command": ["/bin/cat"] }));
        let block = made["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
        rpc(state, "block.write", json!({ "block_id": block, "data": format!("\u{1b}]7501;state=idle:app=codex\u{7}\u{1b}]2;{thread}\u{7}\n") }));
        block
    };
    let (mine, far) = (codex_tab(&local), codex_tab(&remote));
    let first_codex_model = |body: &Value| {
        body["agents"].as_array().and_then(|a| a.iter().find(|a| a["id"] == "codex")).map(|c| c["models"][0]["id"].clone()).unwrap_or(Value::Null)
    };
    for request in [json!({ "action": "deckCatalog" }), json!({ "action": "deckCatalog", "host": host })] {
        let (_, body) = nav_post(&base, &page, &owner, request).await;
        assert_eq!(first_codex_model(&body), "gate-model", "{body}");
    }
    let far_page = format!("{}@{}", page_id(&far), host.to_lowercase());
    for request in [json!({ "action": "deckCatalog", "pane": page_id(&mine) }), json!({ "action": "deckCatalog", "host": host, "pane": far_page })] {
        let mut body = Value::Null;
        // The tab's title and status, and the host's new tab, arrive a moment later.
        for _ in 0..50 {
            body = nav_post(&base, &page, &owner, request.clone()).await.1;
            if first_codex_model(&body) == "stub-gpt" {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        }
        assert_eq!(first_codex_model(&body), "stub-gpt", "{request} {body}");
    }
    // A host nobody answers for: a refusal, not an empty picker.
    let (status, body) = nav_post(&base, &page, &owner, json!({ "action": "deckCatalog", "host": gone["host"]["id"] })).await;
    assert_ne!(status, 200, "{body}");
    assert!(!body.to_string().contains("nobody-secret") && !body.to_string().contains(&token));

    local.shutdown_all();
    remote.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
