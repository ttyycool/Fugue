//! The preview origin (`fugue_feishu::web_terminal::preview`): the Web Shell side panel's local
//! pages and files, served by the server's second listener. A page asks for a preview
//! (`deckPreview`), the listener trades the single-use ticket for a capability cookie, then
//! proxies to a scratch local HTTP server (frame blocking stripped, Location rewritten, Fugue's
//! cookies kept from it, a WebSocket echo passed through) or serves files of one folder (MIME
//! types, Range, no way out of the folder). The main origin refuses the API and sockets from
//! another origin of the same site.
#![cfg(unix)]

use fugue_feishu::web_terminal::page_id;
use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::server_config::CliOverrides;
use fugue_server::ServerState;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message;

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method}: {:?}", resp.error);
    resp.result.unwrap()
}

fn temp_dir(name: &str) -> PathBuf {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let dir = PathBuf::from(format!("/tmp/fg-preview-{name}-{short_id}"));
    std::fs::create_dir_all(&dir).unwrap();
    dir.canonicalize().unwrap()
}

fn http() -> reqwest::Client {
    reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).no_proxy().build().unwrap()
}

fn header(resp: &reqwest::Response, name: &str) -> String {
    resp.headers().get_all(name).iter().filter_map(|v| v.to_str().ok()).collect::<Vec<_>>().join("\n")
}

/// `name=value` of a Set-Cookie line.
fn cookie_pair(set_cookie: &str) -> String {
    set_cookie.split(';').next().unwrap_or("").trim().to_string()
}

/// A scratch local web app: `/` (frame-blocked, with cookies), `/redir`, `/echo` (the request
/// head it got, as its body) and `/ws` (a WebSocket echo).
async fn scratch_app() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = listener.accept().await else { break };
            tokio::spawn(async move {
                let mut buf = Vec::new();
                let mut chunk = [0u8; 4096];
                while !buf.windows(4).any(|w| w == b"\r\n\r\n") {
                    let Ok(n) = stream.read(&mut chunk).await else { return };
                    if n == 0 {
                        return;
                    }
                    buf.extend_from_slice(&chunk[..n]);
                }
                let head = String::from_utf8_lossy(&buf).to_string();
                let path = head.split(' ').nth(1).unwrap_or("/").to_string();
                if path == "/ws" {
                    let key = head
                        .lines()
                        .find_map(|l| l.strip_prefix("Sec-WebSocket-Key: ").or_else(|| l.strip_prefix("sec-websocket-key: ")))
                        .unwrap_or("")
                        .trim()
                        .to_string();
                    let accept = tokio_tungstenite::tungstenite::handshake::derive_accept_key(key.as_bytes());
                    let reply = format!("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n");
                    stream.write_all(reply.as_bytes()).await.unwrap();
                    let mut ws = tokio_tungstenite::WebSocketStream::from_raw_socket(stream, tokio_tungstenite::tungstenite::protocol::Role::Server, None).await;
                    while let Some(Ok(msg)) = ws.next().await {
                        if msg.is_text() {
                            let _ = ws.send(Message::Text(format!("echo:{}", msg.to_text().unwrap()).into())).await;
                        }
                    }
                    return;
                }
                let (status, extra, body) = match path.as_str() {
                    "/" => (
                        "200 OK",
                        format!(
                            "X-Frame-Options: DENY\r\nContent-Security-Policy: default-src 'self'; frame-ancestors 'none'\r\n\
                             Set-Cookie: app=1; Domain=localhost; Path=/\r\nSet-Cookie: fugue_wt_ws=planted; Path=/\r\n\
                             Strict-Transport-Security: max-age=31536000\r\nContent-Type: text/html\r\n"
                        ),
                        "<html><body><img src=\"/logo.svg\">app</body></html>".to_string(),
                    ),
                    "/redir" => ("302 Found", format!("Location: http://localhost:{port}/landed?x=1\r\n"), String::new()),
                    "/echo" => ("200 OK", "Content-Type: text/plain\r\n".to_string(), head.clone()),
                    _ => ("404 Not Found", String::new(), "nope".to_string()),
                };
                let reply = format!("HTTP/1.1 {status}\r\n{extra}Content-Length: {}\r\n\r\n{body}", body.len());
                let _ = stream.write_all(reply.as_bytes()).await;
            });
        }
    });
    port
}

