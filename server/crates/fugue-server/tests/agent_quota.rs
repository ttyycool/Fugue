//! `agent.quota` RPC and `agent.quota_changed` event (`agent_quota.v1`): local-only account
//! quota aggregation for Codex, Claude Code and Antigravity (zero network calls).
#![cfg(unix)]

use fugue_agents::app_server::CodexRateLimitsUpdate;
use fugue_cli::statusline::{self, Snapshot as StatuslineSnapshot};
use fugue_protocol::{
    QuotaWindowSnapshot, RpcRequest, AGENT_QUOTA_CHANGED_EVENT, AGENT_QUOTA_FEATURE,
};
use fugue_server::agent_quota::{self, AgentQuotaStore};
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

fn temp_dir(tag: &str) -> PathBuf {
    let id = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let dir = PathBuf::from(format!("/tmp/fg-quota-{tag}-{id}"));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(
        state,
        RpcRequest {
            id: "q".into(),
            method: method.into(),
            params,
        },
    );
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn agent_quota_rpc_serves_three_supported_agents_and_emits_changes() {
    let dir = temp_dir("rpc");
    let statusline_dir = dir.join("statusline");
    let codex_sessions = dir.join("codex-sessions");
    let day = codex_sessions.join("2026/12/21");
    std::fs::create_dir_all(&day).unwrap();

    // 1. Seed a Codex rollout in the past (ProMax: primary=7d, secondary=null).
    std::fs::write(
        day.join("rollout-2026-12-21T01-04-48-11111111-1111-4111-8111-111111111111.jsonl"),
        json!({
            "timestamp": "2026-12-21T01:10:00Z",
            "type": "event_msg",
            "payload": {
                "type": "token_count",
                "info": {"model_context_window": 475000},
                "rate_limits": {
                    "limit_id": "codex",
                    "primary": {"used_percent": 14.0, "window_minutes": 10080, "resets_at": 1798367886},
                    "secondary": null,
                    "plan_type": "promax"
                }
            }
        })
        .to_string(),
    )
    .unwrap();

    // 2. Seed Claude & Antigravity statusline account snapshots.
    let now_ms = 1_797_836_500_000i64;
    let claude = StatuslineSnapshot::parse(
        json!({
            "model": {"id": "claude-opus-5-5", "display_name": "Opus 5.5"},
            "rate_limits": {
                "five_hour": {"used_percentage": 6, "resets_at": 1_797_840_000},
                "seven_day": {"used_percentage": 18, "resets_at": 1_797_948_000}
            }
        })
        .to_string()
        .as_bytes(),
        Some("claude"),
        now_ms,
    )
    .unwrap();
    statusline::write_account_if_changed(&claude, &statusline_dir, statusline::WRITE_DEDUPE_MS).unwrap();

    let agy = StatuslineSnapshot::parse(
        json!({
            "product": "antigravity",
            "model": {"id": "gemini-4-neon-xhigh", "display_name": "Gemini 4 Neon (XHigh)"},
            "quota": {
                "gemini-neon-5h": {"remaining_fraction": 0.95, "reset_in_seconds": 7_200},
                "gemini-weekly": {"remaining_fraction": 0.85, "reset_time": "2027-01-20T00:00:00Z"},
                "3p-5h": {"remaining_fraction": 0.60, "reset_in_seconds": 3_600}
            }
        })
        .to_string()
        .as_bytes(),
        Some("agy"),
        now_ms,
    )
    .unwrap();
    statusline::write_account_if_changed(&agy, &statusline_dir, statusline::WRITE_DEDUPE_MS).unwrap();

    let state = ServerState::new(dir.join("state"), None);
    state.set_agent_quota_store(Arc::new(AgentQuotaStore::with_dirs(
        statusline_dir.clone(),
        Some(codex_sessions.clone()),
    )));

    // server.version advertises agent_quota.v1
    let version = rpc(&state, "server.version", json!({}));
    assert!(version["features"].as_array().unwrap().contains(&json!(AGENT_QUOTA_FEATURE)));

    // agent.quota returns codex, claude, agy
    let resp = rpc(&state, "agent.quota", json!({}));
    assert_eq!(resp["supported_agents"], json!(["codex", "claude", "agy"]));
    let quotas = resp["quotas"].as_object().unwrap();
    assert_eq!(quotas.len(), 3);
    assert_eq!(quotas["codex"]["windows"][0]["window_minutes"], json!(10080));
    assert_eq!(quotas["codex"]["plan_type"], json!("promax"));
    assert_eq!(quotas["claude"]["windows"].as_array().unwrap().len(), 2);
    assert_eq!(quotas["agy"]["buckets"].as_object().unwrap().len(), 3);

    // Filtering by unsupported agents yields an empty map without error.
    let unsupported = rpc(&state, "agent.quota", json!({"agents": ["cursor", "traex"]}));
    assert!(unsupported["quotas"].as_object().unwrap().is_empty());

    // Passive Codex app-server push (the default home's endpoint) emits agent.quota_changed immediately.
    let mut rx = state.subscribe_events();
    state.record_codex_rate_limits(
        CodexRateLimitsUpdate {
            windows: vec![QuotaWindowSnapshot {
                id: "primary".into(),
                window_minutes: 300,
                used_percent: 25.0,
                resets_at_ms: Some(1_800_000_000_000),
                reset_relative: false,
            }],
            plan_type: Some("pro".into()),
            credits: None,
        },
        None,
    );
    let ev = tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            let e = rx.recv().await.unwrap();
            if e.event == AGENT_QUOTA_CHANGED_EVENT && e.payload["agent"] == "codex" {
                return e;
            }
        }
    })
    .await
    .expect("agent.quota_changed emitted for codex push");
    assert_eq!(ev.payload["quota"]["source"], json!("codex_app_server"));
    assert_eq!(ev.payload["quota"]["windows"][0]["used_percent"], json!(25.0));

    // Watcher picks up an updated Claude statusline account file and emits agent.quota_changed.
    let watcher = agent_quota::spawn_watcher(&state, Duration::from_millis(50));
    let claude_v2 = StatuslineSnapshot::parse(
        json!({
            "model": {"id": "claude-opus-5-5"},
            "rate_limits": {
                "five_hour": {"used_percentage": 19, "resets_at": 1_797_840_000},
                "seven_day": {"used_percentage": 20, "resets_at": 1_797_948_000}
            }
        })
        .to_string()
        .as_bytes(),
        Some("claude"),
        now_ms + 45_000,
    )
    .unwrap();
    statusline::write_account_if_changed(&claude_v2, &statusline_dir, statusline::WRITE_DEDUPE_MS).unwrap();
    let ev2 = tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            let e = rx.recv().await.unwrap();
            if e.event == AGENT_QUOTA_CHANGED_EVENT && e.payload["agent"] == "claude" {
                return e;
            }
        }
    })
    .await
    .expect("watcher emitted agent.quota_changed for claude");
    assert_eq!(ev2.payload["quota"]["windows"][0]["used_percent"], json!(19.0));

    watcher.abort();
    let _ = std::fs::remove_dir_all(dir);
}

