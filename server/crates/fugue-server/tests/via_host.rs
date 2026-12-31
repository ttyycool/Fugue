//! A remote host's local web pages opened from this machine (`via_host`, `tunnel`): two scratch
//! servers, a web app that the remote one reaches, and `net.open_url` over the local one's socket.
#![cfg(unix)]

use axum::extract::ws::WebSocketUpgrade;
use axum::http::HeaderMap;
use axum::response::IntoResponse;
use axum::routing::get;
use axum::Router;
use fugue_protocol::{Frame, FrameKind, RpcRequest, RpcResponse};
use fugue_server::rpc::handle_rpc;
use fugue_server::server_config::CliOverrides;
use fugue_server::transport::serve_uds;
use fugue_server::ServerState;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, UnixStream};
use tokio_tungstenite::tungstenite::Message;

const TOKEN: &str = "scratch-remote-token";

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method}: {:?}", resp.error);
    resp.result.unwrap()
}

fn http() -> reqwest::Client {
    reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .no_proxy()
        .timeout(Duration::from_secs(30))
        .build()
        .unwrap()
}

async fn start(overrides: CliOverrides) -> (Arc<ServerState>, PathBuf) {
    let dir = PathBuf::from(format!("/tmp/fg-via-{}", &uuid::Uuid::new_v4().simple().to_string()[..8]));
    std::fs::create_dir_all(&dir).unwrap();
    let state = ServerState::new(dir.clone(), None);
    state.init_server_config(overrides).unwrap();
    state.start_http_listener().await.unwrap();
    (state, dir)
}

/// The machine a person sits at and the host it knows, which reaches the web app.
struct Pair {
    local: Arc<ServerState>,
    remote: Arc<ServerState>,
    dirs: [PathBuf; 2],
    host: String,
    socket: PathBuf,
}

impl Pair {
    async fn start() -> Self {
        let (remote, dir_r) = start(CliOverrides { auth_token: Some(TOKEN.into()), ..Default::default() }).await;
        let (local, dir_l) = start(CliOverrides::default()).await;
        let host = save_host(&local, &remote.http_base_url().unwrap());
        let socket = dir_l.join("ipc.sock");
        let (serving, path) = (Arc::clone(&local), socket.clone());
        tokio::spawn(async move { serve_uds(serving, &path).await });
        while !socket.exists() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        Self { local, remote, dirs: [dir_l, dir_r], host, socket }
    }

    async fn ask(&self, method: &str, params: Value) -> RpcResponse {
        let mut stream = UnixStream::connect(&self.socket).await.unwrap();
        let request = RpcRequest { id: "ask".into(), method: method.into(), params };
        Frame::json(FrameKind::RpcRequest, 0, &request).unwrap().write_to(&mut stream).await.unwrap();
        loop {
            let frame = Frame::read_from(&mut stream).await.unwrap().expect("an answer");
            if frame.kind == FrameKind::RpcResponse {
                return serde_json::from_slice(&frame.payload).unwrap();
            }
        }
    }

    async fn open(&self, host: &str, url: &str) -> Value {
        let resp = self.ask("net.open_url", json!({ "host_id": host, "url": url })).await;
        assert!(resp.ok, "{url}: {:?}", resp.error);
        resp.result.unwrap()
    }

    async fn proxied(&self, url: &str) -> String {
        let opened = self.open(&self.host, url).await;
        assert_eq!(opened["proxied"], true, "{opened}");
        opened["url"].as_str().unwrap().to_string()
    }

    fn stop(self) {
        self.local.shutdown_all();
        self.remote.shutdown_all();
        for dir in self.dirs {
            let _ = std::fs::remove_dir_all(dir);
        }
    }
}

fn save_host(local: &Arc<ServerState>, address: &str) -> String {
    let added = rpc(local, "remote_hosts.add", json!({ "name": "devbox", "address": address, "token": TOKEN }));
    added["host"]["id"].as_str().unwrap().to_string()
}

