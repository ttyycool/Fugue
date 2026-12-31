use super::*;
use crate::transport::build_http_router;
use fugue_protocol::{Frame, FrameKind};
use futures_util::{SinkExt, StreamExt};
use tokio::time::{sleep, timeout};
use tokio_tungstenite::{
    connect_async,
    tungstenite::{client::IntoClientRequest, Error, Message},
    MaybeTlsStream, WebSocketStream,
};

type Socket = WebSocketStream<MaybeTlsStream<tokio::net::TcpStream>>;

struct Node {
    state: Arc<ServerState>,
    host: String,
    id: Uuid,
    token: String,
    task: tokio::task::JoinHandle<()>,
}
impl Node {
    async fn new(name: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("fugue-mesh-test-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let state = ServerState::new(dir, None);
        let token = Uuid::new_v4().to_string();
        state.set_auth_token(Some(token.clone()));
        state.start_mesh().unwrap();
        assert!(
            dispatch(&state, "mesh.list", &json!({}), true).unwrap()["enabled"]
                .as_bool()
                .unwrap()
        );
        assert!(!name.is_empty());
        let id = state.mesh.get().unwrap().id;
        let tcp = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let host = format!("ws://{}", tcp.local_addr().unwrap());
        let router = build_http_router(state.clone());
        let task = tokio::spawn(async move { axum::serve(tcp, router).await.unwrap() });
        Self {
            state,
            host,
            id,
            token,
            task,
        }
    }
    fn command(&self, method: &str, params: Value) -> Value {
        dispatch(&self.state, method, &params, true).unwrap()
    }
    fn link(&self, other: &Self) {
        self.save(other, &other.token)
    }
    fn save(&self, other: &Self, token: &str) {
        crate::remote_hosts::dispatch(
            &self.state,
            "remote_hosts.add",
            &json!({"address":other.host,"token":token}),
            true,
        )
        .unwrap();
    }
    fn unlink(&self, other: &Self) {
        let address = other.host.replacen("ws://", "http://", 1);
        let (host, _) = self
            .state
            .remote_hosts()
            .list()
            .into_iter()
            .find(|(h, _)| h.address == address)
            .unwrap();
        crate::remote_hosts::dispatch(
            &self.state,
            "remote_hosts.remove",
            &json!({"id":host.id}),
            true,
        )
        .unwrap();
    }
    fn list(&self) -> Value {
        self.command("mesh.list", json!({}))
    }
    async fn route(&self, other: &Self, hops: usize) -> String {
        timeout(Duration::from_secs(12), async {
            loop {
                let list = self.list();
                let row = list["nodes"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .find(|r| r["id"] == other.id.to_string());
                if let Some(n) = row {
                    if n["hops"] == hops {
                        return n["address"].as_str().unwrap().replacen("http:", "ws:", 1);
                    }
                } else if hops == 0 {
                    return String::new();
                }
                sleep(Duration::from_millis(30)).await;
            }
        })
        .await
        .unwrap_or_else(|_| panic!("no route of {hops} hops: {}", self.list()))
    }
}
impl Drop for Node {
    fn drop(&mut self) {
        self.task.abort();
        let _ = dispatch(&self.state, "mesh.disable", &json!({}), true);
        let _ = std::fs::remove_dir_all(&self.state.state_dir);
    }
}
async fn open(endpoint: &str, token: &str) -> std::result::Result<Socket, Error> {
    let mut req = format!("{endpoint}/v1/ws").into_client_request().unwrap();
    req.headers_mut()
        .insert("Authorization", format!("Bearer {token}").parse().unwrap());
    timeout(Duration::from_secs(12), connect_async(req))
        .await
        .unwrap()
        .map(|(ws, _)| ws)
}
async fn receive(ws: &mut Socket, kind: FrameKind) -> Frame {
    timeout(Duration::from_secs(20), async {
        loop {
            let Message::Binary(bytes) = ws.next().await.unwrap().unwrap() else {
                continue;
            };
            let frame = Frame::decode(&bytes).unwrap();
            if frame.kind == kind {
                return frame;
            }
        }
    })
    .await
    .expect("frame timed out")
}
async fn rpc(ws: &mut Socket, method: &str) -> Value {
    let frame = Frame::json(
        FrameKind::RpcRequest,
        19,
        &json!({"id":"check","method":method,"params":{}}),
    )
    .unwrap();
    ws.send(Message::Binary(frame.encode().unwrap()))
        .await
        .unwrap();
    let result = receive(ws, FrameKind::RpcResponse).await;
    assert_eq!(result.stream_id, 19);
    serde_json::from_slice(&result.payload).unwrap()
}
async fn ping(ws: &mut Socket, size: usize) {
    let data: Vec<u8> = (0..size).map(|n| (n % 251) as u8).collect();
    let frame = Frame::new(FrameKind::Ping, 23, data.clone());
    ws.send(Message::Binary(frame.encode().unwrap()))
        .await
        .unwrap();
    let result = receive(ws, FrameKind::Pong).await;
    assert_eq!(result.stream_id, 23);
    assert_eq!(&result.payload[..], &data[..]);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn five_nodes_reverse_access_and_independent_tokens() {
    let (a, b, c, d, e) = (
        Node::new("A").await,
        Node::new("B").await,
        Node::new("C").await,
        Node::new("D").await,
        Node::new("E").await,
    );
    a.link(&b);
    c.link(&b);
    d.link(&c);
    e.link(&d);
    let endpoint = a.route(&e, 4).await;
    let reverse = e.route(&a, 4).await;
    for n in [&a, &b, &c, &d, &e] {
        assert_eq!(n.list()["nodes"].as_array().unwrap().len(), 4);
        assert!(!n.list().to_string().contains(&b.token));
    }
    assert!(matches!(open(&endpoint,&b.token).await,Err(Error::Http(res)) if res.status()==401));
    let mut fwd = open(&endpoint, &e.token).await.unwrap();
    let mut rev = open(&reverse, &a.token).await.unwrap();
    assert_eq!(
        rpc(&mut fwd, "server.info").await["result"]["state_dir"],
        e.state.state_dir.to_string_lossy().as_ref()
    );
    assert_eq!(
        rpc(&mut rev, "server.info").await["result"]["state_dir"],
        a.state.state_dir.to_string_lossy().as_ref()
    );
    assert_eq!(rpc(&mut rev, "mesh.disable").await["ok"], false);
    ping(&mut fwd, 600_000).await;
    ping(&mut rev, 128_008).await;
    e.state.set_auth_token(Some(Uuid::new_v4().to_string()));
    timeout(Duration::from_secs(4), async {
        while let Some(Ok(msg)) = fwd.next().await {
            if msg.is_close() {
                break;
            }
        }
    })
    .await
    .unwrap();
    assert!(matches!(open(&endpoint,&e.token).await,Err(Error::Http(res)) if res.status()==401));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn shortest_path_reroute_and_recovery_keep_the_same_stream() {
    let (a, b, c) = (
        Node::new("A").await,
        Node::new("B").await,
        Node::new("C").await,
    );
    a.link(&b);
    b.link(&c);
    let addr = a.route(&c, 2).await;
    let mut ws = open(&addr, &c.token).await.unwrap();
    a.link(&c);
    a.route(&c, 1).await;
    ping(&mut ws, 5000).await;
    a.unlink(&c);
    a.route(&c, 2).await;
    ping(&mut ws, 65000).await;
    b.command("mesh.disable", json!({}));
    a.route(&c, 0).await;
    let ((), ()) = tokio::join!(ping(&mut ws, 240_000), async {
        sleep(Duration::from_millis(250)).await;
        b.command("mesh.enable", json!({}));
        a.route(&c, 2).await;
    });
    ping(&mut ws, 17).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn direct_protocol_and_local_only_configuration() {
    let a = Node::new("A").await;
    assert!(dispatch(&a.state, "mesh.list", &json!({}), false).is_err());
    assert!(link_url("ws://example.invalid?token=example").is_err());
    a.command("mesh.disable", json!({}));
    assert!(connect_async(format!("{}/v1/mesh", a.host)).await.is_err());
    let mut direct = open(&a.host, &a.token).await.unwrap();
    assert_eq!(rpc(&mut direct, "mesh.enable").await["ok"], false);
    ping(&mut direct, 32).await;
    assert!(!a.list()["enabled"].as_bool().unwrap());
}

#[tokio::test]
async fn encrypted_payloads_are_bound_to_the_session_and_authenticated() {
    struct Pipe(mpsc::Sender<Vec<u8>>, mpsc::Receiver<Vec<u8>>);
    impl crypto::Wire for Pipe {
        async fn send(&mut self, bytes: Vec<u8>) -> Result<()> {
            self.0.send(bytes).await.context("closed")
        }
        async fn recv(&mut self) -> Result<Vec<u8>> {
            self.1.recv().await.context("closed")
        }
    }
    let (a, ar) = mpsc::channel(4);
    let (b, br) = mpsc::channel(4);
    let mut caller = Pipe(a, br);
    let mut target = Pipe(b, ar);
    let secret = Uuid::new_v4().to_string();
    let key = crypto::key(&secret, b"target");
    assert_ne!(key, crypto::key(&secret, b"link"));
    let (a, b) = tokio::join!(
        crypto::handshake(&mut caller, true, &key, b"session-A"),
        crypto::handshake(&mut target, false, &key, b"session-A")
    );
    let (mut a, mut b) = (a.unwrap(), b.unwrap());
    let data = b"terminal output from the destination";
    let frame = b.seal(data).unwrap();
    assert!(!frame.windows(data.len()).any(|window| window == data));
    let mut corrupt = frame.clone();
    corrupt[0] ^= 1;
    assert!(a.open(&corrupt).is_err());
    assert_eq!(a.open(&frame).unwrap(), data);
    assert!(a.open(&frame).is_err());
    let (a, b) = tokio::join!(
        crypto::handshake(&mut caller, true, &key, b"session-B"),
        crypto::handshake(&mut target, false, &key, b"session-B")
    );
    assert!(b.is_ok());
    assert!(a.unwrap().open(&frame).is_err());
}

#[test]
fn invalid_routes_and_oversized_hops_are_not_forwarded() {
    use route::Route;
    let (me, peer, other, link) = (
        Uuid::new_v4(),
        Uuid::new_v4(),
        Uuid::new_v4(),
        Uuid::new_v4(),
    );
    let mut t = Table::default();
    let entry = |path| Route {
        name: "example".into(),
        path,
    };
    t.add(link, peer, None, None, mpsc::channel(1).0).unwrap();
    assert!(t.replace(me, link, vec![entry(vec![other])]).is_err());
    assert!(t
        .replace(
            me,
            link,
            vec![entry(vec![peer]), entry(vec![peer, other, peer])]
        )
        .is_err());
    t.replace(
        me,
        link,
        vec![entry(vec![peer]), entry(vec![peer, me, other])],
    )
    .unwrap();
    assert_eq!(t.routes().count(), 1);
    let mut bytes = Packet {
        kind: route::DATA,
        src: me,
        dst: other,
        stream: link,
        ttl: 0,
        bytes: vec![],
    }
    .encode();
    assert!(Packet::decode(&bytes).is_err());
    bytes[1] = MAX_HOPS as u8 + 1;
    assert!(Packet::decode(&bytes).is_err());
    assert!(Packet::decode(&bytes[..49]).is_err());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn link_key_rotation_and_fast_relink_leave_one_connection() {
    let (a, b) = (Node::new("A").await, Node::new("B").await);
    a.link(&b);
    a.route(&b, 1).await;
    let keyfile = std::fs::read_to_string(a.state.state_dir.join(FILE)).unwrap();
    assert!(!keyfile.contains(&b.token));
    let next = Uuid::new_v4().to_string();
    b.state.set_auth_token(Some(next.clone()));
    a.route(&b, 0).await;
    for _ in 0..3 {
        a.unlink(&b);
        a.save(&b, &next);
    }
    let endpoint = a.route(&b, 1).await;
    let mut ws = open(&endpoint, &next).await.unwrap();
    ping(&mut ws, 123).await;
    assert_eq!(a.state.mesh.get().unwrap().dialers.lock().len(), 1);
    assert_eq!(a.list()["links"].as_array().unwrap().len(), 1);
    a.command("mesh.disable", json!({}));
    assert!(a.state.mesh.get().unwrap().dialers.lock().is_empty());
}

#[tokio::test]
async fn authenticated_directory_suggestions_never_become_routes() {
    let a = Node::new("a").await;
    let b = Node::new("b").await;
    b.link(&a);
    let gateway = a.route(&b, 1).await;
    let incoming = a.host.replacen("ws://", "http://", 1);
    assert!(a
        .state
        .mesh
        .get()
        .unwrap()
        .table
        .lock()
        .points_back_to_us(b.id, &incoming));
    let save = |state: &ServerState, address: &str, token: &str| {
        crate::remote_hosts::dispatch(
            state,
            "remote_hosts.add",
            &json!({"address":address,"name":"Example","token":token}),
            true,
        )
        .unwrap()
    };
    save(&b.state, "ssh://developer@box.example", "");
    save(&b.state, "https://relay.example/t/example-box", "");
    assert_eq!(a.list()["candidates"], json!([]));
    let saved = save(&a.state, &gateway, &b.token);
    let list = timeout(Duration::from_secs(5), async {
        loop {
            let list = a.list();
            if list["candidates"].as_array().unwrap().len() == 2 {
                break list;
            }
            sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(list["nodes"].as_array().unwrap().len(), 1);
    assert!(!list.to_string().contains(&b.token));
    assert_eq!(a.state.remote_hosts().list().len(), 1);
    crate::remote_hosts::dispatch(
        &a.state,
        "remote_hosts.remove",
        &json!({"id":saved["host"]["id"]}),
        true,
    )
    .unwrap();
    assert_eq!(a.list()["candidates"], json!([]));
}