fn rate_limit_line(ts: &str, percent: f64) -> String {
    json!({
        "timestamp": ts,
        "type": "event_msg",
        "payload": {
            "type": "token_count",
            "rate_limits": {"primary": {"used_percent": percent, "window_minutes": 300, "resets_at": 1798350000}}
        }
    })
    .to_string()
}

fn codex_percent(state: &Arc<ServerState>) -> Value {
    rpc(state, "agent.quota", json!({"agents": ["codex"]}))["quotas"]["codex"]["windows"][0]["used_percent"].clone()
}

/// A Codex resumed in a tab keeps writing the rollout of the day its session started, older than
/// the 14 date folders the scan reads: the rollout its process holds open still feeds the quota.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_running_codex_resumed_from_an_old_day_feeds_the_quota() {
    let dir = temp_dir("resumed");
    let home = dir.join("home/.codex");
    let sessions = home.join("sessions");
    for day in 1..=15 {
        std::fs::create_dir_all(sessions.join(format!("2026/12/{day:02}"))).unwrap();
    }
    std::fs::write(
        sessions.join("2026/12/15/rollout-2026-12-15T00-30-00-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.jsonl"),
        rate_limit_line("2026-12-15T01:00:00Z", 11.0) + "\n",
    )
    .unwrap();
    let thread = "0b1c2d3e-4f50-4617-8899-aabbccddeeff";
    std::fs::write(
        sessions.join(format!("2026/12/01/rollout-2026-12-01T09-00-00-{thread}.jsonl")),
        [rate_limit_line("2026-12-01T09:05:00Z", 5.0), rate_limit_line("2026-12-15T02:00:00Z", 77.0)].join("\n") + "\n",
    )
    .unwrap();
    std::fs::create_dir_all(home.join("thread-writer-locks")).unwrap();
    let lock = home.join(format!("thread-writer-locks/{thread}.lock"));
    std::fs::write(&lock, "").unwrap();

    let state = ServerState::new(dir.join("state"), None);
    state.set_agent_quota_store(Arc::new(AgentQuotaStore::with_dirs(dir.join("statusline"), Some(sessions.clone()))));
    assert_eq!(codex_percent(&state), json!(11.0), "the scan of recent days alone");

    // A stand-in named `codex` (sleep, not the real CLI) that reads its input raw, as Codex's
    // terminal UI does, and holds the thread's writer lock open, as Codex does.
    let bin = dir.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let codex = bin.join("codex");
    std::os::unix::fs::symlink("/bin/sleep", &codex).unwrap();
    rpc(
        &state,
        "session.create",
        json!({ "cwd": dir.to_string_lossy(), "cols": 80, "rows": 24, "command": [
            "/bin/sh", "-c", "exec 3<\"$1\"; stty -icanon -echo; exec \"$0\" 3600",
            codex.to_string_lossy(), lock.to_string_lossy()] }),
    );
    let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
    loop {
        let percent = codex_percent(&state);
        if percent == json!(77.0) {
            break;
        }
        assert!(tokio::time::Instant::now() < deadline, "the running session's record never counted: {percent}");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(dir);
}