const BIG: usize = 12 * 1024 * 1024;

/// A web app on a scratch port: what it was asked, a large file, a redirect, a WebSocket.
async fn app(redirect: String) -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let echo = |headers: HeaderMap| async move {
        let mut lines: Vec<String> = headers.iter().map(|(k, v)| format!("{k}: {}", v.to_str().unwrap_or(""))).collect();
        lines.sort();
        ([("Set-Cookie", "sid=1; Secure; Path=/"), ("X-Frame-Options", "DENY")], lines.join("\n"))
    };
    let router = Router::new()
        .route("/", get(echo))
        .route("/big", get(|| async { (0..BIG).map(|i| (i % 251) as u8).collect::<Vec<u8>>() }))
        .route("/up", axum::routing::post(|body: axum::body::Bytes| async move { body.len().to_string() }))
        .layer(axum::extract::DefaultBodyLimit::disable())
        .route("/on", get(move || async move { ([("Location", redirect)], axum::http::StatusCode::FOUND).into_response() }).fallback(|| async {}))
        .route(
            "/ws",
            get(|ws: WebSocketUpgrade| async {
                ws.on_upgrade(|mut socket| async move {
                    while let Some(Ok(axum::extract::ws::Message::Text(text))) = socket.recv().await {
                        let _ = socket.send(axum::extract::ws::Message::Text(format!("echo:{text}").into())).await;
                    }
                })
            }),
        );
    tokio::spawn(async move { axum::serve(listener, router).await });
    port
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_remote_hosts_local_page_opens_through_it() {
    let p = Pair::start().await;
    let other = app(String::new()).await;
    let port = app(format!("http://127.0.0.1:{other}/?next")).await;

    // Another port than its own here: on this one machine the app itself has that one.
    let url = p.proxied(&format!("http://localhost:{port}/?a=1#top")).await;
    let (base, rest) = url.split_at(url.find("/?").unwrap());
    assert!(base.starts_with("http://localhost:") && base != format!("http://localhost:{port}"), "{url}");
    assert_eq!(rest, "/?a=1#top");
    assert!(p.proxied(&format!("http://127.0.0.1:{port}/")).await.starts_with("http://127.0.0.1:"), "the name is kept");
    assert_eq!(p.proxied(&format!("http://localhost:{port}/")).await, format!("{base}/"), "one address for a site");

    // The app sees its own address; the page keeps its cookie over plain HTTP.
    let resp = http().get(&url).header("Origin", base).header("Cookie", "fugue_wt=secret; app=1").send().await.unwrap();
    assert_eq!(resp.status(), 200);
    assert_eq!(resp.headers()["set-cookie"], "sid=1; Path=/");
    assert!(!resp.headers().contains_key("x-frame-options"));
    let seen = resp.text().await.unwrap();
    assert!(seen.contains(&format!("host: localhost:{port}\n")) && seen.contains(&format!("origin: http://localhost:{port}")), "{seen}");
    assert!(seen.contains("cookie: app=1") && !seen.contains("secret"), "{seen}");

    // Large answers and uploads, several at a time (more than any window of the link).
    let gets = (0..4).map(|_| async {
        let body = http().get(format!("{base}/big")).send().await.unwrap().bytes().await.unwrap();
        assert_eq!(body.len(), BIG);
        assert!(body.iter().enumerate().all(|(i, b)| *b == (i % 251) as u8), "bytes arrive in order");
    });
    futures_util::future::join_all(gets).await;
    let sent = http().post(format!("{base}/up")).body(vec![7u8; BIG]).send().await.unwrap();
    assert_eq!(sent.text().await.unwrap(), BIG.to_string());

    // Hot reload's socket.
    let (mut ws, _) = tokio_tungstenite::connect_async(format!("{}/ws", base.replacen("http", "ws", 1))).await.unwrap();
    ws.send(Message::Text("hello".into())).await.unwrap();
    assert_eq!(ws.next().await.unwrap().unwrap().to_text().unwrap(), "echo:hello");

    // Sent on to another port of the host: that one opens here too.
    let resp = http().get(format!("{base}/on")).send().await.unwrap();
    let on = resp.headers()["location"].to_str().unwrap().to_string();
    assert!(on.starts_with("http://localhost:") && on.ends_with("/?next") && !on.contains(&format!(":{other}/")), "{on}");
    assert_eq!(http().get(&on).send().await.unwrap().status(), 200);

    // A page of the internet cannot read it.
    let resp = http().get(&url).header("Sec-Fetch-Site", "cross-site").header("Origin", "https://example.com").send().await.unwrap();
    assert_eq!(resp.status(), 403);

    // The host's own Fugue pages, and a port nobody listens on.
    let own = p.remote.http_base_url().unwrap();
    assert_eq!(http().get(p.proxied(&own).await).send().await.unwrap().status(), 403);
    let dead = TcpListener::bind("127.0.0.1:0").await.unwrap().local_addr().unwrap().port();
    let resp = http().get(p.proxied(&format!("http://localhost:{dead}/")).await).send().await.unwrap();
    assert_eq!(resp.status(), 502);
    assert!(resp.text().await.unwrap().contains(&format!("http://localhost:{dead}")));
    p.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn public_addresses_stay_as_they_are_and_only_local_clients_may_ask() {
    let p = Pair::start().await;
    for url in ["https://example.com/a?b#c", "http://8.8.8.8/", "mailto:me@example.com", "not a link"] {
        assert_eq!(p.open(&p.host, url).await, json!({ "url": url, "proxied": false }));
    }
    assert!(!p.ask("net.open_url", json!({ "host_id": "nobody", "url": "http://localhost:1/" })).await.ok);
    assert!(!p.ask("net.open_url", json!({ "url": "http://localhost:1/" })).await.ok);
    // Over the network (`/v1/ws`), as a phone or another machine asks.
    let url = format!("{}/v1/ws?token={TOKEN}", p.remote.http_base_url().unwrap().replacen("http", "ws", 1));
    let (mut ws, _) = tokio_tungstenite::connect_async(url).await.unwrap();
    let request = RpcRequest { id: "far".into(), method: "net.open_url".into(), params: json!({ "host_id": p.host, "url": "http://localhost:1/" }) };
    ws.send(Message::Binary(Frame::json(FrameKind::RpcRequest, 0, &request).unwrap().encode().unwrap())).await.unwrap();
    let answer = loop {
        let frame = Frame::decode(&ws.next().await.unwrap().unwrap().into_data()).unwrap();
        if frame.kind == FrameKind::RpcResponse {
            break serde_json::from_slice::<RpcResponse>(&frame.payload).unwrap();
        }
    };
    assert!(!answer.ok, "{answer:?}");
    p.stop();
}

/// The network between the two machines: every connection through it ends at a `cut`.
async fn wire(to: String) -> (String, tokio::sync::broadcast::Sender<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = format!("http://{}", listener.local_addr().unwrap());
    let (cut, _) = tokio::sync::broadcast::channel(1);
    let cuts = cut.clone();
    tokio::spawn(async move {
        while let Ok((mut near, _)) = listener.accept().await {
            let mut far = tokio::net::TcpStream::connect(&to).await.unwrap();
            let mut cut = cuts.subscribe();
            tokio::spawn(async move {
                tokio::select! {
                    _ = tokio::io::copy_bidirectional(&mut near, &mut far) => {}
                    _ = cut.recv() => {}
                }
            });
        }
    });
    (address, cut)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_host_is_reached_again_after_its_link_broke_and_one_that_is_gone_says_so() {
    let p = Pair::start().await;
    let port = app(String::new()).await;
    let (address, cut) = wire(p.remote.http_base_url().unwrap().replace("http://", "")).await;
    let host = save_host(&p.local, &address);
    let page = p.open(&host, &format!("http://localhost:{port}/")).await;
    let url = page["url"].as_str().unwrap();
    for _ in 0..3 {
        assert_eq!(http().get(url).send().await.unwrap().status(), 200);
        assert_eq!(cut.send(()).unwrap(), 1, "one link carries every request");
    }
    rpc(&p.local, "remote_hosts.remove", json!({ "id": host }));
    let resp = http().get(url).header("Accept-Language", "en").send().await.unwrap();
    assert_eq!(resp.status(), 502);
    assert!(resp.text().await.unwrap().contains("Remote Host Not Connected"));
    p.stop();
}

/// A host whose fugue-server answers every request with "unknown method", as one before
/// `net.tunnel` does.
async fn old_host() -> String {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = format!("http://{}", listener.local_addr().unwrap());
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            tokio::spawn(async move {
                let Ok(mut ws) = tokio_tungstenite::accept_async(stream).await else { return };
                while let Some(Ok(Message::Binary(data))) = ws.next().await {
                    let request: RpcRequest = serde_json::from_slice(&Frame::decode(&data).unwrap().payload).unwrap();
                    let answer = RpcResponse::err(request.id, "unknown method");
                    let _ = ws.send(Message::Binary(Frame::json(FrameKind::RpcResponse, 0, &answer).unwrap().encode().unwrap())).await;
                }
            });
        }
    });
    address
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_older_host_is_named_as_the_reason() {
    let p = Pair::start().await;
    let host = save_host(&p.local, &old_host().await);
    let page = p.open(&host, "http://localhost:5173/x").await;
    let resp = http().get(page["url"].as_str().unwrap()).header("Accept-Language", "zh-CN").send().await.unwrap();
    assert_eq!(resp.status(), 502);
    assert!(resp.text().await.unwrap().contains("需要更新 Fugue Server"));
    // An address of the network is tried from here, as it was before.
    let page = p.open(&host, "http://10.255.255.1:81/x?y").await;
    let resp = http().get(page["url"].as_str().unwrap()).send().await.unwrap();
    assert_eq!((resp.status().as_u16(), resp.headers()["location"].to_str().unwrap()), (302, "http://10.255.255.1:81/x?y"));
    p.stop();
}

