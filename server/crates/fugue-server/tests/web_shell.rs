//! The permanent Web Shell served by fugue-server: `webshell.*` RPCs, the `/w` link and its
//! cookie session (HMAC tokens that survive restarts, 30 days, renewed after a day), rejection
//! after rotate/disable (403 pages, 1008 on open sockets), the page, its WebSocket, the pane
//! picker, the PWA manifest and the mount prefix behind a relay.
#![cfg(unix)]

use fugue_feishu::web_shell;
use fugue_feishu::web_terminal::page_id;
use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::server_config::CliOverrides;
use fugue_server::ServerState;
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
    let dir = PathBuf::from(format!("/tmp/fg-webshell-{short_id}"));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

async fn start(dir: &PathBuf) -> (Arc<ServerState>, String) {
    let state = ServerState::new(dir.clone(), None);
    state.init_server_config(CliOverrides::default()).unwrap();
    state.start_http_listener().await.unwrap();
    let base = state.http_base_url().unwrap();
    (state, base)
}

fn http() -> reqwest::Client {
    reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .unwrap()
}

fn header(resp: &reqwest::Response, name: &str) -> String {
    resp.headers()
        .get(name)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .to_string()
}

fn cookie_value(set_cookie: &str) -> String {
    set_cookie
        .split(';')
        .next()
        .and_then(|kv| kv.split_once('='))
        .map(|(_, v)| v.to_string())
        .unwrap_or_default()
}

/// The JSON after `var <name>=` in the page.
fn page_json(html: &str, name: &str) -> Value {
    let start = html.find(&format!("var {name}=")).unwrap() + name.len() + 5;
    serde_json::Deserializer::from_str(&html[start..]).into_iter::<Value>().next().unwrap().unwrap()
}

/// The text after `var <name>=` in the page.
fn page_var(html: &str, name: &str) -> String {
    page_json(html, name).as_str().unwrap().to_string()
}

/// The address a page answered at the link's own (`/w`) goes on under, set before anything else.
fn page_address(html: &str) -> String {
    let start = html.find("<head><script>history.replaceState(null,\"\",").unwrap() + 43;
    serde_json::Deserializer::from_str(&html[start..]).into_iter::<String>().next().unwrap().unwrap()
}

type Ws = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn open_ws(base: &str, page: &str, query: &str, cookie: Option<&str>) -> Result<Ws, String> {
    let url = format!("{}/s/{page}/{query}", base.replacen("http://", "ws://", 1));
    let mut req = url.into_client_request().unwrap();
    req.headers_mut()
        .insert("Origin", base.parse().unwrap());
    if let Some(cookie) = cookie {
        req.headers_mut().insert("Cookie", cookie.parse().unwrap());
    }
    tokio_tungstenite::connect_async(req)
        .await
        .map(|(ws, _)| ws)
        .map_err(|e| e.to_string())
}

/// Reads frames until binary output containing `needle` arrives; returns the text frames seen.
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

