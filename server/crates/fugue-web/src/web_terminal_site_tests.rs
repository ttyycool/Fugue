use super::*;

fn site(via: Option<&str>, tls: bool, host: &str, port: u16) -> Site {
    Site { via: via.map(str::to_string), tls, host: host.into(), port }
}

/// `http://localhost:<port>` of this machine.
fn here(port: u16) -> Site {
    site(None, false, "localhost", port)
}

#[test]
fn a_site_is_on_the_loopback_or_the_local_network() {
    let of = |url: &str| Site::of(url, None);
    assert_eq!(of("http://localhost:5173/app?x=1#top"), Ok((here(5173), "/app?x=1#top".into())));
    for (url, port) in [("http://127.0.0.1:8000", 8000), ("http://[::1]:3000/", 3000), ("http://0.0.0.0:4000/", 4000), ("http://app.localhost:1/", 1), ("http://localhost/", 80)] {
        assert_eq!(of(url), Ok((here(port), "/".into())), "{url}");
    }
    assert_eq!(of("https://localhost:8443/"), Ok((site(None, true, "localhost", 8443), "/".into())));
    for host in ["10.1.2.3", "172.16.0.1", "192.168.1.5", "169.254.1.1", "100.64.0.1", "nas", "printer.local", "db.internal", "box.home.arpa", "tv.lan"] {
        assert_eq!(of(&format!("http://{host}:81/a")), Ok((site(None, false, host, 81), "/a".into())), "{host}");
    }
    assert_eq!(of("https://[fd00::5]/"), Ok((site(None, true, "fd00::5", 443), "/".into())));
    for url in ["http://example.com:5173/", "https://8.8.8.8/", "http://172.32.0.1/", "http://100.128.0.1/", "http://[2001:db8::1]/", "http://local.example/"] {
        assert_eq!(of(url), Err("host"), "{url} is opened directly");
    }
    assert_eq!(of("ftp://localhost/"), Err("scheme"));
    assert_eq!(of("file:///etc/passwd"), Err("scheme"));
    assert_eq!(of("not a link"), Err("url"));
}

#[test]
fn this_machines_names_are_its_loopback_only_here() {
    let Some(name) = host_names().last() else { return };
    let url = format!("http://{name}:9000/");
    assert_eq!(Site::of(&url, None), Ok((here(9000), "/".into())));
    // On another machine the name is another one's: this machine's address there, if any.
    assert!(!Site::of(&url, Some("H")).is_ok_and(|(s, _)| s.is_loopback()));
}

#[test]
fn addresses_are_written_as_browsers_do() {
    assert_eq!(site(None, false, "nas.lan", 80).origin(), "http://nas.lan");
    assert_eq!(site(None, true, "nas.lan", 443).origin(), "https://nas.lan");
    assert_eq!(site(None, true, "nas.lan", 80).origin(), "https://nas.lan:80");
    assert_eq!(site(None, false, "fd00::5", 81).origin(), "http://[fd00::5]:81");
}

#[tokio::test]
async fn public_addresses_and_fugues_own_ports_are_never_connected_to() {
    let free = |_: u16| false;
    assert_eq!(dial_private("192.0.2.1", 80, &free).await.err(), Some(DialError::Refused));
    assert_eq!(dial_private("8.8.8.8", 53, &free).await.err(), Some(DialError::Refused));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    assert!(dial_private("localhost", port, &free).await.is_ok());
    assert_eq!(dial_private("localhost", port, &|p| p == port).await.err(), Some(DialError::Refused));
    // A port that is held and not listened on: a freed one may be another test's by now.
    let held = tokio::net::TcpSocket::new_v4().unwrap();
    held.bind("127.0.0.1:0".parse().unwrap()).unwrap();
    let port = held.local_addr().unwrap().port();
    assert_eq!(dial_private("127.0.0.1", port, &free).await.err(), Some(DialError::Unreachable));
}

