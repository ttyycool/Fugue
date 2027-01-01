//! The saved remote hosts in the Web Shell (`remote_web`, `fugue_web::web_terminal::remote`):
//! two scratch servers, a local one whose owner page lists, opens, types into and acts on the
//! other's terminals through it; tokens never reach a page; Feishu links never reach a host;
//! unreachable, refused, slow and SSH hosts show as the app shows them (SSH hosts that answer:
//! `web_remote_ssh.rs`).
#![cfg(unix)]

use base64::{engine::general_purpose::STANDARD, Engine as _};
use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::server_config::CliOverrides;
use fugue_server::ServerState;
use fugue_web::web_terminal::page_id;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message;

fn call(state: &Arc<ServerState>, method: &str, params: Value) -> Result<Value, String> {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    if resp.ok {
        Ok(resp.result.unwrap())
    } else {
        Err(resp.error.unwrap_or_default())
    }
}

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    call(state, method, params).unwrap_or_else(|e| panic!("{method} failed: {e}"))
}

fn temp_dir() -> PathBuf {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let dir = PathBuf::from(format!("/tmp/fg-webremote-{short_id}"));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

async fn start(dir: &PathBuf, overrides: CliOverrides) -> (Arc<ServerState>, String) {
    let state = ServerState::new(dir.clone(), None);
    state.init_server_config(overrides).unwrap();
    state.start_http_listener().await.unwrap();
    let base = state.http_base_url().unwrap();
    (state, base)
}

fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

fn http() -> reqwest::Client {
    reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).build().unwrap()
}

fn cookie_value(set_cookie: &str) -> String {
    set_cookie.split(';').next().and_then(|kv| kv.split_once('=')).map(|(_, v)| v.to_string()).unwrap_or_default()
}

type Ws = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn open_ws(base: &str, page: &str, query: &str) -> Result<Ws, String> {
    let url = format!("{}/s/{page}/{query}", base.replacen("http://", "ws://", 1));
    let mut req = url.into_client_request().unwrap();
    req.headers_mut().insert("Origin", base.parse().unwrap());
    tokio_tungstenite::connect_async(req).await.map(|(ws, _)| ws).map_err(|e| e.to_string())
}

async fn read_until_output(ws: &mut Ws, needle: &str) -> Vec<String> {
    let mut texts = Vec::new();
    let mut output = Vec::new();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        let msg = tokio::time::timeout_at(deadline, ws.next())
            .await
            .unwrap_or_else(|_| panic!("no output with {needle}; got {:?}", String::from_utf8_lossy(&output)))
            .unwrap()
            .unwrap();
        match msg {
            Message::Text(t) => texts.push(t.to_string()),
            Message::Binary(b) => {
                output.extend_from_slice(&b);
                if String::from_utf8_lossy(&output).contains(needle) {
                    return texts;
                }
            }
            _ => {}
        }
    }
}

async fn wait_close_code(ws: &mut Ws) -> Option<u16> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        match tokio::time::timeout_at(deadline, ws.next()).await.ok()?? {
            Ok(Message::Close(frame)) => return frame.map(|f| u16::from(f.code)),
            Ok(_) => continue,
            Err(_) => return None,
        }
    }
}

fn first_block(session: &Value) -> String {
    session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string()
}

/// Every page response body, kept to check that no token is ever in one.
#[derive(Default)]
struct Seen(parking_lot::Mutex<String>);

impl Seen {
    fn note(&self, text: &str) {
        self.0.lock().push_str(text);
    }
    fn assert_lacks(&self, secret: &str) {
        assert!(!secret.is_empty());
        assert!(!self.0.lock().contains(secret), "a page response carried a token");
    }
}

async fn nav_get(seen: &Seen, base: &str, page: &str, token: &str) -> (u16, Value) {
    let resp = http().get(format!("{base}/s/{page}/nav")).header("X-Fugue-Token", token).send().await.unwrap();
    let status = resp.status().as_u16();
    let text = resp.text().await.unwrap();
    seen.note(&text);
    (status, serde_json::from_str::<Value>(&text).map(|v| v["tree"].clone()).unwrap_or(Value::Null))
}

async fn nav_post(seen: &Seen, base: &str, page: &str, token: &str, body: Value) -> (u16, Value) {
    let resp = http()
        .post(format!("{base}/s/{page}/nav"))
        .header("X-Fugue-Token", token)
        .header("Origin", base)
        .json(&body)
        .send()
        .await
        .unwrap();
    let status = resp.status().as_u16();
    let text = resp.text().await.unwrap();
    seen.note(&text);
    (status, serde_json::from_str(&text).unwrap_or(Value::Null))
}

fn host_named<'a>(tree: &'a Value, name: &str) -> &'a Value {
    tree["hosts"].as_array().unwrap().iter().find(|h| h["name"] == name).unwrap_or_else(|| panic!("no host {name}: {tree}"))
}