/// An https app with a certificate it signed itself (made here with the machine's `openssl`).
async fn tls_app(dir: &std::path::Path) -> Option<u16> {
    use tokio_rustls::rustls::pki_types::{pem::PemObject, CertificateDer, PrivateKeyDer};
    let (cert, key) = (dir.join("cert.pem"), dir.join("key.pem"));
    let made = std::process::Command::new("openssl")
        .args(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=scratch", "-keyout"])
        .arg(&key)
        .arg("-out")
        .arg(&cert)
        .output();
    if !made.is_ok_and(|out| out.status.success()) {
        return None;
    }
    let provider = Arc::new(tokio_rustls::rustls::crypto::ring::default_provider());
    let config = tokio_rustls::rustls::ServerConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![CertificateDer::from_pem_file(&cert).unwrap()], PrivateKeyDer::from_pem_file(&key).unwrap())
        .unwrap();
    let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(config));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            let Ok(mut stream) = acceptor.accept(stream).await else { continue };
            let mut buf = [0u8; 4096];
            let n = stream.read(&mut buf).await.unwrap_or(0);
            let ours = String::from_utf8_lossy(&buf[..n]).contains(&format!("Host: localhost:{port}\r\n"));
            let _ = stream.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\n{}", if ours { "secure" } else { "stray!" }).as_bytes()).await;
            let _ = stream.shutdown().await;
        }
    });
    Some(port)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_https_page_with_its_own_certificate_opens() {
    let p = Pair::start().await;
    if let Some(port) = tls_app(&p.dirs[0]).await {
        let url = p.proxied(&format!("https://localhost:{port}/")).await;
        assert!(url.starts_with("http://localhost:"), "{url}");
        assert_eq!(http().get(&url).send().await.unwrap().text().await.unwrap(), "secure");
    }
    p.stop();
}
