//! `permissions.v1`: the server reports and requests the system permissions its terminals get.
//! A stand-in machine answers, so the test never asks macOS' TCC anything.

use fugue_protocol::RpcRequest;
use fugue_server::permissions_rpc::{self, Kind, Probe, Status};
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

fn call(state: &Arc<ServerState>, method: &str, params: Value) -> Result<Value, String> {
    let resp = handle_rpc(
        state,
        RpcRequest {
            id: "t".into(),
            method: method.into(),
            params,
        },
    );
    if resp.ok {
        Ok(resp.result.unwrap())
    } else {
        Err(resp.error.unwrap_or_default())
    }
}

struct Machine {
    opened: Mutex<Vec<String>>,
}

impl Probe for Machine {
    fn platform(&self) -> &'static str {
        "macos"
    }
    fn supported(&self) -> bool {
        true
    }
    fn status(&self, kind: Kind) -> Status {
        match kind {
            Kind::Accessibility => Status::Granted,
            Kind::Automation => Status::Unknown,
            _ => Status::Denied,
        }
    }
    fn prompt(&self, _kind: Kind) -> bool {
        true
    }
    fn open(&self, url: &str) -> bool {
        self.opened.lock().unwrap().push(url.to_string());
        true
    }
    fn identity(&self) -> Value {
        json!({ "bundle_name": "Fugue Server", "responsible_is_self": true })
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_server_reports_and_requests_permissions_over_rpc() {
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let temp = PathBuf::from(format!("/tmp/fg-perm-{short_id}"));
    std::fs::create_dir_all(&temp).unwrap();
    let state = ServerState::new(temp.clone(), None);

    let version = call(&state, "server.version", json!({})).unwrap();
    let features: Vec<String> = serde_json::from_value(version["features"].clone()).unwrap();
    assert!(
        features.contains(&"permissions.v1".to_string()),
        "{features:?}"
    );
    assert!(
        features.contains(&"permissions.helper.v1".to_string()),
        "{features:?}"
    );

    let machine = Arc::new(Machine {
        opened: Mutex::new(vec![]),
    });
    permissions_rpc::set_probe_for_tests(Some(machine.clone()));

    let reply = call(&state, "server.permissions", json!({})).unwrap();
    assert_eq!(reply["platform"], "macos");
    assert_eq!(
        reply["permissions"],
        json!({
            "accessibility": "granted",
            "screen_recording": "denied",
            "full_disk_access": "denied",
            "automation": "unknown",
        })
    );
    assert_eq!(reply["identity"]["bundle_name"], "Fugue Server");

    let asked = call(
        &state,
        "server.permissions.request",
        json!({ "kind": "screen_recording" }),
    )
    .unwrap();
    assert_eq!(asked["prompted"], true);
    assert_eq!(asked["opened_settings"], true);
    assert_eq!(asked["status"], "denied");
    assert_eq!(
        asked["via"], "server",
        "a machine without the helper bundle"
    );
    assert_eq!(machine.opened.lock().unwrap().len(), 1);
    assert_eq!(reply["restart_required"], json!([]));
    assert!(reply["helper_path"].is_null());

    let refused = call(
        &state,
        "server.permissions.request",
        json!({ "kind": "nope" }),
    )
    .unwrap_err();
    assert!(refused.contains("unknown permission kind"), "{refused}");

    permissions_rpc::set_probe_for_tests(None);
    let _ = std::fs::remove_dir_all(&temp);
}

/// The child the server reads Accessibility and Screen Recording in: this checkout's binary with
/// `--permissions-probe` prints both and exits at once, starting no server. It only reads TCC
/// (no prompt, no list entry).
#[cfg(target_os = "macos")]
#[test]
fn the_server_binary_answers_the_permissions_probe() {
    let out = std::process::Command::new(env!("CARGO_BIN_EXE_fugue-server"))
        .arg(permissions_rpc::PROBE_ARGUMENT)
        .env_remove("FUGUE_SERVER_SOCKET")
        .output()
        .unwrap();
    assert!(out.status.success());
    let text = String::from_utf8_lossy(&out.stdout);
    let kinds: Vec<Kind> = permissions_rpc::parse_probe_output(&text)
        .into_iter()
        .map(|(k, _)| k)
        .collect();
    assert_eq!(
        kinds,
        [Kind::Accessibility, Kind::ScreenRecording],
        "{text}"
    );
}
