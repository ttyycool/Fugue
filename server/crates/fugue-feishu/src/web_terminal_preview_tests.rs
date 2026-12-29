use super::*;
use axum::http::{HeaderValue, Method};

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("fg-pv-{name}-{}", &uuid::Uuid::new_v4().simple().to_string()[..8]));
    std::fs::create_dir_all(&dir).unwrap();
    dir.canonicalize().unwrap()
}

#[test]
fn a_ticket_is_single_use_short_lived_and_for_its_own_mount() {
    let pv = PreviewState::default();
    let t = pv.issue(Scope::Port(5173), "/".into(), None);
    let (token, scope, target) = pv.redeem(&t, None).expect("first use");
    assert_eq!((scope, target.as_str()), (Scope::Port(5173), "/"));
    assert_eq!(pv.cap(&token), Some(Scope::Port(5173)));
    assert!(pv.redeem(&t, None).is_none(), "used once");
    assert!(pv.cap("not-a-token").is_none());

    let t = pv.issue(Scope::Port(5173), "/".into(), None);
    pv.expire_tickets();
    assert!(pv.redeem(&t, None).is_none(), "expired");

    // A ticket issued for a relay's tunnel is not good on another mount (nor directly).
    let t = pv.issue(Scope::Port(5173), "/".into(), Some("mac-0123456789".into()));
    assert!(pv.redeem(&t, None).is_none());
    let t = pv.issue(Scope::Port(5173), "/".into(), Some("mac-0123456789".into()));
    assert!(pv.redeem(&t, Some("mac-0123456789")).is_some());
}

#[test]
fn the_servers_own_ports_are_never_targets() {
    let pv = PreviewState::default();
    pv.set_http_port(17777);
    pv.set_listener_port(17778);
    assert!(pv.own_port(17777) && pv.own_port(17778) && pv.own_port(0));
    assert!(!pv.own_port(5173));
}

#[test]
fn only_loopback_http_urls_are_previewed() {
    assert_eq!(loopback_target("http://localhost:5173/app?x=1#top"), Ok((5173, "/app?x=1#top".to_string())));
    assert_eq!(loopback_target("http://127.0.0.1:8000"), Ok((8000, "/".to_string())));
    assert_eq!(loopback_target("http://[::1]:3000/"), Ok((3000, "/".to_string())));
    assert_eq!(loopback_target("http://0.0.0.0:4000/a"), Ok((4000, "/a".to_string())));
    assert_eq!(loopback_target("http://localhost/"), Ok((80, "/".to_string())));
    assert_eq!(loopback_target("http://example.com:5173/"), Err("host"));
    assert_eq!(loopback_target("http://10.0.0.2:5173/"), Err("host"));
    assert_eq!(loopback_target("https://localhost:5173/"), Err("scheme"));
    assert_eq!(loopback_target("file:///etc/passwd"), Err("scheme"));
    if let Some(name) = host_names().last() {
        assert_eq!(loopback_target(&format!("http://{name}:9000/")), Ok((9000, "/".to_string())));
    }
}

#[test]
fn the_preview_origin_is_the_pages_host_with_the_right_port() {
    let pv = PreviewState::default();
    let mut h = HeaderMap::new();
    h.insert("host", HeaderValue::from_static("192.168.1.5:17777"));
    assert_eq!(origin_for(&pv, &h, ""), Err("unavailable"), "no listener");
    pv.set_listener_port(17778);
    assert_eq!(origin_for(&pv, &h, "").as_deref(), Ok("http://192.168.1.5:17778"));
    h.insert("host", HeaderValue::from_static("[::1]:17777"));
    assert_eq!(origin_for(&pv, &h, "").as_deref(), Ok("http://[::1]:17778"));
    // Through a relay: its preview port, or none (an old relay).
    h.insert("host", HeaderValue::from_static("relay.example:8765"));
    h.insert("x-forwarded-proto", HeaderValue::from_static("https"));
    assert_eq!(origin_for(&pv, &h, "/t/mac-0123456789"), Err("relay"));
    pv.set_relay(Some(RelayPreviewInfo { port: 8766, https: false }));
    assert_eq!(origin_for(&pv, &h, "/t/mac-0123456789"), Err("relay"), "an http preview port under an https page");
    pv.set_relay(Some(RelayPreviewInfo { port: 8766, https: true }));
    assert_eq!(origin_for(&pv, &h, "/t/mac-0123456789").as_deref(), Ok("https://relay.example:8766"));
    // A TLS front on the direct port: the plain-HTTP listener would be mixed content.
    assert_eq!(origin_for(&pv, &h, ""), Err("unavailable"));
}