/// Reads the tree until `done` holds (links connect in the background).
async fn tree_until(seen: &Seen, base: &str, page: &str, token: &str, done: impl Fn(&Value) -> bool) -> Value {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
    loop {
        let (_, tree) = nav_get(seen, base, page, token).await;
        if done(&tree) {
            return tree;
        }
        assert!(tokio::time::Instant::now() < deadline, "the tree never got there: {tree}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

fn remote_sessions(tree: &Value) -> Vec<Value> {
    tree["sessions"].as_array().unwrap().iter().filter(|s| s.get("host").is_some()).cloned().collect()
}

async fn remote_until(state: &Arc<ServerState>, done: impl Fn(&Value) -> bool) -> Value {
    for _ in 0..200 {
        let list = rpc(state, "session.list", json!({}));
        if done(&list) {
            return list;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    panic!("the remote host never got there: {}", rpc(state, "session.list", json!({})));
}

struct Pair {
    local: Arc<ServerState>,
    base: String,
    remote: Arc<ServerState>,
    remote_token: String,
    dirs: Vec<PathBuf>,
    host_a: String,
    owner: String,
    local_page: String,
}

/// Points every test's ssh at a scratch config (debug builds take `FUGUE_SSH_CONFIG`): any host is
/// 127.0.0.1 on a port nobody serves, with no key and no agent, so nothing reaches a real host or
/// uses this user's ssh setup.
fn scratch_ssh_config() {
    static ONCE: std::sync::OnceLock<()> = std::sync::OnceLock::new();
    ONCE.get_or_init(|| {
        let dir = temp_dir();
        let config = dir.join("ssh_config");
        std::fs::write(
            &config,
            format!(
                "Host *\n  HostName 127.0.0.1\n  Port {}\n  IdentityFile /dev/null\n  IdentitiesOnly yes\n  IdentityAgent none\n  UserKnownHostsFile /dev/null\n  GlobalKnownHostsFile /dev/null\n",
                free_port()
            ),
        )
        .unwrap();
        std::env::set_var(fugue_server::remote_ssh::CONFIG_ENV, config);
    });
}

/// A local server with Web Shell on and an owner session, a remote one with an auth token, and
/// devbox-a (the remote), devbox-b (nobody listens), devbox-c (the remote, wrong token) and
/// devbox-s (ssh) saved locally.
async fn pair() -> Pair {
    scratch_ssh_config();
    let (dir_l, dir_r) = (temp_dir(), temp_dir());
    let remote_token = format!("remote-secret-{}", uuid::Uuid::new_v4().simple());
    let (remote, remote_base) =
        start(&dir_r, CliOverrides { auth_token: Some(remote_token.clone()), ..Default::default() }).await;
    let (local, base) = start(&dir_l, CliOverrides::default()).await;
    let local_session = rpc(&local, "session.create", json!({ "label": "Here", "command": ["/bin/cat"] }));
    let local_page = page_id(&first_block(&local_session));
    rpc(&remote, "session.create", json!({ "label": "Far", "command": ["/bin/cat"] }));
    let added = rpc(&local, "remote_hosts.add", json!({ "name": "devbox-a", "address": remote_base, "token": remote_token }));
    let host_a = added["host"]["id"].as_str().unwrap().to_string();
    rpc(&local, "remote_hosts.add", json!({ "name": "devbox-b", "address": format!("http://127.0.0.1:{}", free_port()), "token": "nobody-listens-secret" }));
    rpc(&local, "remote_hosts.add", json!({ "name": "devbox-c", "address": remote_base.replace("127.0.0.1", "localhost"), "token": "wrong-token-secret" }));
    // An SSH host: dialled with ssh (a scratch config here: nobody listens on its port).
    rpc(&local, "remote_hosts.add", json!({ "name": "devbox-s", "address": "ssh://me@devbox.invalid" }));
    let url = rpc(&local, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let entry = http().get(&url).send().await.unwrap();
    let owner = cookie_value(entry.headers().get("set-cookie").unwrap().to_str().unwrap());
    Pair { local, base, remote, remote_token, dirs: vec![dir_l, dir_r], host_a, owner, local_page }
}

impl Pair {
    fn stop(self) {
        self.local.shutdown_all();
        self.remote.shutdown_all();
        for dir in self.dirs {
            let _ = std::fs::remove_dir_all(dir);
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_owner_page_lists_opens_types_into_and_acts_on_a_remote_hosts_terminals() {
    let p = pair().await;
    let seen = Seen::default();
    let (base, owner, here) = (p.base.clone(), p.owner.clone(), p.local_page.clone());

    // The hosts as the app's sidebar shows them: devbox-a connected with its session, the others
    // disconnected with the app's reasons, in the registry's order.
    let tree = tree_until(&seen, &base, &here, &owner, |t| {
        t["hosts"].as_array().is_some_and(|h| h.len() == 4 && h.iter().all(|h| h["state"] != "connecting"))
    })
    .await;
    let names: Vec<&str> = tree["hosts"].as_array().unwrap().iter().map(|h| h["name"].as_str().unwrap()).collect();
    assert_eq!(names, ["devbox-a", "devbox-b", "devbox-c", "devbox-s"]);
    assert_eq!(host_named(&tree, "devbox-a")["state"], "connected", "{tree}");
    assert_eq!(host_named(&tree, "devbox-b")["reason"], "Connection refused");
    assert_eq!(host_named(&tree, "devbox-c")["reason"], "The token is missing or wrong");
    let ssh_reason = host_named(&tree, "devbox-s")["reason"].as_str().unwrap_or("").to_string();
    assert!(
        ssh_reason.starts_with("Failed to launch fugue-server: ssh: connect to host 127.0.0.1") && ssh_reason.ends_with("Connection refused"),
        "an SSH host is dialled and fails as the app words it: {ssh_reason}"
    );
    assert!(host_named(&tree, "devbox-a").get("address").is_none(), "the tree names no address");
    let far = remote_sessions(&tree);
    assert_eq!(far.len(), 1, "{tree}");
    assert_eq!(far[0]["name"], "Far");
    assert_eq!(far[0]["host"], p.host_a.as_str());
    assert_eq!(tree["sessions"][0]["name"], "Here", "this Mac's sessions come first");
    let far_tab = far[0]["tabs"][0].clone();
    let far_pane = far_tab["focused"].as_str().unwrap().to_string();
    assert!(far_pane.ends_with(&format!("@{}", p.host_a.to_lowercase())), "{far_pane}");

    // The remote pane's page and its socket: the host's screen, typing, and once typed in, the
    // page sizes the host's terminal.
    let page = http().get(format!("{base}/s/{far_pane}")).header("Cookie", format!("fugue_wt_ws={owner}")).send().await.unwrap();
    assert_eq!(page.status(), 200);
    seen.note(&page.text().await.unwrap());
    let mut ws = open_ws(&base, &far_pane, &format!("?token={owner}")).await.unwrap();
    let mut texts = Vec::new();
    while texts.len() < 3 {
        if let Some(Ok(Message::Text(t))) = ws.next().await {
            texts.push(t.to_string());
        }
    }
    assert!(texts[2].contains("grid_pin"), "a remote pane opens following the host's size: {texts:?}");
    ws.send(Message::Text(json!({ "type": "input", "data": "hello-remote\r" }).to_string().into())).await.unwrap();
    read_until_output(&mut ws, "hello-remote").await;
    let raw_far = rpc(&p.remote, "session.list", json!({}))["sessions"][0]["windows"][0]["blocks"][0]["block_id"]
        .as_str()
        .unwrap()
        .to_string();
    for _ in 0..100 {
        if rpc(&p.remote, "block.capture", json!({ "block_id": raw_far }))["output"].as_str().unwrap_or("").contains("hello-remote") {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert!(rpc(&p.remote, "block.capture", json!({ "block_id": raw_far }))["output"].as_str().unwrap().contains("hello-remote"));
    ws.send(Message::Text(json!({ "type": "resize", "cols": 101, "rows": 31 }).to_string().into())).await.unwrap();
    let mut sized = false;
    for _ in 0..100 {
        if rpc(&p.remote, "block.inspect", json!({ "block_id": raw_far }))["cols"] == 101 {
            sized = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert!(sized, "the page sized the host's terminal");
    // Another client of the host resizes it: the page follows that size again.
    rpc(&p.remote, "block.resize", json!({ "block_id": raw_far, "cols": 90, "rows": 28 }));
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    loop {
        let msg = tokio::time::timeout_at(deadline, ws.next()).await.expect("no grid_pin").unwrap().unwrap();
        if let Message::Text(t) = msg {
            if t.contains(r#""type":"grid_pin","cols":90,"rows":28"#) {
                break;
            }
        }
    }

    // Nav actions go to the host: split, rename, zoom, a new tab, a new session on the host.
    let (status, body) = nav_post(&seen, &base, &far_pane, &owner, json!({ "action": "splitPane", "pane": far_pane, "direction": "right" })).await;
    assert_eq!(status, 200, "{body}");
    let split_pane = body["focusPane"].as_str().unwrap().to_string();
    assert!(split_pane.contains('@'));
    remote_until(&p.remote, |l| l["sessions"][0]["windows"][0]["blocks"].as_array().unwrap().len() == 2).await;
    let (status, _) = nav_post(&seen, &base, &far_pane, &owner, json!({ "action": "renameTab", "tab": far_tab["id"], "name": "Named far" })).await;
    assert_eq!(status, 200);
    assert_eq!(rpc(&p.remote, "session.list", json!({}))["sessions"][0]["windows"][0]["label"], "Named far");
    let (status, body) = nav_post(&seen, &base, &far_pane, &owner, json!({ "action": "zoomPane", "pane": far_pane })).await;
    assert_eq!(status, 200, "{body}");
    assert!(rpc(&p.remote, "session.list", json!({}))["sessions"][0]["windows"][0]["zoomed_block_id"].is_string());
    let (status, body) = nav_post(&seen, &base, &far_pane, &owner, json!({ "action": "closePane", "pane": split_pane, "confirm": true })).await;
    assert_eq!(status, 200, "{body}");
    remote_until(&p.remote, |l| l["sessions"][0]["windows"][0]["blocks"].as_array().unwrap().len() == 1).await;
    let (status, body) = nav_post(&seen, &base, &far_pane, &owner, json!({ "action": "newTab", "session": far[0]["id"] })).await;
    assert_eq!(status, 200, "{body}");
    assert!(body["pane"].as_str().unwrap().contains('@'));
    remote_until(&p.remote, |l| l["sessions"][0]["windows"].as_array().unwrap().len() == 2).await;
    let (status, body) = nav_post(&seen, &base, &here, &owner, json!({ "action": "newSession", "host": p.host_a })).await;
    assert_eq!(status, 200, "{body}");
    let list = remote_until(&p.remote, |l| l["sessions"].as_array().unwrap().len() == 2).await;
    let label = list["sessions"][1]["label"].as_str().unwrap();
    assert!(label.contains('-') && !label.contains(' '), "the app's adjective-noun name: {label}");
    let tree = tree_until(&seen, &base, &here, &owner, |t| remote_sessions(t).len() == 2).await;
    assert_eq!(tree["sessions"][0]["name"], "Here");

    // Moving a remote tab into this Mac's session is refused; the pages' host list carries the
    // address but never a token.
    let (status, _) = nav_post(&seen, &base, &far_pane, &owner, json!({ "action": "moveTab", "tab": far_tab["id"], "session": tree["sessions"][0]["id"] })).await;
    assert_eq!(status, 409);
    let (status, body) = nav_post(&seen, &base, &here, &owner, json!({ "action": "remoteHosts" })).await;
    assert_eq!(status, 200);
    let listed = body["hosts"].as_array().unwrap();
    assert_eq!(listed[0]["has_token"], true);
    assert!(listed[0]["address"].as_str().unwrap().starts_with("http://127.0.0.1:"));
    assert!(listed.iter().all(|h| h.get("token").is_none()));

    // The host closes the terminal: the page is told it is gone, as for a local one.
    rpc(&p.remote, "block.close", json!({ "block_id": raw_far }));
    assert_eq!(wait_close_code(&mut ws).await, Some(4410));

    seen.assert_lacks(&p.remote_token);
    seen.assert_lacks("wrong-token-secret");
    seen.assert_lacks("nobody-listens-secret");
    p.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn feishu_links_never_list_open_or_act_on_a_remote_host() {
    let p = pair().await;
    let seen = Seen::default();
    let (base, owner, here) = (p.base.clone(), p.owner.clone(), p.local_page.clone());
    // The owner's page has the host connected (so nothing below fails for want of a link).
    let tree = tree_until(&seen, &base, &here, &owner, |t| remote_sessions(t).len() == 1).await;
    let far_pane = remote_sessions(&tree)[0]["tabs"][0]["focused"].as_str().unwrap().to_string();
    let far_session = remote_sessions(&tree)[0]["id"].as_str().unwrap().to_string();
    let local_block = rpc(&p.local, "session.list", json!({}))["sessions"][0]["windows"][0]["blocks"][0]["block_id"]
        .as_str()
        .unwrap()
        .to_string();

    // A Feishu link for a remote terminal is refused outright.
    let remote_block = format!("block:{}", far_pane.to_uppercase());
    assert!(call(&p.local, "feishu.create_web_link", json!({ "block_id": remote_block, "workspace": true })).is_err());

    // A Feishu workspace link (the widest a Feishu link gets) to a local terminal.
    for workspace in [true, false] {
        let link = rpc(&p.local, "feishu.create_web_link", json!({ "block_id": local_block, "workspace": workspace }));
        let url = link["url"].as_str().unwrap().replace("http://127.0.0.1:0", &base);
        let opened = http().get(&url).send().await.unwrap();
        assert_eq!(opened.status(), 200);
        let cookie = opened.headers().get("set-cookie").unwrap().to_str().unwrap().to_string();
        let feishu = cookie_value(&cookie);
        seen.note(&opened.text().await.unwrap());

        let (status, tree) = nav_get(&seen, &base, &here, &feishu).await;
        if workspace {
            assert_eq!(status, 200);
            assert!(remote_sessions(&tree).is_empty(), "{tree}");
            assert_eq!(tree["hosts"], json!([]), "a Feishu page is not told about hosts");
            for body in [
                json!({ "action": "newSession", "host": p.host_a }),
                json!({ "action": "remoteHosts" }),
                json!({ "action": "reconnectHost", "id": p.host_a }),
            ] {
                let (status, answer) = nav_post(&seen, &base, &here, &feishu, body).await;
                assert_eq!(status, 403, "{answer}");
            }
            for body in [
                json!({ "action": "splitPane", "pane": far_pane }),
                json!({ "action": "open", "pane": far_pane }),
                json!({ "action": "newTab", "session": far_session }),
                json!({ "action": "closePane", "pane": far_pane, "confirm": true }),
            ] {
                let (status, answer) = nav_post(&seen, &base, &here, &feishu, body).await;
                assert_eq!(status, 409, "{answer}");
            }
            // Nor through a remote pane's own nav URL.
            let (status, tree) = nav_get(&seen, &base, &far_pane, &feishu).await;
            assert_eq!(status, 200);
            assert!(remote_sessions(&tree).is_empty());
        }
        // The remote pane's page and socket are closed to it.
        let page = http().get(format!("{base}/s/{far_pane}")).header("Cookie", format!("fugue_wt={feishu}")).send().await.unwrap();
        assert_ne!(page.status(), 200);
        assert!(open_ws(&base, &far_pane, &format!("?token={feishu}")).await.is_err());
    }
    assert_eq!(rpc(&p.remote, "session.list", json!({}))["sessions"].as_array().unwrap().len(), 1, "nothing was made on the host");
    assert_eq!(rpc(&p.remote, "session.list", json!({}))["sessions"][0]["windows"][0]["blocks"].as_array().unwrap().len(), 1);
    seen.assert_lacks(&p.remote_token);
    p.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hosts_are_added_from_a_page_reconnected_once_they_answer_and_slow_ones_time_out() {
    let p = pair().await;
    let seen = Seen::default();
    let (base, owner, here) = (p.base.clone(), p.owner.clone(), p.local_page.clone());

    // A bad address is the registry's parse error; one that does not answer is not saved.
    let (status, body) = nav_post(&seen, &base, &here, &owner, json!({ "action": "addRemoteHost", "address": "ftp ://x" })).await;
    assert_eq!((status, body["error"].as_str()), (400, Some("address")), "{body}");
    let port = free_port();
    let (status, body) = nav_post(&seen, &base, &here, &owner, json!({ "action": "addRemoteHost", "address": format!("http://127.0.0.1:{port}"), "token": "later-secret" })).await;
    assert_eq!((status, body["error"].as_str()), (502, Some("unreachable")), "{body}");
    assert_eq!(rpc(&p.local, "remote_hosts.list", json!({}))["hosts"].as_array().unwrap().len(), 4, "not saved");

    // Saved anyway (the app's Settings can), it shows disconnected; once a server listens there,
    // its next retry (2 s after the failure, then 4 s) reaches it with no Reconnect, and its
    // sessions show.
    let saved = rpc(&p.local, "remote_hosts.add", json!({ "name": "late", "address": format!("http://127.0.0.1:{port}"), "token": "later-secret" }));
    let late = saved["host"]["id"].as_str().unwrap().to_string();
    let tree = tree_until(&seen, &base, &here, &owner, |t| {
        t["hosts"].as_array().is_some_and(|h| h.iter().any(|h| h["name"] == "late" && h["state"] == "disconnected"))
    })
    .await;
    assert_eq!(host_named(&tree, "late")["reason"], "Connection refused");
    let dir = temp_dir();
    let overrides = CliOverrides {
        http_bind: Some(Some(format!("127.0.0.1:{port}").parse().unwrap())),
        auth_token: Some("later-secret".into()),
        ..Default::default()
    };
    let (later, _) = start(&dir, overrides).await;
    rpc(&later, "session.create", json!({ "label": "Late one", "command": ["/bin/cat"] }));
    let tree = tree_until(&seen, &base, &here, &owner, |t| remote_sessions(t).iter().any(|s| s["name"] == "Late one")).await;
    assert_eq!(host_named(&tree, "late")["state"], "connected", "a failed host retries by itself");
    // Reconnect still works on a connected host (a new link, at once).
    let (status, body) = nav_post(&seen, &base, &here, &owner, json!({ "action": "reconnectHost", "id": late })).await;
    assert_eq!(status, 200, "{body}");
    let tree = tree_until(&seen, &base, &here, &owner, |t| remote_sessions(t).iter().any(|s| s["name"] == "Late one")).await;
    assert_eq!(host_named(&tree, "late")["state"], "connected");

    // Disconnect Host: its sessions leave the tree, and it stays disconnected.
    let (status, _) = nav_post(&seen, &base, &here, &owner, json!({ "action": "disconnectHost", "id": late })).await;
    assert_eq!(status, 200);
    let (_, tree) = nav_get(&seen, &base, &here, &owner).await;
    assert!(!remote_sessions(&tree).iter().any(|s| s["name"] == "Late one"));
    assert_eq!(host_named(&tree, "late")["state"], "disconnected");

    // A page adds a host it can reach: saved, connected, and its first session opens.
    let remote_base = p.remote.http_base_url().unwrap();
    let pasted = format!("{remote_base}/mobile?token={}", p.remote_token);
    rpc(&p.local, "remote_hosts.remove", json!({ "id": p.host_a }));
    let (status, body) = nav_post(&seen, &base, &here, &owner, json!({ "action": "addRemoteHost", "address": pasted })).await;
    assert_eq!(status, 200, "{body}");
    assert!(body["pane"].as_str().unwrap().contains('@'));
    let listed = rpc(&p.local, "remote_hosts.list", json!({}));
    assert!(listed["hosts"].as_array().unwrap().iter().any(|h| h["address"] == remote_base && h["has_token"] == true));
    // Removing it from the page takes its sessions away.
    let id = listed["hosts"].as_array().unwrap().iter().find(|h| h["address"] == remote_base).unwrap()["id"].as_str().unwrap().to_string();
    let (status, _) = nav_post(&seen, &base, &here, &owner, json!({ "action": "removeRemoteHost", "id": id })).await;
    assert_eq!(status, 200);
    let (_, tree) = nav_get(&seen, &base, &here, &owner).await;
    assert!(!remote_sessions(&tree).iter().any(|s| s["name"] == "Far"));

    // A host that takes the connection and never answers: 8 s, then "timed out".
    let silent = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let silent_port = silent.local_addr().unwrap().port();
    rpc(&p.local, "remote_hosts.add", json!({ "name": "silent", "address": format!("http://127.0.0.1:{silent_port}") }));
    let tree = tree_until(&seen, &base, &here, &owner, |t| {
        t["hosts"].as_array().is_some_and(|h| h.iter().any(|h| h["name"] == "silent" && h["state"] == "disconnected"))
    })
    .await;
    assert_eq!(host_named(&tree, "silent")["reason"], "Connection timed out");
    drop(silent);

    seen.assert_lacks(&p.remote_token);
    seen.assert_lacks("later-secret");
    later.shutdown_all();
    let _ = std::fs::remove_dir_all(dir);
    p.stop();
}

/// A stand-in host on a socket: a fugue-server whose `server.info` names `features`, serving
/// `sessions`, with fixed answers for what the web asks of a host (folders, agents, history,
/// agent launches). It notes every call it gets.
struct FakeHost {
    path: PathBuf,
    calls: Arc<parking_lot::Mutex<Vec<(String, Value)>>>,
    task: tokio::task::JoinHandle<()>,
}

impl FakeHost {
    fn calls(&self, method: &str) -> Vec<Value> {
        self.calls.lock().iter().filter(|(m, _)| m == method).map(|(_, p)| p.clone()).collect()
    }
}

async fn fake_host(dir: &std::path::Path, name: &str, features: &[&str], sessions: Value) -> FakeHost {
    use fugue_protocol::{Frame, FrameKind};
    let path = dir.join(format!("{name}.sock"));
    let listener = tokio::net::UnixListener::bind(&path).unwrap();
    let calls = Arc::new(parking_lot::Mutex::new(Vec::new()));
    let features: Vec<String> = features.iter().map(|f| f.to_string()).collect();
    let noted = Arc::clone(&calls);
    let task = tokio::spawn(async move {
        loop {
            let Ok((socket, _)) = listener.accept().await else { break };
            let (features, sessions, noted) = (features.clone(), sessions.clone(), Arc::clone(&noted));
            tokio::spawn(async move {
                let (mut read, mut write) = socket.into_split();
                while let Ok(Some(frame)) = Frame::read_from(&mut read).await {
                    if frame.kind != FrameKind::RpcRequest {
                        continue;
                    }
                    let req: Value = serde_json::from_slice(&frame.payload).unwrap();
                    let (method, params) = (req["method"].as_str().unwrap_or("").to_string(), req["params"].clone());
                    noted.lock().push((method.clone(), params.clone()));
                    let first = &sessions[0]["windows"][0]["blocks"][0];
                    let result = match method.as_str() {
                        "server.info" | "server.version" => Some(json!({ "features": features, "home_dir": "/home/far" })),
                        "session.list" => Some(json!({ "sessions": sessions })),
                        "fs.dir_info" => {
                            let path = if params["path"] == "~" { "/home/far".to_string() } else { params["path"].as_str().unwrap_or("").to_string() };
                            Some(json!({ "path": path, "exists": true, "is_dir": true, "readable": true }))
                        }
                        // Files only when asked (Insert Path); prefix `old` answers as a server
                        // that predates them.
                        "fs.list_dirs" if params["files"] == json!(true) && params["prefix"] != json!("old") => {
                            Some(json!({ "path": params["path"], "dirs": ["zeta", "beta10", "Alpha", "beta9"], "files": ["notes.md", "a10.txt", "a9.txt"], "truncated": false }))
                        }
                        "fs.list_dirs" => Some(json!({ "path": params["path"], "dirs": ["zeta", "beta10", "Alpha", "beta9"], "truncated": false })),
                        "agent.catalog" => Some(json!({ "agents": [
                            { "id": "claude", "installed": true, "display_name": "Claude Code" },
                            { "id": "codex", "installed": false, "display_name": "Codex" }
                        ] })),
                        "agent.launch" => Some(json!({ "block_id": first["block_id"], "window_id": first["window_id"], "session_id": first["session_id"] })),
                        "agent.status" => Some(json!({ "agent": "claude", "model": "claude-opus-5-6", "model_label": "Opus 5.6", "effort": "xhigh", "source": "transcript", "context": { "used": 1000, "window": 1000000 } })),
                        "attachment.save" => {
                            let (at, piece) = (params["offset"].as_u64().unwrap_or(0), STANDARD.decode(params["data"].as_str().unwrap()).unwrap());
                            Some(json!({ "path": "/tmp/far/shot.png", "size": at + piece.len() as u64 }))
                        }
                        "block.search_history" => Some(json!({ "matches": [{ "text": "far needle", "source": "Scrollback" }], "total": 1 })),
                        _ => None,
                    };
                    let resp = match result {
                        Some(result) => json!({ "id": req["id"], "ok": true, "result": result }),
                        None => json!({ "id": req["id"], "ok": false, "error": format!("unknown method: {method}") }),
                    };
                    if Frame::json(FrameKind::RpcResponse, 0, &resp).unwrap().write_to(&mut write).await.is_err() {
                        break;
                    }
                }
            });
        }
    });
    FakeHost { path, calls, task }
}

fn layers_of(list: &Value) -> Vec<Value> {
    list["sessions"][0]["windows"][0]["floating"].as_array().cloned().unwrap_or_default()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn floating_panes_folders_agents_and_history_reach_a_remote_host() {
    let p = pair().await;
    let seen = Seen::default();
    let (base, owner, here) = (p.base.clone(), p.owner.clone(), p.local_page.clone());
    let far_sessions = rpc(&p.remote, "session.list", json!({}))["sessions"].clone();
    let tree = tree_until(&seen, &base, &here, &owner, |t| remote_sessions(t).len() == 1).await;
    let far = remote_sessions(&tree)[0].clone();
    let far_pane = far["tabs"][0]["focused"].as_str().unwrap().to_string();
    let host = format!("@{}", p.host_a.to_lowercase());

    // Floating panes go to the host: Float, Minimize (setLayers), Dock, New Floating Pane and
    // Move Pane to New Tab, the layer ids carrying the host.
    let (status, body) = nav_post(&seen, &base, &far_pane, &owner, json!({ "action": "splitPane", "pane": far_pane, "direction": "right" })).await;
    assert_eq!(status, 200, "{body}");
    let split_pane = body["focusPane"].as_str().unwrap().to_string();
    let frame = json!({ "x": 0.1, "y": 0.2, "w": 0.4, "h": 0.5 });
    let (status, body) = nav_post(&seen, &base, &far_pane, &owner, json!({ "action": "floatPane", "pane": split_pane, "frame": frame })).await;
    assert_eq!((status, body["focusPane"].as_str()), (200, Some(split_pane.as_str())), "{body}");
    let list = remote_until(&p.remote, |l| layers_of(l).len() == 1).await;
    let floated = &layers_of(&list)[0];
    assert_eq!((floated["x"].as_f64(), floated["width"].as_f64()), (Some(0.1), Some(0.4)));
    let tree = tree_until(&seen, &base, &here, &owner, |t| {
        remote_sessions(t).first().is_some_and(|s| s["tabs"][0]["floating"].as_array().is_some_and(|l| l.len() == 1))
    })
    .await;
    let layer = remote_sessions(&tree)[0]["tabs"][0]["floating"][0]["id"].as_str().unwrap().to_string();
    assert_eq!(page_id(floated["layer_id"].as_str().unwrap()) + &host, layer, "the host's own layer id, tagged");
    let (status, body) = nav_post(&seen, &base, &far_pane, &owner, json!({ "action": "setLayers", "layers": [{ "id": layer, "minimized": true }] })).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(layers_of(&rpc(&p.remote, "session.list", json!({})))[0]["minimized"], true);
    let (status, body) = nav_post(&seen, &base, &far_pane, &owner, json!({ "action": "dockPane", "pane": split_pane })).await;
    assert_eq!(status, 200, "{body}");
    assert!(layers_of(&rpc(&p.remote, "session.list", json!({}))).is_empty());
    let (status, body) = nav_post(&seen, &base, &far_pane, &owner, json!({ "action": "newFloatingPane", "pane": far_pane })).await;
    assert_eq!(status, 200, "{body}");
    let floating_pane = body["focusPane"].as_str().unwrap().to_string();
    assert!(floating_pane.ends_with(&host), "{floating_pane}");
    let list = rpc(&p.remote, "session.list", json!({}));
    assert_eq!(layers_of(&list).len(), 1);
    assert_eq!(list["sessions"][0]["windows"][0]["blocks"].as_array().unwrap().len(), 3);
    let (status, body) = nav_post(&seen, &base, &far_pane, &owner, json!({ "action": "movePaneToTab", "pane": split_pane })).await;
    assert_eq!(status, 200, "{body}");
    assert!(body["tab"].as_str().unwrap().ends_with(&host), "{body}");
    remote_until(&p.remote, |l| l["sessions"][0]["windows"].as_array().unwrap().len() == 2).await;

    // History search in the host's terminal: its scrollback above the page's own lines.
    let raw_far = far_sessions[0]["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let filler: String = (0..80).map(|i| format!("filler {i}\r")).collect();
    // The needle's line is there as typed and as `cat` prints it before the next lines are typed:
    // their echo may come between, in the same row.
    for (typed, shown, times) in [("needle-far-1\r", "needle-far-1", 2), (filler.as_str(), "filler 79", 1)] {
        rpc(&p.remote, "block.write", json!({ "block_id": raw_far, "data": typed }));
        for _ in 0..200 {
            if rpc(&p.remote, "block.capture", json!({ "block_id": raw_far }))["output"].as_str().unwrap_or("").matches(shown).count() >= times {
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    }
    let (status, body) = nav_post(&seen, &base, &far_pane, &owner, json!({ "action": "searchHistory", "pane": far_pane, "query": "NEEDLE-far", "have": 20 })).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(body["matches"][0]["text"], "needle-far-1", "{body}");
    assert_eq!(body["matches"][0]["source"], "Scrollback");
    let (_, body) = nav_post(&seen, &base, &far_pane, &owner, json!({ "action": "searchHistory", "pane": far_pane, "query": "needle-far", "have": 100000 })).await;
    assert_eq!(body["total"], 0, "the page has every line: nothing beyond it");

    // Two stand-in hosts: one whose server does everything, one too old for any of it.
    let dir = temp_dir();
    let new_host =
        fake_host(&dir, "new", &["floating.v1", "fs.dirs", "agent_launch.v1", "history_search.v1", "agent_meta.v1", "agent_status.v1", "attachments.v1"], far_sessions.clone()).await;
    let old_host = fake_host(&dir, "old", &["activity.v1"], far_sessions.clone()).await;
    let new_id = rpc(&p.local, "remote_hosts.add", json!({ "name": "devbox-new", "address": new_host.path.to_str().unwrap() }))["host"]["id"]
        .as_str()
        .unwrap()
        .to_lowercase();
    let old_id = rpc(&p.local, "remote_hosts.add", json!({ "name": "devbox-old", "address": old_host.path.to_str().unwrap() }))["host"]["id"]
        .as_str()
        .unwrap()
        .to_lowercase();
    // The tree offers each host's own agents on its sessions: Claude Code on the new one.
    let tree = tree_until(&seen, &base, &here, &owner, |t| {
        t["hosts"].as_array().is_some_and(|h| {
            h.iter().any(|h| h["name"] == "devbox-new" && h["launch"].as_array().is_some_and(|l| l.len() == 2))
                && h.iter().any(|h| h["name"] == "devbox-old" && h["state"] == "connected")
        })
    })
    .await;
    assert_eq!(host_named(&tree, "devbox-new")["launch"][1]["id"], "claude");
    assert_eq!(host_named(&tree, "devbox-old")["launch"], json!([{ "id": "shell", "title": "Shell", "yolo": false, "icon": "terminal" }]));
    // And says which host's server names its panes' agents (the page's Deck mode lists a
    // conversation for those panes only; an older host's are told by their program).
    assert_eq!(tree["names_agents"], json!(true), "this server does");
    assert_eq!(host_named(&tree, "devbox-new")["names_agents"], json!(true));
    assert_eq!(host_named(&tree, "devbox-old").get("names_agents"), None);
    let on = |id: &str| -> (String, String) {
        let s = remote_sessions(&tree).into_iter().find(|s| s["id"].as_str().unwrap().ends_with(&format!("@{id}"))).unwrap();
        (s["id"].as_str().unwrap().to_string(), s["tabs"][0]["focused"].as_str().unwrap().to_string())
    };
    let ((new_session, new_pane), (old_session, old_pane)) = (on(&new_id), on(&old_id));

    // Go to Directory lists the host's folders, sorted as Finder sorts them, under its home.
    let (status, body) = nav_post(&seen, &base, &here, &owner, json!({ "action": "listDirs", "pane": new_pane, "path": "~", "prefix": "" })).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!((body["path"].as_str(), body["home"].as_str()), (Some("/home/far"), Some("/home/far")));
    assert_eq!(body["dirs"], json!(["Alpha", "beta9", "beta10", "zeta"]));
    // Insert Path lists the host's files too, sorted alike; a host without them lists none.
    assert_eq!(body["files"], json!(["a9.txt", "a10.txt", "notes.md"]));
    let (status, body) = nav_post(&seen, &base, &here, &owner, json!({ "action": "listDirs", "pane": new_pane, "path": "~", "prefix": "old" })).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!((body["dirs"].as_array().map(Vec::len), body["files"].clone()), (Some(4), json!([])));
    // A new tab there starts the host's agent in the host's folder (the host checks it).
    let (status, body) = nav_post(&seen, &base, &here, &owner, json!({ "action": "newTab", "session": new_session, "launch": "claude", "cwd": "/home/far/src" })).await;
    assert_eq!(status, 200, "{body}");
    assert!(body["pane"].as_str().unwrap().ends_with(&format!("@{new_id}")));
    let launched = new_host.calls("agent.launch");
    assert_eq!(launched.len(), 1);
    assert_eq!(launched[0]["agent"], "claude");
    assert_eq!(launched[0]["cwd"], "/home/far/src");
    assert_eq!(launched[0]["target"]["session_id"], far_sessions[0]["session_id"], "the host's own id");
    let (status, body) = nav_post(&seen, &base, &here, &owner, json!({ "action": "newTab", "session": new_session, "launch": "codex" })).await;
    assert_eq!((status, body["error"].as_str()), (409, Some("launch")), "not installed there: {body}");
    let (status, body) = nav_post(&seen, &base, &here, &owner, json!({ "action": "searchHistory", "pane": new_pane, "query": "needle", "have": 5, "transcript": true })).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(body["matches"][0]["text"], "far needle");
    let asked = new_host.calls("block.search_history");
    assert_eq!((asked[0]["block_id"].as_str(), asked[0]["have"].as_u64()), (far_sessions[0]["windows"][0]["blocks"][0]["block_id"].as_str(), Some(5)));

    // What the agent there runs, as its own server reads it.
    let (status, body) = nav_post(&seen, &base, &here, &owner, json!({ "action": "deckInfo", "pane": new_pane })).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!((body["model"].as_str(), body["model_label"].as_str(), body["effort"].as_str()), (Some("claude-opus-5-6"), Some("Opus 5.6"), Some("xhigh")));
    assert_eq!(body["context"], json!({ "used": 1000, "window": 1000000 }));
    assert_eq!(new_host.calls("agent.status")[0]["block_id"], far_sessions[0]["windows"][0]["blocks"][0]["block_id"]);
    // A file for it is kept on its machine, sent in pieces: for a conversation, and for a new one.
    assert_eq!(host_named(&tree, "devbox-new")["attachments"], json!(true));
    assert_eq!(host_named(&tree, "devbox-old").get("attachments"), None);
    let file = vec![7u8; 600 * 1024];
    for to in [json!({ "pane": new_pane }), json!({ "host": new_id })] {
        let before = new_host.calls("attachment.save").len();
        let mut upload = json!({ "action": "deckUpload", "name": "shot.png", "data": STANDARD.encode(&file) });
        upload.as_object_mut().unwrap().extend(to.as_object().unwrap().clone());
        let (status, body) = nav_post(&seen, &base, &here, &owner, upload).await;
        assert_eq!((status, body["path"].as_str()), (200, Some("/tmp/far/shot.png")), "{body}");
        let sent = new_host.calls("attachment.save")[before..].to_vec();
        assert_eq!((sent.len(), sent[0]["name"].as_str(), sent[1]["offset"].as_u64()), (3, Some("shot.png"), Some(256 * 1024)));
        let whole: Vec<u8> = sent.iter().flat_map(|p| STANDARD.decode(p["data"].as_str().unwrap()).unwrap()).collect();
        assert_eq!(whole, file);
    }

    // The old host refuses each with the reason, and is never sent the call.
    for body in [
        json!({ "action": "deckUpload", "pane": old_pane, "name": "a.png", "data": "YWJj" }),
        json!({ "action": "deckUpload", "host": old_id, "name": "a.png", "data": "YWJj" }),
        json!({ "action": "floatPane", "pane": old_pane }),
        json!({ "action": "newFloatingPane", "pane": old_pane }),
        json!({ "action": "listDirs", "pane": old_pane, "path": "~" }),
        json!({ "action": "searchHistory", "pane": old_pane, "query": "x" }),
        json!({ "action": "newTab", "session": old_session, "launch": "claude" }),
    ] {
        let (status, answer) = nav_post(&seen, &base, &here, &owner, body.clone()).await;
        assert_eq!((status, answer["error"].as_str()), (409, Some("unsupported")), "{body} → {answer}");
        let key = answer["key"].as_str().unwrap();
        assert!(key.contains("devbox-old") && key.contains("too old"), "{key}");
    }
    let methods: Vec<String> = old_host.calls.lock().iter().map(|(m, _)| m.clone()).collect();
    assert!(methods.iter().all(|m| m == "server.info" || m == "session.list"), "{methods:?}");

    new_host.task.abort();
    old_host.task.abort();
    let _ = std::fs::remove_dir_all(dir);
    seen.assert_lacks(&p.remote_token);
    p.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_page_draws_a_remote_snapshot_at_the_size_it_was_taken_at() {
    // The host's terminal is resized by another of its clients while no page streams it: this
    // server's list still has the old size. The page that opens it is told the snapshot's size
    // before the snapshot, so its top rows (a shell's banner) stay on screen.
    let p = pair().await;
    let seen = Seen::default();
    let (base, owner, here) = (p.base.clone(), p.owner.clone(), p.local_page.clone());
    let tree = tree_until(&seen, &base, &here, &owner, |t| remote_sessions(t).len() == 1).await;
    let far_pane = remote_sessions(&tree)[0]["tabs"][0]["focused"].as_str().unwrap().to_string();
    let raw_far = format!("block:{}", far_pane.split('@').next().unwrap().to_uppercase());
    let listed = rpc(&p.remote, "block.inspect", json!({ "block_id": raw_far }));
    rpc(&p.remote, "block.resize", json!({ "block_id": raw_far, "cols": 133, "rows": 41 }));
    assert_ne!((listed["cols"].as_u64(), listed["rows"].as_u64()), (Some(133), Some(41)));
    let mut ws = open_ws(&base, &far_pane, &format!("?token={owner}")).await.unwrap();
    let mut pins = Vec::new();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        match tokio::time::timeout_at(deadline, ws.next()).await.expect("no snapshot").unwrap().unwrap() {
            Message::Text(t) if t.contains("grid_pin") => pins.push(t.to_string()),
            Message::Binary(_) => break,
            _ => {}
        }
    }
    let last = pins.last().expect("the page follows the host's size");
    assert!(last.contains(r#""cols":133,"rows":41"#), "the last size before the snapshot is the snapshot's: {pins:?}");
    p.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_page_holding_the_grid_is_told_the_size_of_its_snapshot() {
    // Nobody else shows this Mac's pane: the page takes the grid at once and sizes its terminal
    // before its size reaches the server, so it is told the size the snapshot was taken at.
    let p = pair().await;
    let block = format!("block:{}", p.local_page.to_uppercase());
    let size = rpc(&p.local, "block.inspect", json!({ "block_id": block }));
    let mut ws = open_ws(&p.base, &p.local_page, &format!("?token={}", p.owner)).await.unwrap();
    let mut texts = Vec::new();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        match tokio::time::timeout_at(deadline, ws.next()).await.expect("no snapshot").unwrap().unwrap() {
            Message::Text(t) => texts.push(t.to_string()),
            Message::Binary(_) => break,
            _ => {}
        }
    }
    let owner_at = texts.iter().position(|t| t.contains("grid_owner")).expect("the page holds the grid");
    let snap = texts.iter().position(|t| t.contains(r#""type":"snapshot""#)).expect("told the snapshot's size");
    assert!(owner_at < snap, "{texts:?}");
    let told: Value = serde_json::from_str(&texts[snap]).unwrap();
    assert_eq!((told["cols"].clone(), told["rows"].clone()), (size["cols"].clone(), size["rows"].clone()));
    p.stop();
}

/// A page the remote host's terminal names, in the side panel: this server gets it from the host.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_remote_hosts_local_page_is_previewed_through_it() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let p = pair().await;
    let seen = Seen::default();
    let app = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = app.local_addr().unwrap().port();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = app.accept().await {
            let mut buf = [0u8; 4096];
            let n = stream.read(&mut buf).await.unwrap_or(0);
            let line = String::from_utf8_lossy(&buf[..n]).lines().next().unwrap_or("").to_string();
            let answer = if line.contains("/on") {
                format!("HTTP/1.1 302 Found\r\nLocation: https://localhost:{port}/in\r\nContent-Length: 0\r\n\r\n")
            } else {
                format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{line}", line.len())
            };
            let _ = stream.write_all(answer.as_bytes()).await;
        }
    });
    let tree = tree_until(&seen, &p.base, &p.local_page, &p.owner, |t| !remote_sessions(t).is_empty()).await;
    let pane = remote_sessions(&tree)[0]["tabs"][0]["focused"].as_str().unwrap().to_string();
    let ask = |pane: &str, url: String| json!({ "action": "deckPreview", "pane": pane, "url": url });
    let (status, body) = nav_post(&seen, &p.base, &p.local_page, &p.owner, ask(&pane, format!("http://127.0.0.1:{port}/a?b"))).await;
    assert_eq!(status, 200, "{body}");
    let entry = http().get(body["url"].as_str().unwrap()).send().await.unwrap();
    assert_eq!(entry.headers()["location"], "/a?b");
    let cap = format!("fugue_pv={}", cookie_value(entry.headers()["set-cookie"].to_str().unwrap()));
    let origin = body["origin"].as_str().unwrap();
    let page = http().get(format!("{origin}/a?b")).header("Cookie", &cap).send().await.unwrap();
    assert_eq!(page.text().await.unwrap(), "GET /a?b HTTP/1.1");
    // Sent on to another site of the host: a new ticket, for a page and not for its parts.
    let on = http().get(format!("{origin}/on")).header("Cookie", &cap).send().await.unwrap();
    assert!(on.headers()["location"].to_str().unwrap().starts_with("/_fugue_preview/enter?ticket="), "{on:?}");
    let part = http().get(format!("{origin}/on")).header("Cookie", &cap).header("Sec-Fetch-Mode", "cors").send().await.unwrap();
    assert_eq!(part.headers()["location"], format!("https://localhost:{port}/in").as_str());
    // The host's network too; the internet never.
    let (status, _) = nav_post(&seen, &p.base, &p.local_page, &p.owner, ask(&pane, "https://192.168.1.5/".into())).await;
    assert_eq!(status, 200);
    let (status, body) = nav_post(&seen, &p.base, &p.local_page, &p.owner, ask(&pane, "https://example.com/".into())).await;
    assert_eq!((status, body["error"].as_str()), (400, Some("host")));
    seen.assert_lacks(&p.remote_token);
    p.stop();
}