/// A raw GET (no URL normalization, so `..` reaches the server): status, head and body.
async fn raw_get(origin: &str, path: &str, cookie: &str) -> (u16, String, Vec<u8>) {
    let authority = origin.trim_start_matches("http://");
    let mut stream = TcpStream::connect(authority).await.unwrap();
    let req = format!("GET {path} HTTP/1.1\r\nHost: {authority}\r\nCookie: {cookie}\r\nConnection: close\r\n\r\n");
    stream.write_all(req.as_bytes()).await.unwrap();
    let mut out = Vec::new();
    stream.read_to_end(&mut out).await.unwrap();
    let split = out.windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4;
    let head = String::from_utf8_lossy(&out[..split]).to_string();
    let status = head.split(' ').nth(1).unwrap().parse().unwrap();
    (status, head, out[split..].to_vec())
}

struct Shell {
    state: Arc<ServerState>,
    base: String,
    page: String,
    token: String,
}

impl Shell {
    async fn start(dir: &Path, cwd: &Path) -> Self {
        let state = ServerState::new(dir.to_path_buf(), None);
        state.init_server_config(CliOverrides::default()).unwrap();
        state.start_http_listener().await.unwrap();
        let base = state.http_base_url().unwrap();
        let session = rpc(&state, "session.create", json!({ "cwd": cwd.to_string_lossy(), "command": ["/bin/cat"] }));
        let block = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
        let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
        let resp = http().get(&url).send().await.unwrap();
        let token = cookie_pair(&header(&resp, "set-cookie")).split_once('=').unwrap().1.to_string();
        Self { state, base, page: page_id(&block), token }
    }

    async fn nav(&self, prefix: &str, body: Value, extra: &[(&str, &str)]) -> (u16, Value) {
        let mut req = http()
            .post(format!("{}{prefix}/s/{}/nav", self.base, self.page))
            .header("X-Fugue-Token", &self.token)
            .json(&body);
        for (k, v) in extra {
            req = req.header(*k, *v);
        }
        let resp = req.send().await.unwrap();
        let status = resp.status().as_u16();
        (status, resp.json().await.unwrap_or(Value::Null))
    }

    async fn preview(&self, what: Value) -> Value {
        let mut body = json!({ "action": "deckPreview", "pane": self.page });
        body.as_object_mut().unwrap().extend(what.as_object().unwrap().clone());
        let (status, reply) = self.nav("", body, &[]).await;
        assert_eq!(status, 200, "{reply}");
        reply
    }
}

