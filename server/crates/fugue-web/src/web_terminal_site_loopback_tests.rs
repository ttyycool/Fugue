use super::*;

fn asked(method: &str, lines: &[(&str, &str)]) -> bool {
    let mut raw = format!("{method} / HTTP/1.1\r\n");
    for (name, value) in lines {
        raw.push_str(&format!("{name}: {value}\r\n"));
    }
    welcome(&parse_request(raw.as_bytes()).unwrap(), 5173, 5173)
}

#[test]
fn only_this_machines_pages_and_its_users_clicks_are_answered() {
    let host = ("Host", "localhost:5173");
    let cross = ("Sec-Fetch-Site", "cross-site");
    assert!(asked("GET", &[host]), "a client that is no browser");
    assert!(asked("GET", &[("Host", "127.0.0.1:5173")]));
    assert!(asked("GET", &[("Host", "[::1]:5173")]));
    assert!(asked("POST", &[host, ("Sec-Fetch-Site", "same-origin"), ("Origin", "http://localhost:5173")]));
    // A page on another port of the loopback, by either name.
    assert!(asked("POST", &[host, ("Sec-Fetch-Site", "same-site"), ("Origin", "http://localhost:3000")]));
    assert!(asked("POST", &[host, cross, ("Origin", "http://127.0.0.1:3000")]));
    assert!(asked("GET", &[host, cross, ("Referer", "http://127.0.0.1:3000/")]));
    // A link followed from the internet (a chat, a login's way back), and nothing else from there.
    let navigate = [("Sec-Fetch-Mode", "navigate"), ("Sec-Fetch-Dest", "document")];
    assert!(asked("GET", &[host, cross, navigate[0], navigate[1]]));
    assert!(!asked("POST", &[host, cross, navigate[0], navigate[1], ("Origin", "https://example.com")]));
    assert!(!asked("GET", &[host, cross, navigate[0], ("Sec-Fetch-Dest", "iframe")]));
    assert!(!asked("GET", &[host, cross]));
    assert!(!asked("GET", &[host, ("Upgrade", "websocket"), ("Origin", "https://example.com")]), "without Sec-Fetch-Site");
    // A name of the internet that points at 127.0.0.1, or another port's.
    assert!(!asked("GET", &[("Host", "rebind.example.com:5173")]));
    assert!(!asked("GET", &[("Host", "localhost:5174")]));
    assert!(!asked("GET", &[]));
}

#[test]
fn a_service_worker_stays_on_the_sites_own_port() {
    let req = parse_request(b"GET /sw.js HTTP/1.1\r\nHost: localhost:5173\r\nService-Worker: script\r\n").unwrap();
    assert!(welcome(&req, 5173, 5173));
    assert!(!welcome(&req, 5173, 8080));
}

#[tokio::test]
async fn a_site_keeps_its_port_unless_something_here_has_it() {
    let via: DialVia = Arc::new(|_, _, _| Box::pin(async { Err(DialError::HostOffline) }));
    let onward: Onward = Arc::new(|_, _| Box::pin(async { None }));
    let open = |host: &str, port| Served::open(Site { via: Some("H".into()), tls: false, host: host.into(), port }, via.clone(), onward.clone());
    let taken = TcpListener::bind("0.0.0.0:0").await.unwrap();
    let port = taken.local_addr().unwrap().port();
    let served = open("localhost", port).await.unwrap();
    assert_ne!(served.port(), port, "a local server keeps its visitors");
    drop(taken);
    let served = open("localhost", port).await.unwrap();
    assert_eq!(served.port(), port);
    assert!(TcpStream::connect(("127.0.0.1", port)).await.is_ok());
    drop(served);
    assert_ne!(open("192.168.1.5", port).await.unwrap().port(), port, "an address of the network has no port here");
}
