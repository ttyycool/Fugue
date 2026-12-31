use super::*;
use serde_json::{json, Value};
use std::{
    fs,
    os::unix::fs::{symlink, PermissionsExt},
    path::PathBuf,
    time::Duration,
};

struct Fixture(PathBuf);
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
impl Fixture {
    fn new() -> Self {
        let root = PathBuf::from("/tmp").join(format!("plugin-test-{}", uuid::Uuid::new_v4()));
        let dir = root.join("plugins/example");
        fs::create_dir_all(&dir).unwrap();
        let program = dir.join("run");
        fs::write(&program,r#"#!/usr/bin/python3
import json, os, sys, time
assert not any(key.endswith(('_SECRET','_TOKEN','_PASSWORD','_API_KEY')) or key.startswith('FUGUE_') and not key.startswith('FUGUE_PLUGIN_') for key in os.environ)
assert os.stat(os.environ['FUGUE_PLUGIN_DATA_DIR']).st_mode & 0o777 == 0o700
for line in sys.stdin:
    q=json.loads(line)
    method=q['method']
    if q['id']==1: assert method=='plugin.initialize'
    if method=='wrong_id': q['id'] += 1
    if method=='stall': time.sleep(60)
    if method=='large': print('x'*262145, flush=True)
    if method=='noise': sys.stderr.write('sensitive example'*50000)
    result={'plugin_id':'other' if q['params'].get('wrong') else 'example','protocol_version':1,'capabilities':{},'pid':os.getpid()}
    print(json.dumps({'jsonrpc':'2.0','id':q['id'],'result':result}), flush=True)
"#).unwrap();
        fs::set_permissions(program, fs::Permissions::from_mode(0o700)).unwrap();
        let fx = Self(root);
        fx.write(|_| {});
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
    fn host(&self) -> StdioJsonRpcHost {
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
        ("protocol_version", json!(2)),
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

async fn pid(host: &StdioJsonRpcHost) -> u64 {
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
