use super::*;
use axum::http::{HeaderValue, Method};

fn port(port: u16) -> Scope {
    Scope::Site(Site { via: None, tls: false, host: "localhost".into(), port })
}

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("fg-pv-{name}-{}", &uuid::Uuid::new_v4().simple().to_string()[..8]));
    std::fs::create_dir_all(&dir).unwrap();
    dir.canonicalize().unwrap()
}

#[test]
fn a_ticket_is_single_use_short_lived_and_for_its_own_mount() {
    let pv = PreviewState::default();
    let t = pv.issue(port(5173), "/".into(), None);
    let (token, scope, target) = pv.redeem(&t, None).expect("first use");
    assert_eq!((scope, target.as_str()), (port(5173), "/"));
    assert_eq!(pv.cap(&token), Some(port(5173)));
    assert!(pv.redeem(&t, None).is_none(), "used once");
    assert!(pv.cap("not-a-token").is_none());

    let t = pv.issue(port(5173), "/".into(), None);
    pv.expire_tickets();
    assert!(pv.redeem(&t, None).is_none(), "expired");

    // A ticket issued for a relay's tunnel is not good on another mount (nor directly).
    let t = pv.issue(port(5173), "/".into(), Some("mac-0123456789".into()));
    assert!(pv.redeem(&t, None).is_none());
    let t = pv.issue(port(5173), "/".into(), Some("mac-0123456789".into()));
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
