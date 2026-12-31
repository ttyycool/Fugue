use super::*;
use serde_json::{json, Value};
use std::{
    fs,
    os::unix::fs::{symlink, PermissionsExt},
    path::PathBuf,
    time::Duration,
};

pub(super) struct Fixture(PathBuf);
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
impl Fixture {
    pub(super) fn new() -> Self {
        let root = PathBuf::from("/tmp").join(format!("plugin-test-{}", uuid::Uuid::new_v4()));
        let dir = root.join("plugins/example");
        fs::create_dir_all(&dir).unwrap();
        for path in [root.join("plugins"), dir.clone()] {
            fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let program = dir.join("run");
        fs::write(&program,r#"#!/usr/bin/python3
import json, os, sys, time
assert not any(key.endswith(('_SECRET','_TOKEN','_PASSWORD','_API_KEY')) or key.startswith('FUGUE_') and not key.startswith('FUGUE_PLUGIN_') for key in os.environ)
assert os.stat(os.environ['FUGUE_PLUGIN_DATA_DIR']).st_mode & 0o777 == 0o700
for line in sys.stdin:
    q=json.loads(line)
    method=q['method']
    if q['id']==1: assert method=='plugin.initialize'
    v=int(os.environ['FUGUE_PLUGIN_PROTOCOL'])
    if v==2:
        if method=='plugin.initialize':
            assert q['params']['protocol_version']==2 and q['params']['capabilities']['notifications']
            assert q['params']['supported_versions']==[1,2]
        def notify(name):
            print(json.dumps({'jsonrpc':'2.0','method':name,'params':{}}),flush=True)
        if method=='first':
            first=q
            notify('inbound.trigger')
            continue
        if method=='second':
            print(json.dumps({'jsonrpc':'2.0','id':q['id'],'result':'second'}),flush=True)
            q=first
        if method=='flood':
            for _ in range(300): notify('inbound.status')
        if method=='reverse': print(json.dumps(q), flush=True)
        if method=='oversize': print('x'*524289,flush=True)
        if method=='large_ok': assert len(q['params']['text'])==300000
        if method=='bad': notify('inbound.send')
        if method=='slow': time.sleep(0.15)
        if method=='crash': sys.exit(1)
    if method=='wrong_id': q['id'] += 1
    if method=='hold':
        from pathlib import Path
        Path('waiting').touch()
        while not Path('release').exists(): time.sleep(0.01)
    if method=='stall': time.sleep(60)
    if method=='large': print('x'*262145, flush=True)
    if method=='noise': sys.stderr.write('sensitive example'*50000)
    result={'plugin_id':'other' if q['params'].get('wrong') else 'example','protocol_version':v,'capabilities':{},'pid':os.getpid()}
    print(json.dumps({'jsonrpc':'2.0','id':q['id'],'result':result}), flush=True)
if os.path.exists('slow_exit'):
    open('closing', 'w').close()
    while not os.path.exists('finish'): time.sleep(0.01)
"#).unwrap();
        fs::set_permissions(program, fs::Permissions::from_mode(0o700)).unwrap();
        let fx = Self(root);
        fx.write(|_| {});
        fs::set_permissions(dir.join("plugin.json"), fs::Permissions::from_mode(0o600)).unwrap();
        fx
    }
    fn write(&self, update: impl FnOnce(&mut Value)) {
        let mut m = json!({"id":"example","name":"Example","version":"1.0.0-beta.1","protocol_version":1,"manifest_version":1,
            "runtime":{"command":"run","transport":"stdio-jsonrpc","lifecycle":"on_demand","idle_timeout_seconds":1},
            "contributes":{"sample":{},"future":{}}});
        update(&mut m);
        fs::write(self.0.join("plugins/example/plugin.json"), m.to_string()).unwrap();
    }
    fn registry(&self) -> PluginRegistry {
        PluginRegistry::new(self.0.join("plugins"), self.0.join("data"))
    }
    pub(super) fn host(&self) -> StdioJsonRpcHost {
        self.registry().resolve_enabled("example", "sample").unwrap()
    }
}

#[test]
fn static_discovery_and_validation() {
    let fx = Fixture::new();
    let registry = fx.registry();
    assert_eq!(registry.discover_with_contribution("sample").len(), 1);
    assert_eq!(fx.host().manifest().runtime.idle_timeout_seconds, 30);
    assert!(!fx.0.join("data").exists());
    for id in ["", "_a", "../a", "builtin", "default-more", "system", "ABC", &"a".repeat(65)] {
        assert!(!validate_plugin_id(id));
    }
    for (key, value) in [
        ("id", json!("other")),
        ("name", json!("a\nb")),
        ("version", json!("01.0.0")),
        ("protocol_version", json!(3)),
        ("manifest_version", json!(2)),
    ] {
        fx.write(|m| m[key] = value);
        assert!(registry.discover_with_contribution("sample").is_empty());
    }
    for (key, value) in [
        ("command", "../run"),
        ("command", "/bin/sh"),
        ("command", "\\run"),
        ("transport", "http"),
        ("lifecycle", "resident"),
    ] {
        fx.write(|m| m["runtime"][key] = json!(value));
        assert!(registry.resolve_enabled("example", "sample").is_err());
        if key != "command" {
            assert!(!registry.discover_with_contribution("sample")[0].compatible());
        }
    }
}

#[test]
fn refuses_writable_or_escaped_program() {
    let fx = Fixture::new();
    let cmd = fx.0.join("plugins/example/run");
    for mode in [0o666, 0o722, 0o775, 0o600] {
        fs::set_permissions(&cmd, fs::Permissions::from_mode(mode)).unwrap();
        assert!(fx.registry().discover_with_contribution("sample").is_empty());
    }
    fs::remove_file(&cmd).unwrap();
    symlink("/bin/sh", &cmd).unwrap();
    assert!(fx.registry().discover_with_contribution("sample").is_empty());
}

#[test]
fn refuses_writable_manifest_and_every_parent_of_the_command() {
    let fx = Fixture::new();
    let root = fx.0.join("plugins");
    let dir = root.join("example");
    let bin = dir.join("bin");
    let nested = bin.join("tools");
    let manifest = dir.join("plugin.json");
    fs::create_dir_all(&nested).unwrap();
    for path in [&bin, &nested] {
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
    }
    fs::rename(dir.join("run"), nested.join("run")).unwrap();
    fx.write(|m| m["runtime"]["command"] = json!("bin/tools/run"));
    let registry = fx.registry();
    let valid = || registry.resolve_enabled("example", "sample").is_ok();
    assert!(valid());
    for (path, mode) in
        [(&manifest, 0o666), (&manifest, 0o664), (&root, 0o777), (&dir, 0o775), (&bin, 0o777), (&nested, 0o757)]
    {
        let original = path.metadata().unwrap().permissions();
        fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
        assert!(!valid(), "accepted {path:?} with mode {mode:o}");
        assert!(registry.discover_with_contribution("sample").is_empty());
        fs::set_permissions(path, original).unwrap();
        assert!(valid());
    }
    fs::rename(&manifest, dir.join("other.json")).unwrap();
    symlink("other.json", &manifest).unwrap();
    assert!(!valid());
}

pub(super) async fn pid(host: &StdioJsonRpcHost) -> u64 {
    host.call("noise", json!({}), Duration::from_secs(4), |_| true).await.unwrap().0["pid"].as_u64().unwrap()
}

#[tokio::test]
async fn reuses_drains_and_restarts_after_timeout_and_bad_frame() {
    let fx = Fixture::new();
    let host = fx.host();
    let a = pid(&host).await;
    assert_eq!(a, pid(&host).await);
    assert!(matches!(host.call("stall", json!({}), Duration::from_millis(80), |_| true).await, Err(RpcError::Timeout)));
    let b = pid(&host).await;
    assert_ne!(a, b);
    assert!(matches!(host.call("large", json!({}), Duration::from_secs(3), |_| true).await, Err(RpcError::Protocol)));
    assert_ne!(b, pid(&host).await);
    host.shutdown().await;
    assert!(host.call("noise", json!({}), Duration::from_secs(1), |_| true).await.is_err());
}

#[tokio::test]
async fn idle_reap() {
    let fx = Fixture::new();
    let host = fx.host();
    let a = pid(&host).await;
    tokio::task::yield_now().await;
    tokio::time::pause();
    tokio::time::advance(Duration::from_secs(31)).await;
    tokio::task::yield_now().await;
    tokio::time::resume();
    assert_ne!(a, pid(&host).await);
    host.shutdown().await;
}

#[tokio::test]
async fn verifies_handshake_ids_and_rechecks_program_at_launch() {
    let fx = Fixture::new();
    let host = fx.host().with_initialize(json!({"wrong":true}));
    assert!(matches!(host.call("read", json!({}), Duration::from_secs(2), |_| true).await, Err(RpcError::Protocol)));
    let host = fx.host();
    assert!(matches!(
        host.call("wrong_id", json!({}), Duration::from_secs(2), |_| true).await,
        Err(RpcError::Protocol)
    ));
    fs::set_permissions(fx.0.join("plugins/example/run"), fs::Permissions::from_mode(0o777)).unwrap();
    assert!(matches!(host.call("read", json!({}), Duration::from_secs(2), |_| true).await, Err(RpcError::Unavailable)));
}

#[tokio::test]
async fn serializes_concurrent_requests_and_survives_capability_refusal() {
    let fx = Fixture::new();
    let host = fx.host();
    let (a, b) = tokio::join!(pid(&host), pid(&host));
    assert_eq!(a, b);
    assert!(matches!(
        host.call("stall", json!({}), Duration::from_millis(50), |_| false).await,
        Err(RpcError::Unsupported)
    ));
    assert_eq!(a, pid(&host).await);
    host.shutdown().await;
}

impl Fixture {
    fn duplex(&self) -> std::sync::Arc<StdioJsonRpcHost> {
        self.write(|m| {
            m["protocol_version"] = json!(2);
            m["runtime"]["lifecycle"] = json!("resident");
            m["contributes"] = json!({"feishu.send_as_user":{}, "feishu.personal_trigger":{}});
        });
        let registry = self.registry();
        assert_eq!(registry.discover_with_contribution("feishu.personal_trigger").len(), 1);
        registry.resolve_enabled("example", "feishu.send_as_user").unwrap().into()
    }
}

#[tokio::test]
async fn duplex_reentrant_notification_out_of_order_response_and_slow_consumer() {
    let fx = Fixture::new();
    let host = fx.duplex();
    let mut rx = host.notifications();
    let budget = Duration::from_secs(3);
    let first = host.call("first", json!({}), budget, |_| true);
    let nested = async {
        assert_eq!(rx.recv().await.unwrap()["method"], "inbound.trigger");
        host.call("second", json!({}), budget, |_| true).await.unwrap()
    };
    let (first, second) = tokio::time::timeout(budget, async { tokio::join!(first, nested) }).await.unwrap();
    assert_eq!(second.0, "second");
    let child = first.unwrap().0["pid"].as_u64().unwrap();
    host.call("flood", json!({}), budget, |_| true).await.unwrap();
    assert_eq!(rx.len(), 256);
    assert!(matches!(host.call("slow", json!({}), Duration::from_millis(25), |_| true).await, Err(RpcError::Timeout)));
    assert_eq!(pid(&host).await, child);
    host.call("large_ok", json!({"text":"a".repeat(300000)}), budget, |_| true).await.unwrap();
    for method in ["reverse", "bad", "wrong_id", "oversize"] {
        assert!(matches!(host.call(method, json!({}), budget, |_| true).await, Err(RpcError::Protocol)));
    }
    assert_ne!(pid(&host).await, child);
    host.shutdown().await;
}

#[tokio::test]
async fn resident_waits_for_login_and_restarts_after_crash() {
    use std::sync::Arc;
    let fx = Fixture::new();
    let host = fx.duplex();
    let sup = Arc::new(ResidentSupervisor::new(host.clone()));
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
    let callback = host.clone();
    let runner = sup.clone();
    let task = tokio::spawn(async move {
        let calls = std::sync::atomic::AtomicUsize::new(0);
        runner
            .run(
                || async {
                    if calls.fetch_add(1, std::sync::atomic::Ordering::Relaxed) == 0 {
                        return Err(RpcError::Remote { code: "not_authorized".into(), message: String::new() });
                    }
                    pid(&callback).await;
                    Ok(())
                },
                |s| tx.send(s).unwrap(),
                "stop",
                json!({}),
            )
            .await;
    });
    use ResidentState::*;
    assert_eq!(rx.recv().await, Some(Starting));
    assert_eq!(rx.recv().await, Some(WaitingForAuth));
    assert!(tokio::time::timeout(Duration::from_millis(1300), rx.recv()).await.is_err());
    sup.login();
    assert_eq!(rx.recv().await, Some(Starting));
    assert_eq!(rx.recv().await, Some(Running));
    let first = pid(&host).await;
    assert!(host.call("crash", json!({}), Duration::from_secs(3), |_| true).await.is_err());
    assert_eq!(rx.recv().await, Some(Backoff { attempt: 0 }));
    assert_eq!(rx.recv().await, Some(Starting));
    assert_eq!(rx.recv().await, Some(Running));
    assert_ne!(first, pid(&host).await);
    sup.stop(true);
    task.await.unwrap();
    assert_eq!(rx.recv().await, Some(Retired));
}

#[tokio::test]
async fn v2_rechecks_the_lifecycle_and_protocol_before_spawn() {
    let fx = Fixture::new();
    for version in [1, 2] {
        let host = fx.duplex();
        fx.write(|m| {
            m["protocol_version"] = json!(version);
            m["contributes"] = json!({"feishu.send_as_user":{},"feishu.personal_trigger":{}});
        });
        assert!(matches!(
            host.call("read", json!({}), Duration::from_secs(1), |_| true).await,
            Err(RpcError::Unavailable)
        ));
    }
}

#[tokio::test]
async fn reverse_request_fails_all_in_flight_calls() {
    let fx = Fixture::new();
    let host = fx.duplex();
    let mut events = host.notifications();
    let budget = Duration::from_secs(3);
    let first = host.call("first", json!({}), budget, |_| true);
    let bad = async {
        events.recv().await.unwrap();
        host.call("reverse", json!({}), budget, |_| true).await
    };
    let (a, b) = tokio::time::timeout(budget, async { tokio::join!(first, bad) }).await.unwrap();
    assert!(matches!(a, Err(RpcError::Protocol)));
    assert!(matches!(b, Err(RpcError::Protocol)));
    host.shutdown().await;
}