async fn wait_capture(state: &Arc<ServerState>, block: &str, needle: &str) {
    for _ in 0..100 {
        let out = rpc(state, "block.capture", json!({ "block_id": block }));
        if out["output"].as_str().unwrap_or("").contains(needle) {
            return;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("{needle} never reached the terminal");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_permanent_web_shell_is_served_by_the_server_and_survives_restarts() {
    let dir = temp_dir();
    let (state, base) = start(&dir).await;
    let client = http();
    let session = rpc(&state, "session.create", json!({ "command": ["/bin/cat"] }));
    let block = first_block(&session);
    let page = page_id(&block);

    // Off by default: no URL, the link is refused.
    let status = rpc(&state, "webshell.status", json!({}));
    assert_eq!(status["enabled"], false);
    assert!(status["url"].is_null());
    assert_eq!(status["relay_state"], "off");
    let refused = client.get(format!("{base}/w?token=whatever")).send().await.unwrap();
    assert_eq!(refused.status(), 403);
    assert!(refused.text().await.unwrap().contains("Web Shell Link Invalid or Disabled"));

    // On: a token, a loopback URL (no relay, no LAN), saved owner-only.
    let status = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }));
    assert_eq!(status["enabled"], true);
    assert_eq!(status["via"], "loopback");
    let url = status["url"].as_str().unwrap().to_string();
    assert!(url.starts_with(&format!("{base}/w?token=")), "{url}");
    let token = url.split("token=").nth(1).unwrap().to_string();
    assert_eq!(token.len(), 48);
    assert_eq!(status["display_url"], format!("{base}/w"));
    let with_pane = rpc(&state, "webshell.status", json!({ "block_id": block }));
    assert_eq!(with_pane["url"], format!("{url}&pane={page}"));
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(dir.join("web-shell.json")).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }

    // The link: a session cookie scoped to the mount prefix, and a redirect to a terminal.
    let entry = client.get(&url).send().await.unwrap();
    assert_eq!(entry.status(), 302);
    assert_eq!(header(&entry, "location"), format!("/s/{page}"));
    let set_cookie = header(&entry, "set-cookie");
    assert!(set_cookie.starts_with("fugue_wt_ws="), "{set_cookie}");
    assert!(set_cookie.contains("Path=/;") || set_cookie.ends_with("Path=/"), "{set_cookie}");
    assert!(set_cookie.contains("Max-Age=2592000"), "{set_cookie}");
    assert!(set_cookie.contains("HttpOnly") && set_cookie.contains("SameSite=Lax"));
    let session_token = cookie_value(&set_cookie);
    assert!(web_shell::verify_session_token(&session_token, &token, chrono::Utc::now().timestamp()).is_some());
    let cookie = format!("fugue_wt_ws={session_token}");

    // Behind the relay the prefix is the tunnel's.
    let tunneled = client.get(format!("{base}/t/mac-1/w?token={token}&pane={page}")).send().await.unwrap();
    assert_eq!(tunneled.status(), 302);
    assert_eq!(header(&tunneled, "location"), format!("/t/mac-1/s/{page}"));
    assert!(header(&tunneled, "set-cookie").contains("Path=/t/mac-1;"));
    let manifest: Value = client.get(format!("{base}/t/mac-1/manifest.json")).send().await.unwrap().json().await.unwrap();
    assert_eq!(manifest["start_url"], "/t/mac-1/w");
    assert_eq!(manifest["scope"], "/t/mac-1/");

    // The page, by the cookie alone: offline assets, the session for its socket and picker.
    let page_resp = client.get(format!("{base}/s/{page}")).header("Cookie", &cookie).send().await.unwrap();
    assert_eq!(page_resp.status(), 200);
    assert!(header(&page_resp, "content-security-policy").contains("frame-ancestors 'none'"));
    let html = page_resp.text().await.unwrap();
    assert!(!html.contains("cdn.jsdelivr"));
    assert!(html.contains("<link rel=\"manifest\" href=\"/manifest.json\">"));
    assert_eq!(page_var(&html, "NAV"), session_token);
    assert_eq!(page_var(&html, "_wbWsQuery"), format!("?token={session_token}"));
    // It comes with the tree it would ask for first (compared with `/nav`'s below).
    let first = page_json(&html, "__TREE__");
    assert_eq!(first["generated"], true);
    // Packed for a browser that takes it.
    let packed = client.get(format!("{base}/s/{page}")).header("Cookie", &cookie).header("Accept-Encoding", "gzip").send().await.unwrap();
    assert_eq!(header(&packed, "content-encoding"), "gzip");
    assert_eq!(header(&packed, "cache-control"), "no-store");
    assert!(packed.bytes().await.unwrap().len() * 2 < html.len());
    // The parts every page has in common are files of their own, which the browser keeps.
    let parts: Vec<&str> = html.match_indices("\"/_assets/page-").map(|(at, _)| html[at + 1..].split('"').next().unwrap()).collect();
    assert!(parts.len() >= 3, "{parts:?}");
    for part in parts {
        let resp = client.get(format!("{base}{part}")).send().await.unwrap();
        assert_eq!((resp.status().as_u16(), header(&resp, "cache-control")), (200, "public, max-age=31536000, immutable".into()), "{part}");
        assert!(resp.bytes().await.unwrap().len() > 4000, "{part}");
        // Asked for by another version (a page from before an upgrade): never kept.
        let old = client.get(format!("{base}{}?v=older", part.split('?').next().unwrap())).send().await.unwrap();
        assert_eq!(header(&old, "cache-control"), "no-cache", "{part}");
    }
    let asset = client
        .get(format!("{base}/_assets/xterm.min.js"))
        .header("Accept-Encoding", "gzip")
        .send()
        .await
        .unwrap();
    assert_eq!(asset.status(), 200);
    assert_eq!(header(&asset, "etag"), "\"xterm-js-5.5.0\"");

    // The socket: write permission first, then the grid, then the screen; typing reaches the PTY.
    assert!(open_ws(&base, &page, "", Some(&cookie)).await.is_ok(), "same-origin cookie socket");
    let mut ws = open_ws(&base, &page, &format!("?token={session_token}"), None).await.unwrap();
    ws.send(Message::Text(json!({ "type": "input", "data": "WEBSHELL_IN_1\n" }).to_string().into()))
        .await
        .unwrap();
    let texts = read_until_output(&mut ws, "WEBSHELL_IN_1").await;
    assert_eq!(texts[0], r#"{"botmux":"terminal.write","write":true}"#);
    assert!(texts[1].contains("mobile_input_mode"), "{texts:?}");
    wait_capture(&state, &block, "WEBSHELL_IN_1").await;
    assert_eq!(rpc(&state, "webshell.status", json!({}))["active_sessions"], 1);
    // Cookie-only, from another site: refused.
    let mut foreign = format!("{}/s/{page}/", base.replacen("http://", "ws://", 1)).into_client_request().unwrap();
    foreign.headers_mut().insert("Origin", "https://evil.example".parse().unwrap());
    foreign.headers_mut().insert("Cookie", cookie.parse().unwrap());
    assert!(tokio_tungstenite::connect_async(foreign).await.is_err());

    // The pane picker: the sessions, and a new tab opened with a one-minute ticket.
    let tree: Value = client
        .get(format!("{base}/s/{page}/nav"))
        .header("X-Fugue-Token", &session_token)
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(tree["tree"]["current"]["pane"], page.as_str());
    assert_eq!(tree["tree"]["sessions"][0]["tabs"][0]["panes"][0]["id"], page.as_str());
    // The page's own tree is that answer, but for the preferences, which it has beside it.
    let keys = |t: &Value| t.as_object().unwrap().keys().cloned().collect::<Vec<_>>();
    assert_eq!(keys(&first["tree"]), keys(&tree["tree"]).into_iter().filter(|k| k != "prefs").collect::<Vec<_>>());
    assert_eq!(first["tree"]["current"]["pane"], page.as_str());
    assert_eq!(first["tree"]["sessions"][0]["tabs"][0]["panes"][0]["id"], page.as_str());
    // The server's remote hosts, as the Mac app's sidebar lists them: names, never a token or
    // an address.
    assert_eq!(tree["tree"]["hosts"], json!([]));
    rpc(&state, "remote_hosts.add", json!({ "name": "devbox", "address": "http://127.0.0.1:9", "token": "secret-host-token" }));
    let with_host: Value = client
        .get(format!("{base}/s/{page}/nav"))
        .header("X-Fugue-Token", &session_token)
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let hosts = with_host["tree"]["hosts"].as_array().cloned().unwrap_or_default();
    assert_eq!(hosts.len(), 1, "{with_host}");
    assert_eq!(hosts[0]["name"], "devbox");
    assert_eq!(hosts[0]["kind"], "http");
    assert!(!with_host.to_string().contains("secret-host-token") && !with_host.to_string().contains("127.0.0.1:9"));
    let opened: Value = client
        .post(format!("{base}/s/{page}/nav"))
        .header("X-Fugue-Token", &session_token)
        .json(&json!({ "action": "newTab", "session": page_id(session["session_id"].as_str().unwrap()), "launch": "shell" }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(opened["ok"], true, "{opened}");
    let new_page = opened["pane"].as_str().unwrap().to_string();
    let ticket = opened["ticket"].as_str().unwrap();
    let next = client.get(format!("{base}/s/{new_page}?ticket={ticket}")).send().await.unwrap();
    assert_eq!(next.status(), 200);
    assert_eq!(page_var(&next.text().await.unwrap(), "NAV"), session_token, "the ticket continues the session");
    let reused = client.get(format!("{base}/s/{new_page}?ticket={ticket}")).send().await.unwrap();
    assert_eq!(reused.status(), 403);

    // A long answer goes compressed to a browser, which asks for it with every request.
    for _ in 0..4 {
        rpc(&state, "session.create", json!({ "command": ["/bin/cat"] }));
    }
    let packed = client
        .get(format!("{base}/s/{page}/nav"))
        .header("X-Fugue-Token", &session_token)
        .header("Accept-Encoding", "gzip, deflate, br")
        .send()
        .await
        .unwrap();
    assert_eq!((header(&packed, "content-encoding"), header(&packed, "content-type")), ("gzip".into(), "application/json; charset=utf-8".into()));
    assert!(packed.bytes().await.unwrap().starts_with(&[0x1f, 0x8b]));

    // The legacy control op (`fugue web …`).
    let cli = fugue_server::web_shell_rpc::cli_op(&state, Some("status"), None).unwrap();
    assert_eq!(cli["url"], url.as_str());
    assert!(fugue_server::web_shell_rpc::cli_op(&state, Some("qr"), None)
        .unwrap_err()
        .to_string()
        .starts_with("unsupported op on server"));

    // A restart: a new server on the same directory takes the same cookie (its grants are gone).
    drop(ws);
    state.shutdown_all();
    let (again, base2) = start(&dir).await;
    let session2 = rpc(&again, "session.create", json!({ "command": ["/bin/cat"] }));
    let block2 = first_block(&session2);
    let page2 = page_id(&block2);
    let entry = client.get(format!("{base2}/w")).header("Cookie", &cookie).send().await.unwrap();
    assert_eq!(entry.status(), 200, "the cookie alone opens the link after a restart, with the page itself");
    assert!(header(&entry, "set-cookie").contains(&session_token), "a fresh session is kept");
    let html = entry.text().await.unwrap();
    assert_eq!(page_address(&html), format!("/s/{page2}"), "under its terminal's address");
    assert_eq!(page_var(&html, "NAV"), session_token);
    assert_eq!(client.get(format!("{base2}/s/{page2}")).header("Cookie", &cookie).send().await.unwrap().status(), 200);
    let nav = client.get(format!("{base2}/s/{page2}/nav")).header("X-Fugue-Token", &session_token).send().await.unwrap();
    assert_eq!(nav.status(), 200);
    let mut ws = open_ws(&base2, &page2, &format!("?token={session_token}"), None).await.unwrap();
    ws.send(Message::Text(json!({ "type": "input", "data": "AFTER_RESTART\n" }).to_string().into()))
        .await
        .unwrap();
    read_until_output(&mut ws, "AFTER_RESTART").await;
    assert_eq!(rpc(&again, "webshell.status", json!({}))["url"], format!("{base2}/w?token={token}"));

    // A session older than a day is renewed on a `/w` visit.
    let old = web_shell::make_session_token(&token, chrono::Utc::now().timestamp() - 2 * 24 * 3600);
    let renewed = client.get(format!("{base2}/w")).header("Cookie", format!("fugue_wt_ws={old}")).send().await.unwrap();
    assert_eq!(renewed.status(), 200);
    let fresh = cookie_value(&header(&renewed, "set-cookie"));
    assert_ne!(fresh, old);
    assert_eq!(page_var(&renewed.text().await.unwrap(), "NAV"), fresh, "the page goes on with the new session");
    assert!(web_shell::verify_session_token(&fresh, &token, chrono::Utc::now().timestamp()).is_some());
    // Older than 30 days: refused.
    let expired = web_shell::make_session_token(&token, chrono::Utc::now().timestamp() - 31 * 24 * 3600);
    assert_eq!(client.get(format!("{base2}/w")).header("Cookie", format!("fugue_wt_ws={expired}")).send().await.unwrap().status(), 403);

    // Rotate: the open socket closes with 1008; the old link, cookie and token are refused
    // everywhere, with the Web Shell wording.
    let rotated = rpc(&again, "webshell.rotate", json!({}));
    assert_ne!(rotated["url"], format!("{base2}/w?token={token}"));
    assert_eq!(wait_close_code(&mut ws).await, Some(1008));
    assert_eq!(client.get(format!("{base2}/w?token={token}")).send().await.unwrap().status(), 403);
    assert_eq!(client.get(format!("{base2}/w")).header("Cookie", &cookie).send().await.unwrap().status(), 403);
    let page_after = client.get(format!("{base2}/s/{page2}")).header("Cookie", &cookie).send().await.unwrap();
    assert_eq!(page_after.status(), 403);
    assert!(page_after.text().await.unwrap().contains("Web Shell Link Invalid or Disabled"));
    let feishu_after = client.get(format!("{base2}/s/{page2}")).send().await.unwrap();
    assert!(feishu_after.text().await.unwrap().contains("Web Terminal Link Invalid or Expired"));
    assert!(open_ws(&base2, &page2, &format!("?token={session_token}"), None).await.is_err());
    let nav = client.get(format!("{base2}/s/{page2}/nav")).header("X-Fugue-Token", &session_token).send().await.unwrap();
    assert_eq!(nav.status(), 403);

    // Off: refused; on again: the same (rotated) token works again.
    let new_url = rotated["url"].as_str().unwrap().to_string();
    let entry = client.get(&new_url).send().await.unwrap();
    let new_cookie = format!("fugue_wt_ws={}", cookie_value(&header(&entry, "set-cookie")));
    let mut ws = open_ws(&base2, &page2, "", Some(&new_cookie)).await.unwrap();
    rpc(&again, "webshell.set_enabled", json!({ "enabled": false }));
    assert_eq!(wait_close_code(&mut ws).await, Some(1008));
    assert_eq!(client.get(&new_url).send().await.unwrap().status(), 403);
    assert_eq!(client.get(format!("{base2}/s/{page2}")).header("Cookie", &new_cookie).send().await.unwrap().status(), 403);
    assert!(rpc(&again, "webshell.status", json!({}))["url"].is_null());
    let on = rpc(&again, "webshell.set_enabled", json!({ "enabled": true }));
    assert_eq!(on["url"], new_url.as_str());
    assert_eq!(client.get(format!("{base2}/s/{page2}")).header("Cookie", &new_cookie).send().await.unwrap().status(), 200);

    again.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_mac_apps_token_is_adopted_once() {
    let dir = temp_dir();
    let (state, _base) = start(&dir).await;
    assert!(call(&state, "webshell.adopt_token", json!({ "token": "short", "enabled": true })).is_err());
    let app_token = "ab".repeat(24);
    let adopted = rpc(&state, "webshell.adopt_token", json!({ "token": app_token, "enabled": true }));
    assert_eq!(adopted["adopted"], true);
    assert_eq!(adopted["enabled"], true);
    assert!(adopted["url"].as_str().unwrap().ends_with(&format!("/w?token={app_token}")));
    let again = rpc(&state, "webshell.adopt_token", json!({ "token": "cd".repeat(24), "enabled": false }));
    assert_eq!(again["adopted"], false, "the server's own token wins");
    assert_eq!(again["enabled"], true);
    // A session the app's own web terminal issued with that token still verifies.
    let app_session = web_shell::make_session_token(&app_token, chrono::Utc::now().timestamp());
    let entry = http()
        .get(format!("{}/w", state.http_base_url().unwrap()))
        .header("Cookie", format!("fugue_wt_ws={app_session}"))
        .send()
        .await
        .unwrap();
    assert_eq!(entry.status(), 200);
    let appearance = rpc(&state, "webshell.set_appearance", json!({ "themes": [{ "id": "t1" }], "desktop_theme_id": "t1" }));
    assert_eq!(appearance["ok"], true);
    let saved: Value = serde_json::from_slice(&std::fs::read(dir.join("web-shell.json")).unwrap()).unwrap();
    assert_eq!(saved["appearance"]["desktop_theme_id"], "t1");
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_page_follows_the_grid_until_its_user_types_and_a_closed_terminal_ends_its_socket() {
    let dir = temp_dir();
    let (state, base) = start(&dir).await;
    let session = rpc(&state, "session.create", json!({ "command": ["/bin/cat"], "cols": 90, "rows": 30 }));
    let block = first_block(&session);
    let page = page_id(&block);
    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let entry = http().get(&url).send().await.unwrap();
    let token = cookie_value(&header(&entry, "set-cookie"));

    let bridge = Arc::clone(state.feishu().web_terminal().bridge());
    let snapshot = bridge.get_block(&block).unwrap();
    assert!(!bridge.trigger_tab_viewed(&snapshot));
    // Nothing else shows the terminal: the page takes the grid on connect and sizes the PTY.
    let mut ws = open_ws(&base, &page, &format!("?token={token}"), None).await.unwrap();
    let mut texts = Vec::new();
    while texts.len() < 3 {
        if let Some(Ok(Message::Text(t))) = ws.next().await {
            texts.push(t.to_string());
        }
    }
    assert_eq!(texts[2], r#"{"fugue":"wt.control","type":"grid_owner"}"#);
    assert!(bridge.trigger_tab_viewed(&snapshot), "reading a page protects it before typing");
    ws.send(Message::Text(json!({ "type": "resize", "cols": 120, "rows": 40 }).to_string().into())).await.unwrap();
    for _ in 0..100 {
        if rpc(&state, "block.inspect", json!({ "block_id": block }))["cols"] == 120 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert_eq!(rpc(&state, "block.inspect", json!({ "block_id": block }))["rows"], 40);

    // Another client resizes it (the Mac app's user): the page follows that size...
    rpc(&state, "block.resize", json!({ "block_id": block, "cols": 100, "rows": 33 }));
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    loop {
        let msg = tokio::time::timeout_at(deadline, ws.next()).await.unwrap().unwrap().unwrap();
        if let Message::Text(t) = msg {
            if t.contains(r#""type":"grid_pin","cols":100,"rows":33"#) {
                break;
            }
        }
    }
    // ...and its own resizes no longer apply, until its user types.
    ws.send(Message::Text(json!({ "type": "resize", "cols": 70, "rows": 20 }).to_string().into())).await.unwrap();
    // An automatic terminal reply is not typing.
    ws.send(Message::Text(json!({ "type": "input", "data": "\u{1b}[?1;2c" }).to_string().into())).await.unwrap();
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(rpc(&state, "block.inspect", json!({ "block_id": block }))["cols"], 100);
    ws.send(Message::Text(json!({ "type": "input", "data": "x" }).to_string().into())).await.unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    loop {
        let msg = tokio::time::timeout_at(deadline, ws.next()).await.unwrap().unwrap().unwrap();
        if let Message::Text(t) = msg {
            if t.contains("grid_owner") {
                break;
            }
        }
    }

    // The terminal closes: the page is told it is gone.
    rpc(&state, "block.close", json!({ "block_id": block }));
    assert_eq!(wait_close_code(&mut ws).await, Some(4410));
    tokio::time::timeout(Duration::from_secs(2), async {
        while bridge.trigger_tab_viewed(&snapshot) {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }).await.unwrap();
    // A permanent session asking for it again goes back to the link.
    let gone = http().get(format!("{base}/s/{page}")).header("Cookie", format!("fugue_wt_ws={token}")).send().await.unwrap();
    assert_eq!(gone.status(), 302);
    assert_eq!(header(&gone, "location"), "/w");
    // With nothing left open, the link starts a terminal.
    let fresh = http().get(&url).send().await.unwrap();
    assert_eq!(fresh.status(), 302);
    assert!(header(&fresh, "location").starts_with("/s/"));
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_deck_view_protects_only_the_selected_conversation_alongside_the_terminal() {
    let dir = temp_dir();
    let (state, base) = start(&dir).await;
    let bridge = state.feishu().web_terminal().bridge().clone();
    let pane = || {
        let id = first_block(&rpc(&state, "session.create", json!({ "command": ["/bin/cat"] })));
        bridge.get_block(&id).unwrap()
    };
    let (a, b, c) = (pane(), pane(), pane());
    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_owned();
    let entry = http().get(&url).send().await.unwrap();
    let token = cookie_value(&header(&entry, "set-cookie"));
    let mut ws = open_ws(&base, &page_id(&a.block_id), &format!("?token={token}"), None).await.unwrap();
    wait_text(&mut ws, "grid_owner").await;
    let viewed = || [&a, &b, &c].map(|block| bridge.trigger_tab_viewed(block));
    assert_eq!(viewed(), [true, false, false]);
    let second = page_id(&b.block_id);
    let third = page_id(&c.block_id);
    // HTTP reads (including prefetch) never stand in for a visible conversation.
    nav_post(&base, &page_id(&a.block_id), &token, json!({"action":"deckTranscript", "pane":third})).await;
    assert_eq!(viewed(), [true, false, false]);
    for (selected, expected) in [
        (Some(&second), [true, true, false]),
        (Some(&third), [true, false, true]),
        (None, [true, false, false]),
        (Some(&second), [true, true, false]),
    ] {
        let view = json!({"type":"deck_view", "pane":selected});
        ws.send(Message::Text(view.to_string().into())).await.unwrap();
        // The pong is ordered after processing the view on this socket.
        ws.send(Message::Text(r#"{"type":"ping"}"#.into())).await.unwrap();
        wait_text(&mut ws, "pong").await;
        assert_eq!(viewed(), expected);
    }
    assert!(bridge.block_last_user_input_ms(&b.block_id).is_none());
    ws.close(None).await.unwrap();
    tokio::time::timeout(Duration::from_secs(2), async {
        while viewed() != [false; 3] {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }).await.unwrap();
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

/// What a program draws in one write (an Ink app such as Cursor's agent erases its last frame and
/// writes the next in one go) reaches the page in one message: the terminal hands it over in 1 KiB
/// pieces on macOS, and a page that got them as messages of their own drew the frame half done
/// whenever they straddled one of its animation frames.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_programs_single_write_reaches_the_page_in_one_message() {
    let dir = temp_dir();
    let frame_file = dir.join("frame.txt");
    let mut frame = String::from("<<FRAME-START>>\n");
    for k in 0..200 {
        frame.push_str(&format!("\u{1b}[2K\u{1b}[1Aline {k:03} {}\n", "x".repeat(180)));
    }
    frame.push_str("<<FRAME-END>>\n");
    std::fs::write(&frame_file, &frame).unwrap();
    let (state, base) = start(&dir).await;
    let script = format!("read x; cat '{}'; read y", frame_file.display());
    let session = rpc(&state, "session.create", json!({ "command": ["/bin/sh", "-c", script], "cols": 200, "rows": 50 }));
    let block = first_block(&session);
    let page = page_id(&block);
    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let entry = http().get(&url).send().await.unwrap();
    let token = cookie_value(&header(&entry, "set-cookie"));
    let mut ws = open_ws(&base, &page, &format!("?token={token}"), None).await.unwrap();
    wait_text(&mut ws, "grid_owner").await;
    // The snapshot first, then the frame.
    tokio::time::sleep(Duration::from_millis(300)).await;
    ws.send(Message::Text(json!({ "type": "input", "data": "go\r" }).to_string().into())).await.unwrap();
    let mut messages: Vec<Vec<u8>> = Vec::new();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        let msg = tokio::time::timeout_at(deadline, ws.next()).await.expect("the frame never came").unwrap().unwrap();
        if let Message::Binary(b) = msg {
            let done = String::from_utf8_lossy(&b).contains("<<FRAME-END>>");
            messages.push(b.to_vec());
            if done {
                break;
            }
        }
    }
    let start_at = messages.iter().position(|m| String::from_utf8_lossy(m).contains("<<FRAME-START>>")).expect("no frame start");
    // One message (39 of 1 KiB each before, on macOS); a loaded machine may pause the server's
    // reader once in a while.
    let pieces = messages.len() - start_at;
    assert!(pieces <= 2, "the frame ({} bytes) came in {pieces} messages", frame.len());
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

/// A POST to the pane picker: status and body.
async fn nav_post(base: &str, page: &str, token: &str, body: Value) -> (u16, Value) {
    let resp = http()
        .post(format!("{base}/s/{page}/nav"))
        .header("X-Fugue-Token", token)
        .json(&body)
        .send()
        .await
        .unwrap();
    let status = resp.status().as_u16();
    (status, resp.json().await.unwrap_or(Value::Null))
}

async fn nav_tab(base: &str, page: &str, token: &str) -> Value {
    let tree: Value = http()
        .get(format!("{base}/s/{page}/nav"))
        .header("X-Fugue-Token", token)
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    tree["tree"]["sessions"][0]["tabs"][0].clone()
}

/// Reads text frames until one contains `needle`.
async fn wait_text(ws: &mut Ws, needle: &str) -> String {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    loop {
        let msg = tokio::time::timeout_at(deadline, ws.next())
            .await
            .unwrap_or_else(|_| panic!("no text frame with {needle}"))
            .unwrap()
            .unwrap();
        if let Message::Text(t) = msg {
            if t.contains(needle) {
                return t.to_string();
            }
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_pane_picker_zooms_resizes_balances_and_closes_other_panes_and_pages_hear_of_it() {
    let dir = temp_dir();
    let (state, base) = start(&dir).await;
    let session = rpc(&state, "session.create", json!({ "command": ["/bin/cat"] }));
    let block = first_block(&session);
    let page = page_id(&block);
    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let token = cookie_value(&header(&http().get(&url).send().await.unwrap(), "set-cookie"));
    let mut ws = open_ws(&base, &page, &format!("?token={token}"), None).await.unwrap();
    wait_text(&mut ws, "grid_").await;

    // A tab's only pane cannot zoom.
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "zoomPane", "pane": page })).await;
    assert_eq!((status, body["error"].as_str()), (409, Some("zoom")), "{body}");

    // Split Left: the new pane goes first, and the page hears of it.
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "splitPane", "pane": page, "direction": "left" })).await;
    assert_eq!(status, 200, "{body}");
    let left = body["focusPane"].as_str().unwrap().to_string();
    wait_text(&mut ws, r#""type":"nav""#).await;
    let tab = nav_tab(&base, &page, &token).await;
    assert_eq!(tab["layout"]["axis"], "columns");
    assert_eq!(tab["layout"]["first"]["pane"], left.as_str());
    assert_eq!(tab["layout"]["second"]["pane"], page.as_str());
    // Split Up on the right pane: a rows split with the new pane on top.
    let (_, body) = nav_post(&base, &page, &token, json!({ "action": "splitPane", "pane": page, "direction": "up" })).await;
    let top = body["focusPane"].as_str().unwrap().to_string();
    let tab = nav_tab(&base, &page, &token).await;
    assert_eq!(tab["layout"]["second"]["axis"], "rows");
    assert_eq!(tab["layout"]["second"]["first"]["pane"], top.as_str());
    let (status, _) = nav_post(&base, &page, &token, json!({ "action": "splitPane", "pane": page, "direction": "sideways" })).await;
    assert_eq!(status, 400);

    // Zoom is the window's: the tree and the server's window show it; toggling restores it.
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "zoomPane", "pane": top })).await;
    assert_eq!(status, 200, "{body}");
    wait_text(&mut ws, r#""type":"nav""#).await;
    assert_eq!(nav_tab(&base, &page, &token).await["zoomed"], top.as_str());
    let window = &rpc(&state, "session.view", json!({ "session_id": session["session_id"] }))["windows"][0];
    assert_eq!(page_id(window["zoomed_block_id"].as_str().unwrap()), top);
    // Zoomed from another client (the Mac app): the tree follows.
    rpc(&state, "block.zoom", json!({ "block_id": block, "zoom": true }));
    assert_eq!(nav_tab(&base, &page, &token).await["zoomed"], page.as_str());
    nav_post(&base, &page, &token, json!({ "action": "zoomPane", "pane": page, "enabled": false })).await;
    assert!(nav_tab(&base, &page, &token).await.get("zoomed").is_none());

    // A divider dragged in the page keeps its ratio on the server, for the app and other pages.
    let outer = nav_tab(&base, &page, &token).await["layout"]["id"].as_str().unwrap().to_string();
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "resizeDivider", "divider": outer, "ratio": 0.3 })).await;
    assert_eq!(status, 200, "{body}");
    let ratio = nav_tab(&base, &page, &token).await["layout"]["ratio"].as_f64().unwrap();
    assert!((ratio - 0.3).abs() < 1e-9, "{ratio}");
    let (status, _) = nav_post(&base, &page, &token, json!({ "action": "resizeDivider", "divider": "no-such-split", "ratio": 0.3 })).await;
    assert_eq!(status, 409);
    let (status, _) = nav_post(&base, &page, &token, json!({ "action": "resizeDivider", "divider": outer, "ratio": 1.5 })).await;
    assert_eq!(status, 400);

    // Balance Splits: a | (top / page) has one column on each side and evens out.
    let tab_id = nav_tab(&base, &page, &token).await["id"].as_str().unwrap().to_string();
    let (status, _) = nav_post(&base, &page, &token, json!({ "action": "balance", "tab": tab_id })).await;
    assert_eq!(status, 200);
    let ratio = nav_tab(&base, &page, &token).await["layout"]["ratio"].as_f64().unwrap();
    assert!((ratio - 0.5).abs() < 1e-9, "{ratio}");

    // A program that exits stays as a pane that says so (the app's "Exited N").
    let exited = rpc(&state, "block.split", json!({ "block_id": block, "direction": "down", "command": ["/bin/sh", "-c", "exit 3"] }));
    let exited_page = page_id(exited["block_id"].as_str().unwrap());
    let mut code = Value::Null;
    for _ in 0..100 {
        let tab = nav_tab(&base, &page, &token).await;
        if let Some(pane) = tab["panes"].as_array().unwrap().iter().find(|p| p["id"] == exited_page.as_str()) {
            code = pane["exited"].clone();
            if !code.is_null() {
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(code, 3);
    assert!(open_ws(&base, &exited_page, &format!("?token={token}"), None).await.is_ok(), "an owner page shows an exited pane");

    // The desktop's theme reaches open pages at once.
    rpc(&state, "webshell.set_appearance", json!({ "themes": [{ "id": "t-light" }], "desktop_theme_id": "t-light" }));
    let theme: Value = serde_json::from_str(&wait_text(&mut ws, r#""type":"theme""#).await).unwrap();
    assert_eq!(theme, json!({ "fugue": "wt.control", "type": "theme", "id": "t-light" }));

    // Close Other Panes, kept the left shell: `cat` in the page's own pane asks first; then only
    // the left pane is left, and the page (whose pane closed) is sent to it.
    // A pane spawned just before can still show the test binary's own name until its exec lands
    // (fork before exec): ask again until it does. Asking without `confirm` closes nothing.
    let me = std::env::current_exe().unwrap().file_name().unwrap().to_string_lossy().into_owned();
    let (mut status, mut body) = (0u16, Value::Null);
    for _ in 0..100 {
        (status, body) = nav_post(&base, &page, &token, json!({ "action": "closeOtherPanes", "pane": left })).await;
        let spawning = body["confirm"]["programs"].as_array().is_some_and(|p| p.iter().any(|p| p["name"] == me.as_str()));
        if !spawning {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!((status, body["error"].as_str()), (409, Some("confirm")), "{body}");
    assert_eq!(body["confirm"]["programs"][0]["name"], "cat", "{body}");
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "closeOtherPanes", "pane": left, "confirm": true })).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(body["pane"], left.as_str());
    let tab = nav_tab(&base, &left, &token).await;
    assert_eq!(tab["panes"].as_array().unwrap().len(), 1, "{tab}");
    assert_eq!(wait_close_code(&mut ws).await, Some(4410));
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn page_splits_and_closes_autobalance_unless_the_preference_is_off() {
    let dir = temp_dir();
    let (state, base) = start(&dir).await;
    let session = rpc(&state, "session.create", json!({ "command": ["/bin/cat"] }));
    let page = page_id(&first_block(&session));
    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let token = cookie_value(&header(&http().get(&url).send().await.unwrap(), "set-cookie"));
    let ratio = |layout: &Value| layout["ratio"].as_f64().unwrap();

    // The app's default: page | b | c share the width (the outer split gives a third to `page`).
    let (_, body) = nav_post(&base, &page, &token, json!({ "action": "splitPane", "pane": page, "direction": "right" })).await;
    let b = body["focusPane"].as_str().unwrap().to_string();
    nav_post(&base, &page, &token, json!({ "action": "splitPane", "pane": b, "direction": "right" })).await;
    let layout = nav_tab(&base, &page, &token).await["layout"].clone();
    assert!((ratio(&layout) - 1.0 / 3.0).abs() < 1e-9, "{layout}");
    // Closing a pane balances what is left.
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "closePane", "pane": b, "confirm": true })).await;
    assert_eq!(status, 200, "{body}");
    let layout = nav_tab(&base, &page, &token).await["layout"].clone();
    assert!((ratio(&layout) - 0.5).abs() < 1e-9, "{layout}");

    // Off (here from a page; the Mac app pushes it the same way): a split halves only its pane.
    let (status, _) = nav_post(&base, &page, &token, json!({ "action": "setPrefs", "changes": { "autobalance": false } })).await;
    assert_eq!(status, 200);
    let tab = nav_tab(&base, &page, &token).await;
    let last = tab["layout"]["second"]["pane"].as_str().unwrap().to_string();
    nav_post(&base, &page, &token, json!({ "action": "splitPane", "pane": last, "direction": "right" })).await;
    let layout = nav_tab(&base, &page, &token).await["layout"].clone();
    assert!((ratio(&layout) - 0.5).abs() < 1e-9, "{layout}");
    assert!((ratio(&layout["second"]) - 0.5).abs() < 1e-9, "{layout}");
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn ratios_follow_the_split_ids_a_client_chose() {
    let dir = temp_dir();
    let (state, _base) = start(&dir).await;
    let session = rpc(&state, "session.create", json!({ "command": ["/bin/cat"] }));
    let block = first_block(&session);
    // The Mac app names its divider; a reused id is replaced.
    rpc(&state, "block.split", json!({ "block_id": block, "direction": "right", "command": ["/bin/cat"], "split_id": "D1" }));
    rpc(&state, "block.split", json!({ "block_id": block, "direction": "right", "command": ["/bin/cat"], "split_id": "D1" }));
    let view = rpc(&state, "session.view", json!({ "session_id": session["session_id"] }));
    let layout = &view["windows"][0]["layout"];
    assert_eq!(layout["split_id"], "D1");
    assert_ne!(layout["first"]["split_id"], "D1");
    let inner = layout["first"]["split_id"].as_str().unwrap().to_string();
    let found = rpc(&state, "window.set_ratios", json!({ "ratios": { "D1": 0.7, inner.clone(): 0.25, "gone": 0.5 } }));
    assert_eq!(found["found"], 2);
    let view = rpc(&state, "session.view", json!({ "session_id": session["session_id"] }));
    assert_eq!(view["windows"][0]["layout"]["ratio"], 0.7);
    assert_eq!(view["windows"][0]["layout"]["first"]["ratio"], 0.25);
    let window = view["windows"][0]["window_id"].as_str().unwrap().to_string();
    assert_eq!(rpc(&state, "window.balance", json!({ "window_id": window }))["changed"], true);
    let view = rpc(&state, "session.view", json!({ "session_id": session["session_id"] }));
    let ratio = view["windows"][0]["layout"]["ratio"].as_f64().unwrap();
    assert!((ratio - 2.0 / 3.0).abs() < 1e-9, "{ratio}");
    assert_eq!(rpc(&state, "window.balance", json!({ "window_id": window }))["changed"], false);
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_exited_terminal_shows_its_last_screen_and_reloading_it_never_loops() {
    let dir = temp_dir();
    let (state, base) = start(&dir).await;
    let session = rpc(&state, "session.create", json!({ "command": ["/bin/sh", "-c", "read line; echo bye-$line; exit 3"] }));
    let block = first_block(&session);
    let page = page_id(&block);
    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let entry = http().get(&url).send().await.unwrap();
    assert_eq!(header(&entry, "location"), format!("/s/{page}"));
    let token = cookie_value(&header(&entry, "set-cookie"));
    let cookie = format!("fugue_wt_ws={token}");

    // The program ends while the page is open: the page is told, once, and the socket stays.
    let mut ws = open_ws(&base, &page, &format!("?token={token}"), None).await.unwrap();
    ws.send(Message::Text(json!({ "type": "input", "data": "now\r" }).to_string().into())).await.unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        let msg = tokio::time::timeout_at(deadline, ws.next()).await.expect("no exited message").unwrap().unwrap();
        if let Message::Text(t) = msg {
            if t.contains(r#""type":"exited""#) {
                assert_eq!(t.to_string(), r#"{"fugue":"wt.control","type":"exited","code":3}"#);
                break;
            }
        }
    }
    drop(ws);

    // Its page's tab list says the page's own terminal exited (it is not one of the running ones).
    let tree: Value = http()
        .get(format!("{base}/s/{page}/nav"))
        .header("X-Fugue-Token", &token)
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(tree["tree"]["current"]["pane"], page.as_str());
    assert_eq!(tree["tree"]["current"]["exited"], 3);

    // Reloading that page shows it (its last screen, and `exited` again), not a redirect.
    let reload = http().get(format!("{base}/s/{page}")).header("Cookie", &cookie).send().await.unwrap();
    assert_eq!(reload.status(), 200);
    let mut ws = open_ws(&base, &page, &format!("?token={token}"), None).await.unwrap();
    let texts = read_until_output(&mut ws, "bye-now").await;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    let mut told = texts.iter().any(|t| t.contains(r#""type":"exited""#));
    while !told {
        if let Message::Text(t) = tokio::time::timeout_at(deadline, ws.next()).await.expect("not told it exited").unwrap().unwrap() {
            told = t.contains(r#""type":"exited","code":3"#);
        }
    }
    // Typing into it reaches nothing (and breaks nothing).
    ws.send(Message::Text(json!({ "type": "input", "data": "x" }).to_string().into())).await.unwrap();
    ws.send(Message::Text(json!({ "type": "resize", "cols": 50, "rows": 10 }).to_string().into())).await.unwrap();
    drop(ws);

    // The link never sends the page back to the exited terminal: its only window has none
    // running, so it starts a terminal (before the fix: /w -> /s/<exited> -> /w -> ...).
    let again = http().get(format!("{base}/w")).header("Cookie", &cookie).send().await.unwrap();
    assert_eq!(again.status(), 200);
    let address = page_address(&again.text().await.unwrap());
    assert!(address.starts_with("/s/") && address != format!("/s/{page}"), "{address}");
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

async fn nav_tree(base: &str, page: &str, token: &str) -> Value {
    let tree: Value = http()
        .get(format!("{base}/s/{page}/nav"))
        .header("X-Fugue-Token", token)
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    tree["tree"].clone()
}

fn session_named<'a>(tree: &'a Value, name: &str) -> &'a Value {
    tree["sessions"].as_array().unwrap().iter().find(|s| s["name"] == name).unwrap_or_else(|| panic!("no session {name}: {tree}"))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_pane_picker_names_mutes_and_moves_tabs_panes_and_sessions() {
    let dir = temp_dir();
    let (state, base) = start(&dir).await;
    let session = rpc(&state, "session.create", json!({ "label": "First" }));
    let block = first_block(&session);
    let page = page_id(&block);
    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let token = cookie_value(&header(&http().get(&url).send().await.unwrap(), "set-cookie"));
    let ok = |status: u16, body: &Value| assert_eq!(status, 200, "{body}");

    // The switcher's Create "Second": a session with that name; bad names are refused.
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "newSession", "name": "  Second " })).await;
    ok(status, &body);
    let tree = nav_tree(&base, &page, &token).await;
    let second = session_named(&tree, "Second")["id"].as_str().unwrap().to_string();
    let (status, _) = nav_post(&base, &page, &token, json!({ "action": "newSession", "name": "x".repeat(129) })).await;
    assert_eq!(status, 400);

    // Rename Session / Tab / Pane; an empty tab name gives the title back, an empty session
    // name is refused.
    let first = session_named(&tree, "First")["id"].as_str().unwrap().to_string();
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "renameSession", "session": first, "name": "Alpha" })).await;
    ok(status, &body);
    let (status, _) = nav_post(&base, &page, &token, json!({ "action": "renameSession", "session": first, "name": " " })).await;
    assert_eq!(status, 400);
    let tab = session_named(&nav_tree(&base, &page, &token).await, "Alpha")["tabs"][0].clone();
    let tab_id = tab["id"].as_str().unwrap().to_string();
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "renameTab", "tab": tab_id, "name": "Build" })).await;
    ok(status, &body);
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "renamePane", "pane": page, "name": "logs" })).await;
    ok(status, &body);
    let tab = session_named(&nav_tree(&base, &page, &token).await, "Alpha")["tabs"][0].clone();
    assert_eq!((tab["title"].as_str(), tab["labelled"].as_bool()), (Some("Build"), Some(true)), "{tab}");
    assert_eq!(tab["panes"][0]["title"], "logs", "{tab}");
    nav_post(&base, &page, &token, json!({ "action": "renameTab", "tab": tab_id, "name": "" })).await;
    let tab = session_named(&nav_tree(&base, &page, &token).await, "Alpha")["tabs"][0].clone();
    assert_eq!(tab["labelled"], false, "{tab}");
    let (status, _) = nav_post(&base, &page, &token, json!({ "action": "renameTab", "tab": "no-such-tab", "name": "x" })).await;
    assert_eq!(status, 409);

    // Mute Tab toggles; the tree says so, and the server's window too.
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "muteTab", "tab": tab_id })).await;
    assert_eq!((status, body["muted"].as_bool()), (200, Some(true)), "{body}");
    assert_eq!(nav_tab(&base, &page, &token).await["muted"], true);
    nav_post(&base, &page, &token, json!({ "action": "muteTab", "tab": tab_id })).await;
    assert!(nav_tab(&base, &page, &token).await.get("muted").is_none());

    // Move Tab Up / Down: a second tab in Alpha goes first.
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "newTab", "session": first })).await;
    ok(status, &body);
    let alpha = session_named(&nav_tree(&base, &page, &token).await, "Alpha").clone();
    let other = alpha["tabs"][1]["id"].as_str().unwrap().to_string();
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "moveTab", "tab": other, "index": 0 })).await;
    ok(status, &body);
    let alpha = session_named(&nav_tree(&base, &page, &token).await, "Alpha").clone();
    assert_eq!(alpha["tabs"][0]["id"], other.as_str(), "{alpha}");
    // Move Tab to ▸ Second, first there; then to a new session.
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "moveTab", "tab": other, "session": second, "index": 0 })).await;
    assert_eq!((status, body["session"].as_str()), (200, Some(second.as_str())), "{body}");
    let tree = nav_tree(&base, &page, &token).await;
    assert_eq!(session_named(&tree, "Second")["tabs"][0]["id"], other.as_str(), "{tree}");
    assert_eq!(session_named(&tree, "Alpha")["tabs"].as_array().unwrap().len(), 1);
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "moveTab", "tab": tab_id, "newSession": true })).await;
    assert_eq!((status, body["error"].as_str()), (409, Some("last")), "a session's only tab stays: {body}");
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "moveTab", "tab": other, "newSession": true })).await;
    ok(status, &body);
    let tree = nav_tree(&base, &page, &token).await;
    assert_eq!(tree["sessions"].as_array().unwrap().len(), 3, "{tree}");

    // Move Session: Second goes to the top.
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "moveSession", "session": second, "index": 0 })).await;
    ok(status, &body);
    assert_eq!(nav_tree(&base, &page, &token).await["sessions"][0]["id"], second.as_str());
    let (status, _) = nav_post(&base, &page, &token, json!({ "action": "moveSession", "session": second })).await;
    assert_eq!(status, 400);

    // A pane dragged onto an edge, then onto the middle (swap).
    let (_, body) = nav_post(&base, &page, &token, json!({ "action": "splitPane", "pane": page, "direction": "right" })).await;
    let right = body["focusPane"].as_str().unwrap().to_string();
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "movePane", "pane": right, "target": page, "edge": "up" })).await;
    assert_eq!((status, body["focusPane"].as_str()), (200, Some(right.as_str())), "{body}");
    let alpha = session_named(&nav_tree(&base, &page, &token).await, "Alpha").clone();
    let layout = &alpha["tabs"][0]["layout"];
    assert_eq!((layout["axis"].as_str(), layout["first"]["pane"].as_str(), layout["second"]["pane"].as_str()), (Some("rows"), Some(right.as_str()), Some(page.as_str())), "{layout}");
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "movePane", "pane": right, "target": page, "edge": "swap" })).await;
    ok(status, &body);
    let alpha = session_named(&nav_tree(&base, &page, &token).await, "Alpha").clone();
    assert_eq!(alpha["tabs"][0]["layout"]["first"]["pane"], page.as_str());
    let (status, _) = nav_post(&base, &page, &token, json!({ "action": "movePane", "pane": right, "target": right, "edge": "left" })).await;
    assert_eq!(status, 400);
    let (status, _) = nav_post(&base, &page, &token, json!({ "action": "movePane", "pane": right, "target": page, "edge": "diagonal" })).await;
    assert_eq!(status, 400);
    // The same move for other clients (`block.move`).
    rpc(&state, "block.move", json!({ "block_id": block, "target_block_id": format!("block:{}", right.to_uppercase()), "direction": "right" }));
    let alpha = session_named(&nav_tree(&base, &page, &token).await, "Alpha").clone();
    assert_eq!(alpha["tabs"][0]["layout"]["axis"], "columns");
    assert_eq!(alpha["tabs"][0]["layout"]["second"]["pane"], page.as_str());

    // What the Activity view and hover card read: the phase, since when, the message; and the
    // tab each session shows.
    rpc(&state, "block.report_activity", json!({ "block_id": block, "source": "app_server", "provider": "codex", "thread_id": "t1",
        "phase": "blocked", "blocked_kind": "approval", "message": "Approve running tests?", "lease_ms": 600000 }));
    let alpha = session_named(&nav_tree(&base, &page, &token).await, "Alpha").clone();
    let pane = alpha["tabs"][0]["panes"].as_array().unwrap().iter().find(|p| p["id"] == page.as_str()).unwrap().clone();
    assert_eq!((pane["activity"].as_str(), pane["message"].as_str()), (Some("blocked"), Some("Approve running tests?")), "{pane}");
    assert!(pane["since"].as_i64().unwrap_or(0) > 0, "{pane}");
    assert_eq!(alpha["active"], alpha["tabs"][0]["id"], "{alpha}");

    // Copy Web Shell Link: the permanent link at the pane, for a page of the permanent Web Shell.
    let tree = nav_tree(&base, &page, &token).await;
    assert_eq!(tree["webShellLink"], true);
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "webShellLink", "pane": right })).await;
    ok(status, &body);
    let link = body["link"].as_str().unwrap();
    assert!(link.starts_with("/w?token=") && link.ends_with(&format!("&pane={right}")), "{link}");
    let resp = http().get(format!("{base}{link}")).send().await.unwrap();
    assert_eq!(header(&resp, "location"), format!("/s/{right}"));
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_page_is_answered_pong_and_an_exited_tab_is_badged_and_opens() {
    let dir = temp_dir();
    let (state, base) = start(&dir).await;
    let session = rpc(&state, "session.create", json!({ "command": ["/bin/sh"] }));
    let shell = first_block(&session);
    let sid = session["session_id"].as_str().unwrap().to_string();
    let tab = rpc(&state, "window.new", json!({ "session_id": sid, "command": ["/bin/sh", "-c", "echo finished; exit 4"] }));
    let done = tab["block_id"].as_str().unwrap().to_string();
    let page = page_id(&shell);
    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let entry = http().get(&url).send().await.unwrap();
    let token = cookie_value(&header(&entry, "set-cookie"));

    // A ping is answered with a pong, on a live terminal's socket and on an exited one's.
    let mut ws = open_ws(&base, &page, &format!("?token={token}"), None).await.unwrap();
    ws.send(Message::Text(r#"{"type":"ping"}"#.into())).await.unwrap();
    assert_eq!(wait_text(&mut ws, r#""type":"pong""#).await, r#"{"fugue":"wt.control","type":"pong"}"#);
    drop(ws);

    // The tab whose only program ended carries `exited` (the phone badges it); the live one does not.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    let tabs = loop {
        let tree = nav_tree(&base, &page, &token).await;
        let tabs = tree["sessions"][0]["tabs"].as_array().unwrap().clone();
        if tabs.iter().any(|t| t["exited"] == 4) {
            break tabs;
        }
        assert!(tokio::time::Instant::now() < deadline, "the tab never showed as exited: {tree}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    let gone = tabs.iter().find(|t| t["exited"] == 4).unwrap();
    assert_eq!(gone["panes"][0]["exited"], 4);
    assert_eq!(gone["panes"][0]["id"], page_id(&done).as_str());
    let live = tabs.iter().find(|t| t["panes"][0]["id"] == page.as_str()).unwrap();
    assert!(live.get("exited").is_none(), "{live}");
    // The home folder comes along, for `~/…` paths.
    assert_eq!(nav_tree(&base, &page, &token).await["home"], std::env::var("HOME").unwrap().as_str());

    // Opening it is allowed (its page shows the last screen), and its socket answers pings too.
    let (status, opened) = nav_post(&base, &page, &token, json!({ "action": "open", "pane": page_id(&done) })).await;
    assert_eq!(status, 200, "{opened}");
    assert_eq!(opened["pane"], page_id(&done).as_str());
    assert!(opened["ticket"].as_str().is_some_and(|t| !t.is_empty()), "{opened}");
    let mut ws = open_ws(&base, &page_id(&done), &format!("?token={token}"), None).await.unwrap();
    read_until_output(&mut ws, "finished").await;
    ws.send(Message::Text(r#"{"type":"ping"}"#.into())).await.unwrap();
    wait_text(&mut ws, r#""type":"pong""#).await;
    drop(ws);
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

/// The page as a browser with the Web Shell cookie gets it: its `<html lang>`.
async fn page_lang(base: &str, page: &str, token: &str) -> String {
    let html = http()
        .get(format!("{base}/s/{page}"))
        .header("Cookie", format!("fugue_wt_ws={token}"))
        .header("Accept-Language", "en-US,en;q=0.9")
        .send()
        .await
        .unwrap()
        .text()
        .await
        .unwrap();
    let start = html.find("<html lang=\"").unwrap() + "<html lang=\"".len();
    html[start..start + html[start..].find('"').unwrap()].to_string()
}

fn pane_path(tree: &Value, pane: &str) -> String {
    tree["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .flat_map(|s| s["tabs"].as_array().unwrap().iter())
        .flat_map(|t| t["panes"].as_array().unwrap().iter())
        .find(|p| p["id"] == pane)
        .unwrap_or_else(|| panic!("no pane {pane}: {tree}"))["path"]
        .as_str()
        .unwrap_or("")
        .to_string()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_page_keeps_its_prefs_on_the_server_lists_folders_and_opens_tabs_in_them() {
    let dir = temp_dir();
    let (state, base) = start(&dir).await;
    let session = rpc(&state, "session.create", json!({ "command": ["/bin/cat"] }));
    let block = first_block(&session);
    let page = page_id(&block);
    let session_page = page_id(session["session_id"].as_str().unwrap());
    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let token = cookie_value(&header(&http().get(&url).send().await.unwrap(), "set-cookie"));

    // The Mac app's settings are the desktop layer: only keys the page has, valid values.
    assert_eq!(rpc(&state, "webshell.get_prefs", json!({})), json!({ "rev": 0, "early": "notify", "desktop": {}, "web": {} }));
    rpc(&state, "webshell.set_appearance", json!({ "themes": [], "desktop_theme_id": "merino-dark",
        "defaults": { "fontSize": 14, "language": "zh-Hans", "cursorStyle": "beam", "bogus": 1 } }));
    let prefs = rpc(&state, "webshell.get_prefs", json!({}));
    assert_eq!(prefs, json!({ "rev": 1, "early": "notify", "desktop": { "fontSize": 14, "language": "zh-Hans" }, "web": {} }));
    // The desktop's language picks the page's, over the browser's.
    assert_eq!(page_lang(&base, &page, &token).await, "zh-CN");

    // A page changes one; every open page hears the new state.
    let mut ws = open_ws(&base, &page, &format!("?token={token}"), None).await.unwrap();
    wait_text(&mut ws, "grid_").await;
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "setPrefs", "changes": { "cursorStyle": "bar", "language": "en" } })).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(body["prefs"], json!({ "rev": 2, "early": "notify", "desktop": { "fontSize": 14, "language": "zh-Hans" }, "web": { "cursorStyle": "bar", "language": "en" } }));
    let pushed: Value = serde_json::from_str(&wait_text(&mut ws, r#""type":"prefs""#).await).unwrap();
    assert_eq!((pushed["rev"].as_u64(), pushed["web"]["cursorStyle"].as_str()), (Some(2), Some("bar")), "{pushed}");
    assert_eq!(page_lang(&base, &page, &token).await, "en", "the web's language wins");
    // All or nothing: the first bad key is named and nothing changes.
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "setPrefs", "changes": { "fontSize": 100, "paneStyle": "compact" } })).await;
    assert_eq!((status, body), (400, json!({ "ok": false, "error": "invalid", "key": "fontSize" })));
    let tree = nav_tree(&base, &page, &token).await;
    assert_eq!(tree["prefs"], rpc(&state, "webshell.get_prefs", json!({})));
    assert_eq!(tree["prefs"]["rev"], 2);
    // The same over RPC; null goes back to the desktop's.
    assert!(call(&state, "webshell.set_prefs", json!({ "changes": { "tabStyle": "below" } })).is_err());
    let prefs = rpc(&state, "webshell.set_prefs", json!({ "changes": { "language": null } }));
    assert_eq!(prefs["web"], json!({ "cursorStyle": "bar" }));
    assert_eq!(page_lang(&base, &page, &token).await, "zh-CN");
    // Kept in web-shell.json.
    let saved: Value = serde_json::from_slice(&std::fs::read(dir.join("web-shell.json")).unwrap()).unwrap();
    assert_eq!(saved["prefs"]["values"], json!({ "cursorStyle": "bar" }));

    // Go to Directory: folders only, sorted as Finder does, hidden ones on a `.` prefix.
    let folders = std::fs::canonicalize(&dir).unwrap().join("folders");
    for name in ["b10", "b2", "Alpha", ".git"] {
        std::fs::create_dir_all(folders.join(name)).unwrap();
    }
    std::fs::write(folders.join("notes.txt"), b"x").unwrap();
    let folders_path = folders.to_string_lossy().into_owned();
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "listDirs", "path": folders_path, "prefix": "" })).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!((body["ok"].as_bool(), body["exists"].as_bool(), body["is_dir"].as_bool()), (Some(true), Some(true), Some(true)), "{body}");
    assert_eq!(body["dirs"], json!(["Alpha", "b2", "b10"]));
    // Insert Path: the files there too.
    assert_eq!(body["files"], json!(["notes.txt"]));
    assert_eq!(body["path"], folders_path.as_str());
    assert_eq!(body["home"], std::env::var("HOME").unwrap().as_str());
    let (_, body) = nav_post(&base, &page, &token, json!({ "action": "listDirs", "path": folders_path, "prefix": "B" })).await;
    assert_eq!(body["dirs"], json!(["b2", "b10"]));
    let (_, body) = nav_post(&base, &page, &token, json!({ "action": "listDirs", "path": folders_path, "prefix": "." })).await;
    assert_eq!(body["dirs"], json!([".git"]));
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "listDirs", "path": format!("{folders_path}/missing"), "prefix": "" })).await;
    assert_eq!((status, body["exists"].as_bool(), body["dirs"].clone()), (200, Some(false), json!([])), "{body}");
    let (_, body) = nav_post(&base, &page, &token, json!({ "action": "listDirs", "path": "~", "prefix": "" })).await;
    assert_eq!(body["path"], body["home"]);

    // New Tab in a folder: it starts there; a folder that is not one is refused.
    let alpha = folders.join("Alpha").to_string_lossy().into_owned();
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "newTab", "session": session_page, "cwd": alpha })).await;
    assert_eq!(status, 200, "{body}");
    let opened = body["pane"].as_str().unwrap().to_string();
    assert_eq!(pane_path(&nav_tree(&base, &page, &token).await, &opened), alpha);
    for bad in [json!("Alpha"), json!(format!("{folders_path}/missing")), json!(format!("{folders_path}/notes.txt")), json!(7)] {
        let (status, body) = nav_post(&base, &page, &token, json!({ "action": "newTab", "session": session_page, "cwd": bad })).await;
        assert_eq!((status, body["error"].as_str()), (400, Some("cwd")), "{bad}: {body}");
    }
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn panes_float_dock_minimize_and_move_between_tabs_for_every_client() {
    let dir = temp_dir();
    let (state, base) = start(&dir).await;
    let session = rpc(&state, "session.create", json!({ "command": ["/bin/cat"], "label": "Float" }));
    let block = first_block(&session);
    let page = page_id(&block);
    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let token = cookie_value(&header(&http().get(&url).send().await.unwrap(), "set-cookie"));

    // A tab's only tiled pane cannot float.
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "floatPane", "pane": page })).await;
    assert_eq!((status, body["error"].as_str()), (409, Some("float")), "{body}");
    let (_, body) = nav_post(&base, &page, &token, json!({ "action": "splitPane", "pane": page, "direction": "right" })).await;
    let right = body["focusPane"].as_str().unwrap().to_string();

    // Float Pane from the page at the frame it measured: the tree has the layer, the tiled layout
    // keeps the other pane, and the server's window (what the Mac app reads) has it too.
    let frame = json!({ "x": 0.5, "y": 0.2, "w": 0.5, "h": 0.6 });
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "floatPane", "pane": right, "frame": frame })).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(body["focusPane"], right.as_str());
    let tab = nav_tab(&base, &page, &token).await;
    assert_eq!(tab["layout"]["pane"], page.as_str(), "{tab}");
    let layer = tab["floating"][0].clone();
    assert_eq!(layer["layout"]["pane"], right.as_str());
    assert_eq!((layer["x"].as_f64(), layer["w"].as_f64(), layer["minimized"].as_bool()), (Some(0.5), Some(0.5), Some(false)));
    let window = rpc(&state, "session.view", json!({ "session_id": session["session_id"] }))["windows"][0].clone();
    assert_eq!(window["floating"][0]["anchors"][0]["siblings"][0], block.as_str(), "{window}");

    // Zoom counts floating panes as other panes.
    let (status, _) = nav_post(&base, &page, &token, json!({ "action": "zoomPane", "pane": page })).await;
    assert_eq!(status, 200);
    nav_post(&base, &page, &token, json!({ "action": "zoomPane", "pane": page, "enabled": false })).await;

    // Moved and minimized from the page; a split of a floating pane stays inside its layer.
    let layer_id = layer["id"].as_str().unwrap().to_string();
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "setLayers", "layers": [{ "id": layer_id, "x": 0.1, "y": 0.1, "w": 0.4, "h": 0.5, "minimized": true }] })).await;
    assert_eq!(status, 200, "{body}");
    let tab = nav_tab(&base, &page, &token).await;
    assert_eq!((tab["floating"][0]["x"].as_f64(), tab["floating"][0]["minimized"].as_bool()), (Some(0.1), Some(true)));
    assert_eq!(tab["focused"], page.as_str(), "focus leaves a minimized layer: {tab}");
    let (status, _) = nav_post(&base, &page, &token, json!({ "action": "setLayers", "layers": [{ "id": "no-such-layer", "minimized": false }] })).await;
    assert_eq!(status, 409);
    nav_post(&base, &page, &token, json!({ "action": "setLayers", "layers": [{ "id": layer_id, "minimized": false }] })).await;
    let (_, body) = nav_post(&base, &page, &token, json!({ "action": "splitPane", "pane": right, "direction": "down" })).await;
    let below = body["focusPane"].as_str().unwrap().to_string();
    let tab = nav_tab(&base, &page, &token).await;
    assert_eq!(tab["floating"][0]["layout"]["second"]["pane"], below.as_str(), "{tab}");
    assert_eq!(tab["layout"]["pane"], page.as_str());

    // Dock Pane: back beside the pane it left, on its side.
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "dockPane", "pane": right })).await;
    assert_eq!(status, 200, "{body}");
    let tab = nav_tab(&base, &page, &token).await;
    assert_eq!(tab["layout"]["first"]["pane"], page.as_str(), "{tab}");
    assert_eq!(tab["layout"]["second"]["pane"], right.as_str(), "{tab}");
    assert_eq!(tab["floating"][0]["layout"]["pane"], below.as_str(), "the layer keeps its other pane: {tab}");

    // New Floating Pane: a new layer of its own, focused.
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "newFloatingPane", "pane": page })).await;
    assert_eq!(status, 200, "{body}");
    let floater = body["focusPane"].as_str().unwrap().to_string();
    let tab = nav_tab(&base, &page, &token).await;
    assert_eq!(tab["floating"].as_array().unwrap().len(), 2, "{tab}");
    assert_eq!(tab["floating"][1]["layout"]["pane"], floater.as_str());

    // The Mac app's own floating state (`window.set_floating`), refused unless it holds exactly
    // the window's panes.
    let wid = window["window_id"].as_str().unwrap().to_string();
    let bad = call(&state, "window.set_floating", json!({ "window_id": wid, "layout": { "type": "terminal", "block_id": block }, "floating": [] }));
    assert!(bad.is_err());
    let view = rpc(&state, "session.view", json!({ "session_id": session["session_id"] }))["windows"][0].clone();
    let all: Vec<String> = view["blocks"].as_array().unwrap().iter().map(|b| b["block_id"].as_str().unwrap().to_string()).collect();
    let others: Vec<&String> = all.iter().filter(|b| **b != block).collect();
    let mut tiled = json!({ "type": "terminal", "block_id": others[0] });
    for other in &others[1..] {
        tiled = json!({ "type": "split", "split_id": format!("S-{other}"), "axis": "rows", "ratio": 0.5, "first": tiled, "second": { "type": "terminal", "block_id": other } });
    }
    let layer = json!({ "layer_id": "APP-LAYER", "layout": { "type": "terminal", "block_id": block }, "x": 0.2, "y": 0.2, "width": 0.3, "height": 0.3, "minimized": false });
    rpc(&state, "window.set_floating", json!({ "window_id": wid, "layout": tiled, "floating": [layer], "focused_block_id": block }));
    let tab = nav_tab(&base, &page, &token).await;
    assert_eq!(tab["floating"].as_array().unwrap().len(), 1, "{tab}");
    assert_eq!(tab["focused"], page.as_str(), "the app's focus comes with it: {tab}");
    // Minimized there: focus leaves the layer.
    let mut hidden = layer.clone();
    hidden["minimized"] = json!(true);
    rpc(&state, "window.set_floating", json!({ "window_id": wid, "layout": tiled, "floating": [hidden], "focused_block_id": block }));
    let focused = nav_tab(&base, &page, &token).await["focused"].as_str().unwrap().to_string();
    assert_ne!(focused, page, "focus never rests in a minimized layer");
    rpc(&state, "window.set_floating", json!({ "window_id": wid, "layout": tiled, "floating": [layer] }));
    assert_eq!((tab["floating"][0]["id"].as_str(), tab["floating"][0]["layout"]["pane"].as_str()), (Some("app-layer"), Some(page.as_str())));

    // Move Pane to New Tab, then back to its tab: placed beside that tab's focused pane.
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "movePaneToTab", "pane": floater })).await;
    assert_eq!(status, 200, "{body}");
    let new_tab = body["tab"].as_str().unwrap().to_string();
    let tree = nav_tree(&base, &page, &token).await;
    let tabs = session_named(&tree, "Float")["tabs"].as_array().unwrap().clone();
    assert_eq!(tabs.len(), 2);
    assert_eq!(tabs[1]["id"], new_tab.as_str());
    assert_eq!(tabs[1]["layout"]["pane"], floater.as_str());
    let first_tab = tabs[0]["id"].as_str().unwrap().to_string();
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "movePaneToTab", "pane": floater, "tab": first_tab })).await;
    assert_eq!(status, 200, "{body}");
    let tree = nav_tree(&base, &page, &token).await;
    let tabs = session_named(&tree, "Float")["tabs"].as_array().unwrap().clone();
    assert_eq!(tabs.len(), 1, "the emptied tab closes: {tree}");
    assert_eq!(tabs[0]["focused"], floater.as_str());

    // Close Other Tabs: `cat` in another tab asks first; confirmed, only this tab is left.
    rpc(&state, "window.new", json!({ "session_id": session["session_id"], "command": ["/bin/cat"] }));
    let me = nav_tab(&base, &page, &token).await["id"].as_str().unwrap().to_string();
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "closeOtherTabs", "tab": me })).await;
    assert_eq!((status, body["error"].as_str()), (409, Some("confirm")), "{body}");
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "closeOtherTabs", "tab": me, "confirm": true })).await;
    assert_eq!(status, 200, "{body}");
    let tree = nav_tree(&base, &page, &token).await;
    assert_eq!(session_named(&tree, "Float")["tabs"].as_array().unwrap().len(), 1, "{tree}");
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_page_is_told_where_the_prompts_of_its_snapshot_are() {
    let dir = temp_dir();
    let (state, base) = start(&dir).await;
    let session = rpc(&state, "session.create", json!({ "command": ["/bin/cat"] }));
    let block = first_block(&session);
    let page = page_id(&block);
    // Two prompts as the shell integration marks them (cat echoes them back to the terminal).
    rpc(&state, "block.write", json!({ "block_id": block, "data": "\u{1b}]133;A\u{7}$ one\r\u{1b}]133;A\u{7}$ two\r" }));
    wait_capture(&state, &block, "two").await;
    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let token = cookie_value(&header(&http().get(&url).send().await.unwrap(), "set-cookie"));
    let mut ws = open_ws(&base, &page, &format!("?token={token}"), None).await.unwrap();
    let text = wait_text(&mut ws, r#""type":"prompts""#).await;
    let msg: Value = serde_json::from_str(&text).unwrap();
    assert!(msg["rows"].as_array().unwrap().len() >= 2, "{msg}");
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

/// Closing a session's last tab ends the session, as the app's `closeTab` does (`closeSession`),
/// and the page moves to another session's pane; the last pane of the last session closes too
/// (the app's window closes): nothing is left, the page's terminal closes, and the permanent link
/// starts a new session (the app's Dock icon opens a new window).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_last_tab_and_the_last_session_close_as_in_the_app() {
    let dir = temp_dir();
    let (state, base) = start(&dir).await;
    let first = rpc(&state, "session.create", json!({ "label": "One", "command": ["/bin/cat"] }));
    let second = rpc(&state, "session.create", json!({ "label": "Two", "command": ["/bin/cat"] }));
    let page = page_id(&first_block(&first));
    let other = page_id(&first_block(&second));
    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let token = cookie_value(&header(&http().get(&url).send().await.unwrap(), "set-cookie"));
    let tab = nav_tab(&base, &page, &token).await["id"].as_str().unwrap().to_string();

    // "One"'s only tab: the session ends, the page opens "Two"'s pane.
    let (status, body) = nav_post(&base, &page, &token, json!({ "action": "closeTab", "tab": tab, "confirm": true })).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(body["pane"].as_str(), Some(other.as_str()), "{body}");
    let tree = nav_tree(&base, &other, &token).await;
    let names: Vec<&str> = tree["sessions"].as_array().unwrap().iter().map(|s| s["name"].as_str().unwrap()).collect();
    assert_eq!(names, ["Two"], "{tree}");

    // The last pane of the last session: nothing left, the terminal's socket ends.
    let mut ws = open_ws(&base, &other, &format!("?token={token}"), None).await.unwrap();
    let (status, body) = nav_post(&base, &other, &token, json!({ "action": "closePane", "pane": other, "confirm": true })).await;
    assert_eq!(status, 200, "{body}");
    assert!(body.get("pane").is_none(), "{body}");
    assert_eq!(state.snapshot().sessions.len(), 0);
    assert_eq!(wait_close_code(&mut ws).await, Some(4410));
    // The permanent link starts a new session.
    let resp = http().get(&url).send().await.unwrap();
    assert!(resp.status().is_success() || resp.status().is_redirection(), "{}", resp.status());
    assert_eq!(state.snapshot().sessions.len(), 1);

    // Close Session on the last one closes it too.
    let session = state.snapshot().sessions[0].session_id.clone();
    let block = page_id(&state.snapshot().sessions[0].windows[0].blocks[0].block_id);
    let (status, body) = nav_post(&base, &block, &token, json!({ "action": "closeSession", "session": page_id(&session), "confirm": true })).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(state.snapshot().sessions.len(), 0);
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

/// A program's notification (OSC 9 / 777) reaches owner pages as `notify` (Terminal
/// Notifications); a pane whose program reported idle itself is marked `idle` in the tree (Include
/// Idle Processes in Activity); the three settings are page preferences with the app's defaults.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn program_notifications_and_reported_idle_reach_pages() {
    let dir = temp_dir();
    let (state, base) = start(&dir).await;
    let session = rpc(&state, "session.create", json!({ "command": ["/bin/cat"] }));
    let block = first_block(&session);
    let page = page_id(&block);
    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let token = cookie_value(&header(&http().get(&url).send().await.unwrap(), "set-cookie"));
    let mut ws = open_ws(&base, &page, &format!("?token={token}"), None).await.unwrap();
    read_until_output(&mut ws, "").await;
    rpc(&state, "block.write", json!({ "block_id": block, "data": "\u{1b}]777;notify;Build;All 12 passed\u{7}\n" }));
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    let notice = loop {
        let msg = tokio::time::timeout_at(deadline, ws.next()).await.expect("no notify").unwrap().unwrap();
        if let Message::Text(t) = msg {
            let v: Value = serde_json::from_str(&t).unwrap_or(Value::Null);
            if v["type"] == "notify" {
                break v;
            }
        }
    };
    assert_eq!((notice["pane"].as_str(), notice["title"].as_str(), notice["body"].as_str()), (Some(page.as_str()), Some("Build"), Some("All 12 passed")), "{notice}");
    assert!(notice["id"].as_u64().is_some());

    // Idle the program reported (a status record in state 0).
    let pane = |tree: &Value| tree["sessions"][0]["tabs"][0]["panes"][0].clone();
    assert!(pane(&nav_tree(&base, &page, &token).await).get("idle").is_none());
    rpc(&state, "block.write", json!({ "block_id": block, "data": "\u{1b}]7501;state=idle:app=claude-code\u{7}\n" }));
    let mut idle = Value::Null;
    for _ in 0..50 {
        idle = pane(&nav_tree(&base, &page, &token).await);
        if idle["idle"] == json!(true) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(idle["idle"], json!(true), "{idle}");
    assert!(idle.get("activity").is_none(), "{idle}");

    for key in ["includeIdleProcesses", "showProcessesInActivity", "terminalNotifications"] {
        assert_eq!(web_shell::look_pref_default(key), Some(json!(true)), "{key}");
        let (status, body) = nav_post(&base, &page, &token, json!({ "action": "setPrefs", "changes": { key: false } })).await;
        assert_eq!(status, 200, "{key}: {body}");
    }
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}