#[tokio::test]
async fn a_redirect_to_another_site_of_the_machine_is_opened_the_same_way() {
    let onward: Onward = Arc::new(|site, path| Box::pin(async move { Some(format!("<{} {} {path}>", site.via.as_deref().unwrap_or("-"), site.origin())) }));
    let from = site(Some("H"), false, "10.0.0.5", 80);
    let to = |location: &str| format!("HTTP/1.1 302 Found\r\nLocation: {location}\r\n\r\n");
    let moved = |location: &str| {
        let (raw, from, onward) = (to(location), from.clone(), onward.clone());
        async move { moved_on(raw.as_bytes(), &from, Some(&onward)).await }
    };
    assert_eq!(moved("https://10.0.0.5/login").await.as_deref(), Some("<H https://10.0.0.5 /login>"));
    assert_eq!(moved("http://10.0.0.5/login").await, None, "its own: a path");
    assert_eq!(moved("/login").await, None);
    assert_eq!(moved("https://login.example.com/").await, None, "the internet: opened directly");
    let out = response_head(to("https://10.0.0.5/x").as_bytes(), &from, false, false, Some("http://localhost:1/x"));
    assert!(out.contains("Location: http://localhost:1/x\r\n"), "{out}");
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
    let out = request_head(&req, &here(5173));
    assert!(out.starts_with("GET /app?x=1 HTTP/1.1\r\nHost: localhost:5173\r\n"), "{out}");
    assert!(out.contains("\r\nCookie: app=1\r\n"), "{out}");
    assert!(!out.contains("fugue_"), "{out}");
    assert!(out.contains("\r\nOrigin: http://localhost:5173\r\n"), "{out}");
    assert!(out.contains("\r\nReferer: http://localhost:5173/app/page?q\r\n"), "{out}");
    assert!(out.contains("\r\nAccept: text/html\r\n"));
    assert!(!out.to_ascii_lowercase().contains("x-forwarded") && !out.contains("Expect") && !out.contains("keep-alive"), "{out}");
    assert!(out.ends_with("Connection: close\r\n\r\n"), "{out}");

    let ws = head(&[("Host", "127.0.0.1:17778"), ("Upgrade", "websocket"), ("Connection", "Upgrade"), ("Origin", "http://elsewhere.example")]);
    let out = request_head(&ws, &here(5173));
    assert!(out.ends_with("Connection: Upgrade\r\nUpgrade: websocket\r\n\r\n"), "{out}");
    assert!(out.contains("Origin: http://elsewhere.example\r\n"), "another origin is left as it is: {out}");
}

#[test]
fn answers_lose_frame_blocking_and_fugue_cookies() {
    let raw = b"HTTP/1.1 302 Found\r\nX-Frame-Options: DENY\r\nContent-Security-Policy: default-src 'self'; frame-ancestors 'none'; img-src *\r\n\
Content-Security-Policy: frame-ancestors 'self'\r\nStrict-Transport-Security: max-age=1\r\nClear-Site-Data: \"cookies\"\r\n\
Location: http://localhost:5173/next?a=1\r\nSet-Cookie: app=1; Domain=localhost; Path=/; HttpOnly\r\nSet-Cookie: fugue_wt_ws=x; Path=/\r\n\
Connection: keep-alive\r\nKeep-Alive: timeout=5\r\nContent-Length: 0\r\n\r\n";
    let out = response_head(raw, &here(5173), false, true, None);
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
    let out = response_head(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n", &here(5173), true, true, None);
    assert!(out.contains("Connection: Upgrade\r\n") && !out.contains("Connection: close"), "{out}");
}

#[test]
fn only_the_targets_own_locations_become_paths() {
    assert_eq!(relative_location("http://localhost:5173/a#b", &here(5173)), "/a#b");
    assert_eq!(relative_location("http://127.0.0.1:5173/", &here(5173)), "/");
    assert_eq!(relative_location("http://[::1]:5173/x", &here(5173)), "/x");
    assert_eq!(relative_location("http://localhost:3000/a", &here(5173)), "http://localhost:3000/a");
    assert_eq!(relative_location("https://example.com/a", &here(5173)), "https://example.com/a");
    assert_eq!(relative_location("/already", &here(5173)), "/already");
}

#[test]
fn cookies_are_read_from_every_cookie_header() {
    let req = head(&[("Cookie", "a=1; fugue_pv=one"), ("cookie", "fugue_pv=two; fugue_pv=")]);
    assert_eq!(req.cookies("fugue_pv").collect::<Vec<_>>(), vec!["one", "two"]);
    assert_eq!(without_fugue_cookies("fugue_pv=1; a=2;  b=3 ; FUGUE_x=4"), "a=2; b=3");
    assert_eq!(cleaned_set_cookie("Fugue_wt=1; Path=/", true), None);
    let cookie = "sid=1; Domain=nas.lan; Path=/; Secure; HttpOnly; SameSite=None";
    assert_eq!(cleaned_set_cookie(cookie, true).as_deref(), Some("sid=1; Path=/; Secure; HttpOnly; SameSite=None"));
    assert_eq!(cleaned_set_cookie(cookie, false).as_deref(), Some("sid=1; Path=/; HttpOnly"), "plain HTTP on this side");
}