#[test]
fn ranges_follow_rfc_9110() {
    assert_eq!(parse_range("bytes=0-99", 1000), Some(Ok((0, 99))));
    assert_eq!(parse_range("bytes=900-", 1000), Some(Ok((900, 999))));
    assert_eq!(parse_range("bytes=-100", 1000), Some(Ok((900, 999))));
    assert_eq!(parse_range("bytes=990-2000", 1000), Some(Ok((990, 999))));
    assert_eq!(parse_range("bytes=1000-", 1000), Some(Err(())));
    assert_eq!(parse_range("bytes=5-2", 1000), Some(Err(())));
    assert_eq!(parse_range("bytes=0-1,5-6", 1000), None, "several ranges: the whole file");
    assert_eq!(parse_range("items=0-1", 1000), None);
    assert_eq!(parse_range("bytes=0-", 0), Some(Err(())));
}

#[test]
fn file_mode_stays_in_its_folder() {
    let root = scratch("folder");
    let dir = root.join("site");
    std::fs::create_dir_all(dir.join("css")).unwrap();
    std::fs::write(dir.join("index.html"), "<h1>hi</h1>").unwrap();
    std::fs::write(dir.join("css/a b.css"), "h1{}").unwrap();
    std::fs::write(root.join("secret.txt"), "secret").unwrap();
    #[cfg(unix)]
    std::os::unix::fs::symlink(root.join("secret.txt"), dir.join("link.txt")).unwrap();
    let dir = dir.canonicalize().unwrap();
    assert_eq!(file_in(&dir, "index.html"), Some(dir.join("index.html")));
    assert_eq!(file_in(&dir, ""), Some(dir.join("index.html")), "a folder is its index.html");
    assert_eq!(file_in(&dir, "css/a%20b.css"), Some(dir.join("css/a b.css")));
    assert_eq!(file_in(&dir, "./css/../index.html"), None, "no ..");
    assert_eq!(file_in(&dir, "../secret.txt"), None);
    assert_eq!(file_in(&dir, "%2e%2e/secret.txt"), None, "no encoded .. either");
    assert_eq!(file_in(&dir, "..%2fsecret.txt"), None);
    assert_eq!(file_in(&dir, "missing.css"), None);
    #[cfg(unix)]
    assert_eq!(file_in(&dir, "link.txt"), None, "a symlink out of the folder");
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn file_types_have_their_mime_types() {
    for (name, mime) in [
        ("a.html", "text/html; charset=utf-8"),
        ("a.css", "text/css; charset=utf-8"),
        ("a.js", "text/javascript; charset=utf-8"),
        ("a.svg", "image/svg+xml"),
        ("a.AVIF", "image/avif"),
        ("a.ico", "image/x-icon"),
        ("a.bmp", "image/bmp"),
        ("a.pdf", "application/pdf"),
        ("a.mp4", "video/mp4"),
        ("a.webm", "video/webm"),
        ("a.mov", "video/quicktime"),
        ("a.mp3", "audio/mpeg"),
        ("a.wav", "audio/wav"),
        ("a.m4a", "audio/mp4"),
        ("a.ogg", "audio/ogg"),
        ("a.woff2", "font/woff2"),
        ("a.json", "application/json"),
        ("a.txt", "text/plain; charset=utf-8"),
        ("a.bin", "application/octet-stream"),
    ] {
        assert_eq!(mime_for(Path::new(name)), mime, "{name}");
    }
}

#[test]
fn paths_round_trip_through_urls() {
    assert_eq!(encode_path("a b/ç#?.html"), "a%20b/%C3%A7%23%3F.html");
    assert_eq!(decode_path("a%20b/%C3%A7%23%3F.html").as_deref(), Some("a b/ç#?.html"));
    assert_eq!(decode_path("%zz"), None);
}

fn head(lines: &[(&str, &str)]) -> Head {
    Head {
        method: "GET".into(),
        target: "/app?x=1".into(),
        headers: lines.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect(),
    }
}

#[test]
fn the_target_gets_its_own_host_and_no_fugue_cookie() {
    let req = head(&[
        ("Host", "relay.example:8766"),
        ("Cookie", "fugue_pv=cap; app=1; fugue_wt_ws=session"),
        ("Cookie", "fugue_pv_tunnel=mac-0123456789"),
        ("Origin", "https://relay.example:8766"),
        ("Referer", "https://relay.example:8766/app/page?q"),
        ("X-Forwarded-Proto", "https"),
        ("Connection", "keep-alive"),
        ("Expect", "100-continue"),
        ("Accept", "text/html"),
    ]);
    let out = request_head(&req, 5173);
    assert!(out.starts_with("GET /app?x=1 HTTP/1.1\r\nHost: localhost:5173\r\n"), "{out}");
    assert!(out.contains("\r\nCookie: app=1\r\n"), "{out}");
    assert!(!out.contains("fugue_"), "{out}");
    assert!(out.contains("\r\nOrigin: http://localhost:5173\r\n"), "{out}");
    assert!(out.contains("\r\nReferer: http://localhost:5173/app/page?q\r\n"), "{out}");
    assert!(out.contains("\r\nAccept: text/html\r\n"));
    assert!(!out.to_ascii_lowercase().contains("x-forwarded") && !out.contains("Expect") && !out.contains("keep-alive"), "{out}");
    assert!(out.ends_with("Connection: close\r\n\r\n"), "{out}");

    let ws = head(&[("Host", "127.0.0.1:17778"), ("Upgrade", "websocket"), ("Connection", "Upgrade"), ("Origin", "http://elsewhere.example")]);
    let out = request_head(&ws, 5173);
    assert!(out.ends_with("Connection: Upgrade\r\nUpgrade: websocket\r\n\r\n"), "{out}");
    assert!(out.contains("Origin: http://elsewhere.example\r\n"), "another origin is left as it is: {out}");
}

#[test]
fn answers_lose_frame_blocking_and_fugue_cookies() {
    let raw = b"HTTP/1.1 302 Found\r\nX-Frame-Options: DENY\r\nContent-Security-Policy: default-src 'self'; frame-ancestors 'none'; img-src *\r\n\
Content-Security-Policy: frame-ancestors 'self'\r\nStrict-Transport-Security: max-age=1\r\nClear-Site-Data: \"cookies\"\r\n\
Location: http://localhost:5173/next?a=1\r\nSet-Cookie: app=1; Domain=localhost; Path=/; HttpOnly\r\nSet-Cookie: fugue_wt_ws=x; Path=/\r\n\
Connection: keep-alive\r\nKeep-Alive: timeout=5\r\nContent-Length: 0\r\n\r\n";
    let out = response_head(raw, 5173, false);
    assert!(out.starts_with("HTTP/1.1 302 Found\r\n"), "{out}");
    assert!(out.contains("Content-Security-Policy: default-src 'self'; img-src *\r\n"), "{out}");
    assert_eq!(out.matches("Content-Security-Policy").count(), 1, "one made of frame-ancestors only is dropped: {out}");
    assert!(out.contains("Location: /next?a=1\r\n"), "{out}");
    assert!(out.contains("Set-Cookie: app=1; Path=/; HttpOnly\r\n"), "{out}");
    for gone in ["X-Frame-Options", "Strict-Transport", "Clear-Site-Data", "fugue_wt_ws", "keep-alive", "Keep-Alive"] {
        assert!(!out.contains(gone), "{gone} in {out}");
    }
    assert!(out.ends_with("Content-Length: 0\r\nConnection: close\r\n\r\n"), "{out}");
    // An upgrade keeps its Connection.
    let out = response_head(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n", 5173, true);
    assert!(out.contains("Connection: Upgrade\r\n") && !out.contains("Connection: close"), "{out}");
}

#[test]
fn only_the_targets_own_locations_become_paths() {
    assert_eq!(relative_location("http://localhost:5173/a#b", 5173), "/a#b");
    assert_eq!(relative_location("http://127.0.0.1:5173/", 5173), "/");
    assert_eq!(relative_location("http://[::1]:5173/x", 5173), "/x");
    assert_eq!(relative_location("http://localhost:3000/a", 5173), "http://localhost:3000/a");
    assert_eq!(relative_location("https://example.com/a", 5173), "https://example.com/a");
    assert_eq!(relative_location("/already", 5173), "/already");
}

#[test]
fn the_main_origin_refuses_same_site_api_uploads_and_sockets() {
    let mut h = HeaderMap::new();
    let refused = |h: &HeaderMap, m: Method, p: &str| crate::web_terminal::same_site_refused(&m, p, h);
    // No header (old browsers, CLIs) and same-origin pass.
    assert!(!refused(&h, Method::POST, "/s/abc/nav"));
    h.insert("sec-fetch-site", HeaderValue::from_static("same-origin"));
    assert!(!refused(&h, Method::POST, "/s/abc/nav"));
    for site in ["same-site", "cross-site"] {
        h.insert("sec-fetch-site", HeaderValue::from_str(site).unwrap());
        assert!(refused(&h, Method::POST, "/s/abc/nav"), "{site} POST");
        assert!(refused(&h, Method::GET, "/t/mac-0123456789/s/abc/nav"), "{site} nav GET");
        // A link opened from elsewhere (Feishu) still opens the page.
        assert!(!refused(&h, Method::GET, "/s/abc"), "{site} navigation");
        assert!(!refused(&h, Method::GET, "/w"), "{site} navigation");
        let mut ws = h.clone();
        ws.insert("upgrade", HeaderValue::from_static("websocket"));
        assert!(refused(&ws, Method::GET, "/s/abc/"), "{site} socket");
        assert!(refused(&ws, Method::GET, "/v1/ws"), "{site} socket");
    }
}

#[test]
fn cookies_are_read_from_every_cookie_header() {
    let req = head(&[("Cookie", "a=1; fugue_pv=one"), ("cookie", "fugue_pv=two; fugue_pv=")]);
    assert_eq!(req.cookies(COOKIE).collect::<Vec<_>>(), vec!["one", "two"]);
    assert_eq!(without_fugue_cookies("fugue_pv=1; a=2;  b=3 ; FUGUE_x=4"), "a=2; b=3");
    assert_eq!(cleaned_set_cookie("Fugue_wt=1; Path=/"), None);
}