/// Opens the entry URL: the capability cookie (`name=value`), its Set-Cookie line and where it goes.
async fn enter(url: &str) -> (String, String, String) {
    let resp = http().get(url).send().await.unwrap();
    assert_eq!(resp.status().as_u16(), 302, "{url}");
    let set_cookie = header(&resp, "set-cookie");
    (cookie_pair(&set_cookie), set_cookie, header(&resp, "location"))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_local_page_is_proxied_on_the_preview_origin_with_a_single_use_ticket() {
    let dir = temp_dir("state");
    let shell = Shell::start(&dir, &dir).await;
    let app = scratch_app().await;
    let config = rpc(&shell.state, "server.get_config", json!({}));
    let listening = config["preview"]["listening"].as_str().expect("a preview listener").to_string();
    let http_port: u16 = shell.base.rsplit(':').next().unwrap().parse().unwrap();
    let preview_port: u16 = listening.rsplit(':').next().unwrap().parse().unwrap();
    assert_ne!(preview_port, http_port);
    let origin = format!("http://127.0.0.1:{preview_port}");

    let reply = shell.preview(json!({ "url": format!("http://localhost:{app}/") })).await;
    assert_eq!(reply["origin"], json!(origin));
    assert_eq!(reply["open"], json!(format!("{origin}/")));
    let entry = reply["url"].as_str().unwrap().to_string();
    assert!(entry.starts_with(&format!("{origin}/_fugue_preview/enter?ticket=")), "{entry}");

    // Without a capability: nothing.
    let resp = http().get(format!("{origin}/")).send().await.unwrap();
    assert_eq!(resp.status().as_u16(), 403);
    // Nor with the Web Shell's own session cookie.
    let resp = http().get(format!("{origin}/")).header("Cookie", format!("fugue_wt_ws={}", shell.token)).send().await.unwrap();
    assert_eq!(resp.status().as_u16(), 403);

    let (cap, set_cookie, location) = enter(&entry).await;
    assert!(cap.starts_with("fugue_pv="), "{set_cookie}");
    assert!(set_cookie.contains("HttpOnly") && set_cookie.contains("SameSite=Lax") && set_cookie.contains("Path=/;"), "{set_cookie}");
    assert!(!set_cookie.contains("Secure"), "plain HTTP: {set_cookie}");
    assert!(!set_cookie.contains("fugue_pv_tunnel"), "no relay: {set_cookie}");
    assert_eq!(location, "/");
    // Once.
    assert_eq!(http().get(&entry).send().await.unwrap().status().as_u16(), 403);

    // The page, with frame blocking, HSTS and Fugue's cookies taken off its answer.
    let resp = http().get(format!("{origin}/")).header("Cookie", &cap).send().await.unwrap();
    assert_eq!(resp.status().as_u16(), 200);
    assert!(resp.headers().get("x-frame-options").is_none());
    assert!(resp.headers().get("strict-transport-security").is_none());
    assert_eq!(header(&resp, "content-security-policy"), "default-src 'self'");
    assert_eq!(header(&resp, "set-cookie"), "app=1; Path=/");
    assert!(resp.text().await.unwrap().contains("app"));

    // A redirect to itself stays on the preview origin.
    let resp = http().get(format!("{origin}/redir")).header("Cookie", &cap).send().await.unwrap();
    assert_eq!((resp.status().as_u16(), header(&resp, "location")), (302, "/landed?x=1".to_string()));

    // What the app gets: its own host and origin, no Fugue cookie.
    let resp = http()
        .get(format!("{origin}/echo"))
        .header("Cookie", format!("{cap}; app=1; fugue_wt_ws={}", shell.token))
        .header("Origin", &origin)
        .send()
        .await
        .unwrap();
    let echoed = resp.text().await.unwrap().to_ascii_lowercase();
    assert!(echoed.starts_with(&format!("get /echo http/1.1\r\nhost: localhost:{app}\r\n")), "{echoed}");
    assert!(echoed.contains("\r\ncookie: app=1\r\n") && !echoed.contains("fugue_"), "{echoed}");
    assert!(echoed.contains(&format!("\r\norigin: http://localhost:{app}\r\n")), "{echoed}");

    // A WebSocket (hot reload) passes through.
    let mut req = format!("ws://127.0.0.1:{preview_port}/ws").into_client_request().unwrap();
    req.headers_mut().insert("Cookie", cap.parse().unwrap());
    req.headers_mut().insert("Origin", origin.parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.expect("the socket upgrades through the proxy");
    ws.send(Message::Text("hello".into())).await.unwrap();
    let echo = tokio::time::timeout(Duration::from_secs(5), ws.next()).await.unwrap().unwrap().unwrap();
    assert_eq!(echo.to_text().unwrap(), "echo:hello");
    let _ = ws.close(None).await;

    // Another site's page cannot use the cookie (top-level or not).
    let resp = http().get(format!("{origin}/")).header("Cookie", &cap).header("Sec-Fetch-Site", "cross-site").send().await.unwrap();
    assert_eq!(resp.status().as_u16(), 403);
    // Nor can a page install a service worker for every later preview.
    let resp = http().get(format!("{origin}/sw.js")).header("Cookie", &cap).header("Service-Worker", "script").send().await.unwrap();
    assert_eq!(resp.status().as_u16(), 403);

    // Never the server's own ports, never another machine.
    for (url, error, status) in [
        (format!("http://127.0.0.1:{http_port}/"), "port", 403),
        (format!("http://localhost:{preview_port}/"), "port", 403),
        ("http://example.com:5173/".to_string(), "host", 400),
        ("http://10.1.2.3:5173/".to_string(), "host", 400),
        (format!("https://localhost:{app}/"), "scheme", 400),
    ] {
        let (code, body) = shell.nav("", json!({ "action": "deckPreview", "pane": shell.page, "url": url }), &[]).await;
        assert_eq!((code, body["error"].as_str()), (status, Some(error)), "{url}: {body}");
    }
    // Nothing listening: the preview origin says so.
    let dead = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let dead_port = dead.local_addr().unwrap().port();
    drop(dead);
    let reply = shell.preview(json!({ "url": format!("http://localhost:{dead_port}/") })).await;
    let (cap2, _, _) = enter(reply["url"].as_str().unwrap()).await;
    let resp = http().get(format!("{origin}/")).header("Cookie", &cap2).send().await.unwrap();
    assert_eq!(resp.status().as_u16(), 502);

    shell.state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn files_are_served_from_their_own_folder_with_mime_types_and_ranges() {
    let dir = temp_dir("state");
    let project = temp_dir("project");
    let site = project.join("site");
    std::fs::create_dir_all(site.join("img")).unwrap();
    std::fs::write(site.join("index.html"), "<link rel=stylesheet href=style.css><img src=img/dot.svg>").unwrap();
    std::fs::write(site.join("style.css"), "body{color:red}").unwrap();
    std::fs::write(site.join("img/dot.svg"), "<svg xmlns='http://www.w3.org/2000/svg'/>").unwrap();
    std::fs::write(site.join("clip.mp4"), (0u8..=255).collect::<Vec<u8>>()).unwrap();
    std::fs::write(project.join("secret.txt"), "secret").unwrap();
    std::os::unix::fs::symlink(project.join("secret.txt"), site.join("link.txt")).unwrap();
    let elsewhere = temp_dir("elsewhere");
    std::fs::write(elsewhere.join("paper.pdf"), "%PDF-1.4\n%%EOF\n").unwrap();
    let shell = Shell::start(&dir, &project).await;

    // A file relative to the pane's folder.
    let reply = shell.preview(json!({ "file": "site/index.html" })).await;
    let origin = reply["origin"].as_str().unwrap().to_string();
    let open = reply["open"].as_str().unwrap().to_string();
    assert!(open.starts_with(&format!("{origin}/_fugue_preview/f/")) && open.ends_with("/index.html"), "{open}");
    let (cap, set_cookie, location) = enter(reply["url"].as_str().unwrap()).await;
    let folder = open.trim_end_matches("index.html").trim_start_matches(&origin).to_string();
    assert_eq!(location, format!("{folder}index.html"));
    assert!(set_cookie.contains(&format!("Path={folder};")), "the cookie is the folder's: {set_cookie}");

    for (name, mime) in [("index.html", "text/html; charset=utf-8"), ("style.css", "text/css; charset=utf-8"), ("img/dot.svg", "image/svg+xml"), ("clip.mp4", "video/mp4")] {
        let resp = http().get(format!("{origin}{folder}{name}")).header("Cookie", &cap).send().await.unwrap();
        assert_eq!((resp.status().as_u16(), header(&resp, "content-type")), (200, mime.to_string()), "{name}");
        assert_eq!(header(&resp, "accept-ranges"), "bytes");
        assert!(resp.headers().get("x-frame-options").is_none());
    }
    // A video seeks.
    let resp = http().get(format!("{origin}{folder}clip.mp4")).header("Cookie", &cap).header("Range", "bytes=10-13").send().await.unwrap();
    assert_eq!((resp.status().as_u16(), header(&resp, "content-range")), (206, "bytes 10-13/256".to_string()));
    assert_eq!(resp.bytes().await.unwrap().to_vec(), vec![10u8, 11, 12, 13]);
    let resp = http().get(format!("{origin}{folder}clip.mp4")).header("Cookie", &cap).header("Range", "bytes=-2").send().await.unwrap();
    assert_eq!(resp.bytes().await.unwrap().to_vec(), vec![254u8, 255]);
    let resp = http().get(format!("{origin}{folder}clip.mp4")).header("Cookie", &cap).header("Range", "bytes=300-").send().await.unwrap();
    assert_eq!((resp.status().as_u16(), header(&resp, "content-range")), (416, "bytes */256".to_string()));
    let resp = http().head(format!("{origin}{folder}clip.mp4")).header("Cookie", &cap).send().await.unwrap();
    assert_eq!((resp.status().as_u16(), header(&resp, "content-length")), (200, "256".to_string()));

    // Nothing outside the folder: `..` (raw and encoded), a symlink out, another folder's id.
    for path in ["../secret.txt", "%2e%2e/secret.txt", "img/../../secret.txt", "link.txt"] {
        let (status, _, body) = raw_get(&origin, &format!("{folder}{path}"), &cap).await;
        assert_eq!(status, 404, "{path}");
        assert!(!String::from_utf8_lossy(&body).contains("secret"), "{path}");
    }
    let other = format!("{}/_fugue_preview/f/0123456789abcdef/index.html", origin);
    assert_eq!(http().get(other).header("Cookie", &cap).send().await.unwrap().status().as_u16(), 403);
    // Without the cookie: nothing.
    assert_eq!(http().get(format!("{origin}{folder}index.html")).send().await.unwrap().status().as_u16(), 403);
    // The folder's cookie does not open a proxy.
    assert_eq!(http().get(format!("{origin}/")).header("Cookie", &cap).send().await.unwrap().status().as_u16(), 403);

    // An absolute path outside the project, in a folder of its own beside the first.
    let reply = shell.preview(json!({ "file": elsewhere.join("paper.pdf").to_string_lossy() })).await;
    let (cap2, _, location2) = enter(reply["url"].as_str().unwrap()).await;
    let resp = http().get(format!("{origin}{location2}")).header("Cookie", &cap2).send().await.unwrap();
    assert_eq!((resp.status().as_u16(), header(&resp, "content-type")), (200, "application/pdf".to_string()));
    // Both previews stay open (two cookies, one per folder path).
    let resp = http().get(format!("{origin}{folder}style.css")).header("Cookie", format!("{cap2}; {cap}")).send().await.unwrap();
    assert_eq!(resp.status().as_u16(), 200);

    // A missing file, a folder: refused at the API.
    for file in ["site/missing.html", "site", "/nonexistent/x.html"] {
        let (code, body) = shell.nav("", json!({ "action": "deckPreview", "pane": shell.page, "file": file }), &[]).await;
        assert_eq!((code, body["error"].as_str()), (400, Some("path")), "{file}");
    }
    // deckFile (text and images in the page) takes absolute paths too; relative ones stay inside.
    let (code, body) = shell.nav("", json!({ "action": "deckFile", "pane": shell.page, "path": project.join("secret.txt").to_string_lossy() }), &[]).await;
    assert_eq!((code, body["text"].as_str()), (200, Some("secret")), "{body}");
    let (code, _) = shell.nav("", json!({ "action": "deckFile", "pane": shell.page, "path": "../x" }), &[]).await;
    assert_eq!(code, 400);

    shell.state.shutdown_all();
    for d in [&dir, &project, &elsewhere] {
        let _ = std::fs::remove_dir_all(d);
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn through_a_relay_the_preview_uses_its_preview_port_and_routing_cookie() {
    let dir = temp_dir("state");
    let shell = Shell::start(&dir, &dir).await;
    let app = scratch_app().await;
    let tunnel = "/t/mac-0123456789ab";
    let relayed = [("Host", "relay.example:8765"), ("X-Forwarded-Proto", "https")];
    let ask = json!({ "action": "deckPreview", "pane": shell.page, "url": format!("http://localhost:{app}/app") });
    // An old relay (no preview port): previews through it are unavailable.
    let (code, body) = shell.nav(tunnel, ask.clone(), &relayed).await;
    assert_eq!((code, body["error"].as_str()), (409, Some("relay")), "{body}");

    let preview = shell.state.feishu().web_terminal().preview();
    preview.set_relay(Some(fugue_feishu::relay_client::RelayPreviewInfo { port: 8766, https: true }));
    let (code, body) = shell.nav(tunnel, ask, &relayed).await;
    assert_eq!(code, 200, "{body}");
    assert_eq!(body["origin"], json!("https://relay.example:8766"));
    assert_eq!(body["open"], json!("https://relay.example:8766/app"));
    let entry = body["url"].as_str().unwrap();
    let path = entry.trim_start_matches("https://relay.example:8766");
    assert!(path.starts_with(&format!("{tunnel}/_fugue_preview/enter?ticket=")), "{entry}");

    // What the relay's preview stream brings to the listener.
    let local = format!("http://127.0.0.1:{}", preview.listener_port());
    let resp = http().get(format!("{local}{path}")).header("X-Forwarded-Proto", "https").send().await.unwrap();
    assert_eq!((resp.status().as_u16(), header(&resp, "location")), (302, "/app".to_string()));
    let cookies = header(&resp, "set-cookie");
    assert!(cookies.lines().any(|c| c.starts_with("fugue_pv=") && c.contains("Secure") && c.contains("Path=/;")), "{cookies}");
    assert!(cookies.lines().any(|c| c.starts_with("fugue_pv_tunnel=mac-0123456789ab;") && c.contains("Secure")), "{cookies}");

    // The main origin refuses the API and sockets from the preview origin (same site).
    let (code, _) = shell.nav("", json!({ "action": "deckFile", "pane": shell.page, "path": "x" }), &[("Sec-Fetch-Site", "same-site")]).await;
    assert_eq!(code, 403);
    let resp = http().get(format!("{}/s/{}/nav", shell.base, shell.page)).header("X-Fugue-Token", &shell.token).header("Sec-Fetch-Site", "same-site").send().await.unwrap();
    assert_eq!(resp.status().as_u16(), 403);
    let mut req = format!("{}/s/{}/?token={}", shell.base.replacen("http://", "ws://", 1), shell.page, shell.token).into_client_request().unwrap();
    req.headers_mut().insert("Sec-Fetch-Site", "same-site".parse().unwrap());
    assert!(tokio_tungstenite::connect_async(req).await.is_err(), "the terminal's socket");
    let mut req = format!("{}/v1/ws", shell.base.replacen("http://", "ws://", 1)).into_client_request().unwrap();
    req.headers_mut().insert("Sec-Fetch-Site", "same-site".parse().unwrap());
    assert!(tokio_tungstenite::connect_async(req).await.is_err(), "the API socket");
    // Same-origin and header-less requests go on as before.
    let (code, _) = shell.nav("", json!({ "action": "deckFile", "pane": shell.page, "path": "nothing-here" }), &[("Sec-Fetch-Site", "same-origin")]).await;
    assert_eq!(code, 400, "past the check: the file is missing");
    // The page may frame the preview origin.
    let resp = http().get(format!("{}/s/{}", shell.base, shell.page)).header("Cookie", format!("fugue_wt_ws={}", shell.token)).send().await.unwrap();
    assert!(header(&resp, "content-security-policy").contains("frame-src 'self' http: https:"));

    shell.state.shutdown_all();
    let _ = std::fs::remove_dir_all(&dir);
}
