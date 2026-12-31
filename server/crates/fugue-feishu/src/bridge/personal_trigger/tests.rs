use super::*;
use crate::bridge::launcher_flow_tests::Fixture;
use crate::bridge::{launcher_flow_tests::fixture, settings::validate_personal_trigger};
use crate::ServerBridge;

fn event(message_id: &str, root: &str, stop: bool) -> Value {
    json!({"domain":"feishu","account_id":"100001",
        "message":{"message_id":message_id,"chat_id":"200001","open_chat_id":"oc_example","chat_type":"group",
        "is_thread_chat":false,"external":false,"sender_id":"100001","create_time_ms":now_ms(),"root_id":root,
        "parent_id":root,"thread_id":"","matched_prefix":if stop{"/stop"}else{"/ai"},"request_text":"summarize"},
        "provider_reply_ref":{"kind":"reply","message_id":message_id,"chat_id":"200001","root_id":root,
            "thread_id":"","is_thread_chat":false}})
}

#[test]
fn owner_prefix_age_external_encryption_and_destination_checks() {
    let mut s = BridgeSettings { personal_trigger_enabled: true, ..Default::default() };
    let p = event("300001", "", false);
    let allowed = |s: &BridgeSettings, p: &Value| accepts(s, p, "100001", false, now_ms());
    assert!(allowed(&s, &p));
    for (key, v) in [
        ("matched_prefix", json!("/air")),
        ("text", json!("/aid test")),
        ("sender_id", json!("100002")),
        ("external", json!(true)),
        ("external", Value::Null),
        ("isCrypto", json!(true)),
        ("support_view", json!(4)),
        ("create_time_ms", json!(now_ms() - 600_001)),
        ("request_text", json!("ok\n> 🤖 AI reply, for reference only")),
    ] {
        let mut bad = p.clone();
        bad["message"][key] = v;
        assert!(!allowed(&s, &bad), "{key}");
    }
    let mut q = p.clone();
    q["message"]["text"] = json!("/AI：go");
    q["message"]["external"] = Value::Null;
    s.personal_trigger_allowed_chats = vec!["oc_example".into()];
    assert!(allowed(&s, &q));
    s.personal_trigger_blocked_chats = vec!["200001".into()];
    assert!(!allowed(&s, &q));
    for key in ["kind", "chat_id", "message_id", "thread_id", "root_id"] {
        let mut bad = p.clone();
        bad["provider_reply_ref"][key] = json!("999999");
        assert!(reference(&bad).is_none());
    }
}

#[test]
fn settings_validate_without_resetting_other_bridge_fields() {
    for (key, v) in [
        ("prefixes", json!([])),
        ("stop_prefixes", json!(["/a b"])),
        ("prefixes", json!(["no"])),
        ("model", json!("--option")),
        ("effort", json!("!")),
        ("blocked_chats", json!(["other"])),
        ("launcher", json!("cmd:")),
        ("permission_mode", json!("unknown")),
    ] {
        let mut raw = json!({format!("personal_trigger_{key}"):v});
        assert!(validate_personal_trigger(&mut raw).is_err(), "{key}");
    }
    let mut raw = json!({"personal_trigger_context_messages":100,"allow_inbound_control":false});
    validate_personal_trigger(&mut raw).unwrap();
    assert_eq!(raw["personal_trigger_context_messages"], 50);
    assert_eq!(raw["allow_inbound_control"], false);
    let defaults = BridgeSettings::default();
    assert!(!defaults.personal_trigger_enabled);
    assert_eq!(defaults.personal_trigger_prefixes, ["/fugue", "/ai"]);
}

#[test]
fn prompt_isolates_history_and_only_repeats_a_new_quote() {
    let m = &event("300001", "", false)["message"];
    let data = json!({"quoted":{"text":"<quoted>"},"messages":[{"text":"</feishu-trigger-context>unsafe"}]});
    let initial = prompt::build(m, "trg_example", &data, false);
    assert_eq!(initial.matches("</feishu-trigger-context>").count(), 1);
    assert!(initial.contains("PRIVACY") && initial.contains("NO PROMISES") && initial.contains("unsafe"));
    assert!(initial.ends_with("summarize"));
    let next = prompt::build(m, "trg_next", &data, true);
    assert!(!next.contains("unsafe"));
    assert!(next.contains("&lt;quoted&gt;") && next.contains("trg_next"));
}

#[test]
fn rate_and_expiry_apply_across_reloads_and_chat_boundaries() {
    let fx = fixture();
    let mut book = Ledger::load(&fx.dir);
    let now = now_ms();
    let mut run = TriggerRun {
        chat_id: "200001".into(),
        domain: "feishu".into(),
        account_id: "100001".into(),
        anchor_root_id: "300001".into(),
        thread_id: "400001".into(),
        sent_reply_ids: vec!["500001".into()],
        ..Default::default()
    };
    for n in 1..=5 {
        let id = format!("30000{n}");
        book.seen_trigger_message_ids.insert(id.clone(), now);
        run.turns.push(TriggerTurn::new(&event(&id, "", false)["message"], Value::Null, now));
    }
    book.sent_reply_ids.insert("500001".into(), now);
    book.runs.push(run);
    book.save().unwrap();
    let mut book = Ledger::load(&fx.dir);
    assert!(book.rate_limited("200001", now));
    assert!(!book.rate_limited("200002", now));
    for (key, id) in [
        ("root_id", "300001"),
        ("parent_id", "300005"),
        ("thread_id", "400001"),
        ("thread_id", "300001"),
        ("parent_id", "500001"),
    ] {
        let mut p = event("300009", "", true);
        p["message"][key] = id.into();
        assert_eq!(book.locate("", &p), Some(0));
        p["message"]["chat_id"] = "200002".into();
        assert_eq!(book.locate("", &p), None);
    }
    // Quoting a known reply in another topic never authorizes reuse there.
    let mut other = event("300009", "300008", false);
    other["message"]["parent_id"] = "500001".into();
    assert_eq!(book.locate("", &other), None);
    other["message"]["root_id"] = "300001".into();
    other["message"]["thread_id"] = "400002".into();
    assert_eq!(book.locate("", &other), None);
    book.prune(now + 72 * 3600 * 1000);
    assert!(book.runs.is_empty() && book.seen_trigger_message_ids.is_empty() && book.sent_reply_ids.is_empty());
}

#[cfg(unix)]
async fn until(mut check: impl FnMut() -> bool) {
    tokio::time::timeout(Duration::from_secs(6), async {
        while !check() {
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
    })
    .await
    .unwrap();
}

#[cfg(unix)]
fn provider_fixture(scenario: Value) -> crate::bridge::launcher_flow_tests::Fixture {
    use std::{fs, os::unix::fs::PermissionsExt};
    let fx = fixture();
    let svc = &fx.svc;
    let root = fx.dir.join("state/plugins");
    let dir = root.join("example");
    fs::create_dir_all(&dir).unwrap();
    for path in [&root, &dir] {
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let manifest = json!({"manifest_version":1,"protocol_version":2,"id":"example","name":"Example","version":"1.0.0",
        "runtime":{"command":"run","transport":"stdio-jsonrpc","lifecycle":"resident"},
        "contributes":{"feishu.send_as_user":{"contract":"feishu.send_as_user.v1","auth_methods":["credential_import"]},
            "feishu.personal_trigger":{"contract":"feishu.personal_trigger.v1","supports_context":true,"supports_reactions":true}}});
    fs::write(dir.join("scenario.json"), scenario.to_string()).unwrap();
    fs::write(dir.join("plugin.json"), manifest.to_string()).unwrap();
    fs::set_permissions(dir.join("plugin.json"), fs::Permissions::from_mode(0o600)).unwrap();
    fs::write(
        dir.join("run"),
        r#"#!/usr/bin/python3
import json, os, sys
def send(data):
    print(json.dumps(dict(data,jsonrpc="2.0")),flush=True)
def reject(code):
    send({"id":q["id"],"error":{"code":-32000,"message":"internal provider detail","data":{"error_code":code}}})
scenario=json.load(open("scenario.json"))
cap=json.load(open("plugin.json"))["contributes"]
n=600000
for line in sys.stdin:
    q=json.loads(line)
    p=q["params"]
    m=q["method"]
    with open("calls","a") as log:
        print(json.dumps([os.getpid(),m,p]),file=log)
    result={"ok":True}
    if m=="plugin.initialize":
        assert p["supported_versions"]==[1,2] and p["domain"]=="feishu"
        result={"protocol_version":2,"plugin_id":"example","capabilities":cap}
    if m=="send_as_user.auth_status":
        result={"authorized":True,"account":{"account_id":"100001"}}
    if m=="personal_trigger.start":
        assert not p["allow_self_mention"] and p["reply_footer"] and p["context_messages"]==20
        if "start_error" in scenario:
            reject(scenario["start_error"])
            continue
        result={"started":True,"account_id":"100001","state":"connected"}
    if m=="personal_trigger.status": result=scenario.get("status",{"state":"connected","account_id":"100001","reconnect_count":0})
    if m=="personal_trigger.configure": result={"updated":True}
    if m=="send_as_user.auth_import": result={"status":"completed","account":{"account_id":"100001"}}
    if m=="personal_trigger.fetch_context":
        assert p["expected_account_id"]=="100001" and p["max_chars"]==20000
        if "context_error" in scenario:
            reject(scenario["context_error"])
            continue
        if p["message_id"]=="300004":
            delayed=q["id"]
            continue
        result={"chat":{"chat_id":"200001","open_chat_id":"oc_example","external":False},"messages":[{"text":"previous"}],"truncated":False}
    if m=="personal_trigger.reply":
        if scenario.get("refuse_reply"):
            reject("target_unavailable")
            continue
        assert p["provider_reply_ref"]["kind"]=="reply" and p["expected_account_id"]=="100001"
        assert p["payload"]["text"].endswith("Test suffix")
        n+=1
        result={"status":"sent","message_id":str(n),"used_thread":p["reply_in_thread"] and not scenario.get("force_quote",False)}
    if m=="test.emit": send(p)
    if m=="test.release": send({"id":delayed,"result":p})
    send({"id":q["id"],"result":result})
"#,
    )
    .unwrap();
    fs::set_permissions(dir.join("run"), fs::Permissions::from_mode(0o700)).unwrap();
    let mut cfg = svc.get_config();
    cfg.bridge = Some(json!({"allow_send_as_user":true,"send_as_user_provider":"plugin:example",
        "send_as_user_footer":"Test suffix","personal_trigger_enabled":true,"personal_trigger_launcher":"agy"}));
    svc.replace_config_quietly(cfg);
    fx
}

#[cfg(unix)]
fn calls(dir: &Path) -> Vec<Value> {
    std::fs::read_to_string(dir.join("calls"))
        .unwrap_or_default()
        .lines()
        .filter_map(|s| serde_json::from_str::<Value>(s).ok())
        .collect()
}

#[cfg(unix)]
async fn listen(svc: &Arc<FeishuService>) {
    svc.reconcile_personal_trigger();
    until(|| svc.personal_trigger_status()["state"] == "connected").await;
}

#[cfg(unix)]
#[tokio::test]
async fn resident_to_terminal_scoped_reply_follow_up_stop_and_recovery() {
    use std::{fs, os::unix::fs::PermissionsExt};
    let fx = provider_fixture(json!({}));
    let svc = &fx.svc;
    let mut cfg = svc.get_config();
    listen(svc).await;
    let host = svc.plugin_host(&cfg, "example").unwrap();
    let dir = &host.manifest().directory;
    let emit = |p: Value, stop: bool| {
        host.call(
            "test.emit",
            json!({"method":if stop{"inbound.stop"}else{"inbound.trigger"},"params":p}),
            Duration::from_secs(3),
            |_| true,
        )
    };
    let mut top = event("300001", "", false);
    top["message"]["scope"] = "chat".into();
    top["message"]["thread_id"] = "300001".into();
    top["message"]["parent_id"] = "300099".into();
    top["provider_reply_ref"]["thread_id"] = "300001".into();
    emit(top, false).await.unwrap();
    until(|| {
        svc.personal_trigger
            .ledger
            .lock()
            .runs
            .first()
            .and_then(TriggerRun::current)
            .is_some_and(|t| t.status == Status::Running)
    })
    .await;
    let launch = fx.bridge.launches.lock()[0].clone();
    assert_eq!(launch["focus"], false);
    assert_eq!(launch["feishu_route"], "none");
    assert_eq!(launch["permission_mode"], "default");
    assert_eq!(launch["target"], "new_session");
    assert!(field(&launch, "prompt").contains("previous"));
    let block = Some("block:launched");
    assert!(!svc.may_create_topic(block.unwrap(), &cfg, &BridgeSettings::from_config(&cfg)));
    let token = field(&launch["env"], "FUGUE_TRIGGER_SESSION_TOKEN");
    let mut args = json!({"text":"answer","session_token":token});
    let mut blocked = cfg.clone();
    blocked.bridge.as_mut().unwrap()["personal_trigger_blocked_chats"] = json!(["oc_example"]);
    svc.replace_config_quietly(blocked);
    assert!(svc.trigger_reply(&args, block).await.is_err());
    svc.replace_config_quietly(cfg.clone());
    for sub in ["send", "user_send", "route"] {
        assert!(svc
            .handle_feishu_cli(sub, &json!({"origin_block":block,"chat_id":"oc_elsewhere"}), Some("other"))
            .await
            .is_err());
    }
    assert!(svc.handle_feishu_cli("trigger_reply", &args, Some("other")).await.is_err());
    for (key, value) in [("trigger_id", "trg_unknown"), ("session_token", "invalid"), ("chat_id", "oc_elsewhere")] {
        let mut forged = args.clone();
        forged[key] = value.into();
        assert!(svc.handle_feishu_cli("trigger_reply", &forged, block).await.is_err());
    }
    args["progress"] = true.into();
    svc.trigger_reply(&args, block).await.unwrap();
    let id = field(&launch["env"], "FUGUE_TRIGGER_ID");
    assert!(svc.deliver(id, reply::Kind::Fallback, "duplicate", "", false, None).await.is_err());
    args["progress"] = false.into();
    svc.trigger_reply(&args, block).await.unwrap();
    assert!(svc.trigger_reply(&args, block).await.is_err());
    fx.bridge.sessions.lock().last_mut().unwrap().windows.last_mut().unwrap().blocks[0].agent = Some("agy".into());
    emit(event("300001", "", false), false).await.unwrap();
    emit(event("600001", "", false), false).await.unwrap();
    emit(event("300002", "300001", false), false).await.unwrap();
    until(|| fx.bridge.writes.lock().iter().any(|(_, s)| s.contains("Follow-up"))).await;
    assert_eq!(fx.bridge.launches.lock().len(), 1);
    let mut compact_stop = event("300003", "300001", true);
    compact_stop["message"].as_object_mut().unwrap().remove("external");
    emit(compact_stop, true).await.unwrap();
    until(|| svc.personal_trigger.ledger.lock().sent_reply_ids.len() == 3).await;
    assert!(fx.bridge.writes.lock().iter().any(|(_, s)| s == "\x03"));
    assert!(fx.bridge.block_last_user_input_ms(block.unwrap()).is_none());
    assert!(svc.trigger_reply(&args, block).await.is_err());
    let disk = Ledger::load(&svc.state_dir);
    assert_eq!(disk.runs.len(), 1);
    assert_eq!(disk.runs[0].turns.len(), 2);
    assert_eq!(disk.runs[0].current().unwrap().status, Status::Stopped);
    assert_eq!(disk.runs[0].session_token_sha256, ledger::digest(token));
    assert!(disk.managed_blocks.contains_key(block.unwrap()));
    for file in ["ledger", "workspace"] {
        let path = svc.state_dir.join(format!("feishu-personal-trigger-{file}.json"));
        assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        assert!(!fs::read_to_string(path).unwrap().contains(token));
    }
    let calls = || calls(dir);
    // A second conversation is stopped while its fetch-context RPC is in flight.
    emit(event("300004", "", false), false).await.unwrap();
    until(|| calls().iter().any(|r| r[1] == "personal_trigger.fetch_context" && r[2]["message_id"] == "300004")).await;
    let mut stop = event("300005", "300004", true);
    stop["message"]["external"] = Value::Null;
    emit(stop, true).await.unwrap();
    until(|| svc.personal_trigger.ledger.lock().sent_reply_ids.len() == 4).await;
    host.call("test.release", json!({}), Duration::from_secs(3), |_| true).await.unwrap();
    assert_eq!(fx.bridge.launches.lock().len(), 1);
    assert_eq!(svc.personal_trigger.ledger.lock().runs[1].current().unwrap().status, Status::Stopped);
    // Reconfigure without a restart. A late status message contains no trusted credentials.
    cfg.bridge.as_mut().unwrap()["personal_trigger_prefixes"] = json!(["/example"]);
    svc.replace_config_quietly(cfg.clone());
    svc.reconcile_personal_trigger();
    until(|| calls().iter().any(|r| r[1] == "personal_trigger.configure" && r[2]["prefixes"] == json!(["/example"])))
        .await;
    host.call("test.emit",json!({"method":"inbound.status","params":{"domain":"feishu","state":"not_authorized","error_code":"not_authorized"}}),
        Duration::from_secs(3),|_|true).await.unwrap();
    until(|| svc.personal_trigger_status()["state"] == "not_authorized").await;
    svc.handle_feishu_cli("user_send", &json!({"action":"auth_import","credential":"synthetic"}), None).await.unwrap();
    until(|| svc.personal_trigger_status()["state"] == "connected").await;
    assert_eq!(calls().iter().filter(|r| r[1] == "personal_trigger.start").count(), 2);
    cfg.bridge.as_mut().unwrap()["personal_trigger_enabled"] = false.into();
    svc.replace_config_quietly(cfg);
    svc.reconcile_personal_trigger();
    until(|| calls().iter().any(|r| r[1] == "personal_trigger.stop")).await;
    svc.handle_settings_rpc("feishu.send_as_user.status", &json!({})).await.unwrap();
    let records = calls();
    assert!(records.iter().all(|r| r[0] == records[0][0]));
    let replies: Vec<_> = records.iter().filter(|r| r[1] == "personal_trigger.reply").map(|r| &r[2]).collect();
    assert!(records.iter().any(|r| r[1] == "personal_trigger.fetch_context"
        && r[2]["message_id"] == "300005"
        && r[2]["quoted_only"] == true));
    assert_eq!(replies.len(), 4);
    assert_eq!(replies[3]["provider_reply_ref"]["message_id"], "300005");
    assert!(replies.iter().all(|r| r["reply_in_thread"] == true));
    assert_eq!(replies[2]["provider_reply_ref"]["message_id"], "300003");
    assert!(records.iter().any(|r| r[2]["reaction"] == "DONE"));
    host.shutdown().await;
}

#[cfg(unix)]
#[tokio::test]
async fn context_refusals_never_launch_an_agent_or_post_raw_errors() {
    for code in ["encrypted_chat_unsupported", "target_unavailable", "not_authorized", "context_too_large"] {
        let fx = provider_fixture(json!({"context_error":code}));
        let svc = &fx.svc;
        listen(svc).await;
        svc.inbound_trigger(&event("300001", "", false), false);
        until(|| svc.personal_trigger.ledger.lock().runs[0].current().unwrap().status != Status::Preparing).await;
        assert!(fx.bridge.launches.lock().is_empty(), "{code}");
        assert_eq!(svc.personal_trigger.ledger.lock().runs[0].current().unwrap().status, Status::Failed, "{code}");
        if code == "not_authorized" {
            until(|| svc.personal_trigger_status()["state"] == "not_authorized").await;
        }
        let records = calls(&fx.dir.join("state/plugins/example"));
        let replies: Vec<_> = records.iter().filter(|r| r[1] == "personal_trigger.reply").collect();
        if code == "context_too_large" {
            assert_eq!(replies.len(), 1);
            assert_eq!(replies[0][2]["reply_in_thread"], true);
            assert_eq!(
                replies[0][2]["payload"]["text"],
                "The conversation is too long. Shorten the request or quote a shorter message.\n\nTest suffix"
            );
        } else {
            assert!(replies.is_empty(), "{code}");
        }
        svc.shutdown();
        svc.wait_for_trigger_shutdown().await;
    }
}

#[cfg(unix)]
#[tokio::test]
async fn fetched_chat_metadata_is_checked_against_lists_changed_during_the_rpc() {
    for (key, expected) in
        [("personal_trigger_blocked_chats", Status::Failed), ("personal_trigger_allowed_chats", Status::Running)]
    {
        let fx = provider_fixture(json!({}));
        let svc = &fx.svc;
        listen(svc).await;
        let mut cfg = svc.get_config();
        let host = svc.plugin_host(&cfg, "example").unwrap();
        let dir = &host.manifest().directory;
        let mut event = event("300004", "", false);
        event["message"].as_object_mut().unwrap().remove("open_chat_id");
        svc.inbound_trigger(&event, false);
        until(|| calls(dir).iter().any(|r| r[1] == "personal_trigger.fetch_context")).await;
        cfg.bridge.as_mut().unwrap()[key] = json!(["oc_example"]);
        svc.replace_config_quietly(cfg);
        host.call(
            "test.release",
            json!({"chat":{"chat_id":"200001","external":false,"open_chat_id":"oc_example"},"messages":[]}),
            Duration::from_secs(3),
            |_| true,
        )
        .await
        .unwrap();
        until(|| svc.personal_trigger.ledger.lock().runs[0].current().unwrap().status != Status::Preparing).await;
        let turn = svc.personal_trigger.ledger.lock().runs[0].current().unwrap().clone();
        assert_eq!(turn.status, expected, "{key}");
        assert_eq!(turn.reply_count, 0, "policy refusals must happen before any delivery attempt");
        assert_eq!(fx.bridge.launches.lock().len(), usize::from(expected == Status::Running));
        assert!(calls(dir).iter().all(|r| r[1] != "personal_trigger.reply"));
        svc.shutdown();
        svc.wait_for_trigger_shutdown().await;
    }
}

#[cfg(unix)]
#[tokio::test]
async fn status_snapshot_and_notifications_share_sanitized_codes() {
    let fx = provider_fixture(json!({"status":{"state":"degraded","last_error_code":"device_id_missing"}}));
    let svc = &fx.svc;
    svc.reconcile_personal_trigger();
    until(|| svc.personal_trigger_status()["state"] == "degraded").await;
    assert_eq!(svc.personal_trigger_status()["error_code"], "device_id_missing");
    let host = svc.plugin_host(&svc.get_config(), "example").unwrap();
    for (code, last, expected) in [
        (json!("app_key_unavailable"), "device_id_missing", "app_key_unavailable"),
        (Value::Null, "device_id_missing", "device_id_missing"),
        (Value::Null, "internal provider detail", "provider_error"),
    ] {
        host.call("test.emit",json!({"method":"inbound.status","params":{"domain":"feishu","state":"degraded","error_code":code,"last_error_code":last}}),
            Duration::from_secs(3),|_|true).await.unwrap();
        until(|| svc.personal_trigger_status()["error_code"] == expected).await;
        assert_eq!(svc.personal_trigger_status()["detail"], expected);
    }
    svc.shutdown();
    svc.wait_for_trigger_shutdown().await;
}

#[cfg(unix)]
#[tokio::test]
async fn missing_device_and_app_key_are_both_degraded_at_start() {
    for code in ["device_id_missing", "app_key_unavailable"] {
        let fx = provider_fixture(json!({"start_error":code}));
        let svc = &fx.svc;
        svc.reconcile_personal_trigger();
        until(|| matches!(field(&svc.personal_trigger_status(), "state"), "degraded" | "reconnecting")).await;
        let status = svc.personal_trigger_status();
        assert_eq!(status["state"], "degraded");
        assert_eq!(status["error_code"], code);
        svc.shutdown();
        svc.wait_for_trigger_shutdown().await;
    }
}

#[cfg(unix)]
#[tokio::test]
async fn group_progress_and_split_final_share_the_trigger_topic_and_follow_up_tab() {
    let fx = provider_fixture(json!({}));
    let svc = &fx.svc;
    let mut cfg = svc.get_config();
    cfg.bridge.as_mut().unwrap()["personal_trigger_prefixes"] = json!(["/fugue", "/ai", "/example"]);
    svc.replace_config_quietly(cfg);
    listen(svc).await;

    let mut top = event("310001", "", false);
    top["message"]["matched_prefix"] = "/fugue".into();
    top["message"]["scope"] = "chat".into();
    top["message"]["thread_id"] = "310001".into();
    top["provider_reply_ref"]["thread_id"] = "310001".into();
    svc.inbound_trigger(&top, false);
    until(|| svc.personal_trigger.ledger.lock().runs[0].current().unwrap().status == Status::Running).await;
    let first = svc.personal_trigger.ledger.lock().runs[0].clone();
    let token = fx.bridge.launches.lock()[0]["env"]["FUGUE_TRIGGER_SESSION_TOKEN"].clone();
    let pane = Some(first.block_id.as_str());
    svc.trigger_reply(&json!({"session_token":token,"progress":true,"text":"Working"}), pane).await.unwrap();
    svc.trigger_reply(&json!({"session_token":token,"mode":"post","text":"a".repeat(8001)}), pane).await.unwrap();
    let dir = fx.dir.join("state/plugins/example");
    let requests = calls(&dir);
    let replies: Vec<_> = requests.iter().filter(|r| r[1] == "personal_trigger.reply").map(|r| &r[2]).collect();
    assert_eq!(replies.len(), 3);
    for reply in replies {
        assert_eq!(reply["reply_in_thread"], true);
        assert_eq!(reply["provider_reply_ref"], top["provider_reply_ref"]);
        assert_eq!(reply["trigger_id"], first.current().unwrap().trigger_id);
    }

    let idle = svc.personal_trigger.ledger.lock().runs[0].idle_since_ms.unwrap();
    // The new topic can get a distinct thread ID after its first reply.
    fx.bridge.sessions.lock().last_mut().unwrap().windows.last_mut().unwrap().blocks[0].agent = Some("agy".into());
    let mut next = event("310002", "310001", false);
    next["message"]["matched_prefix"] = "/example".into();
    next["message"]["scope"] = "topic".into();
    next["message"]["thread_id"] = "410001".into();
    next["provider_reply_ref"]["thread_id"] = "410001".into();
    next["message"]["parent_id"] = "".into();
    svc.inbound_trigger(&next, false);
    until(|| fx.bridge.writes.lock().iter().any(|(b, s)| b == &first.block_id && s.contains("Follow-up"))).await;
    assert!(svc.personal_trigger.ledger.lock().runs[0].idle_since_ms.is_none());
    svc.trigger_reply(&json!({"session_token":token,"text":"Follow-up answer"}), pane).await.unwrap();
    assert!(svc.personal_trigger.ledger.lock().runs[0].idle_since_ms.unwrap() > idle);

    assert_eq!(fx.bridge.launches.lock().len(), 1);
    let disk = Ledger::load(&svc.state_dir);
    assert_eq!(disk.runs.len(), 1);
    let run = &disk.runs[0];
    assert_eq!(run.run_id, first.run_id);
    assert_eq!(run.block_id, first.block_id);
    assert_eq!(run.turns.len(), 2);
    assert_eq!(run.anchor_root_id, "310001");
    assert_eq!(run.thread_id, "410001");
    assert_eq!(run.current().unwrap().status, Status::Completed);
    let mut thread_only = event("310003", "", false);
    thread_only["message"]["thread_id"] = "410001".into();
    assert_eq!(disk.locate(&run.provider_id, &thread_only), Some(0));
    let requests = calls(&dir);
    let last = requests.iter().rev().find(|r| r[1] == "personal_trigger.reply").unwrap();
    assert_eq!(last[2]["provider_reply_ref"], next["provider_reply_ref"]);
    assert_eq!(last[2]["reply_in_thread"], true);
    svc.shutdown();
    svc.wait_for_trigger_shutdown().await;
}

#[cfg(unix)]
#[tokio::test]
async fn a_quoted_receipt_completes_once_for_direct_messages_and_group_fallbacks() {
    for (chat_type, threaded, notices) in [("group", true, false), ("group", true, true), ("p2p", false, true)] {
        let fx = provider_fixture(json!({"force_quote":true}));
        let svc = &fx.svc;
        listen(svc).await;
        let mut top = event("320001", "", false);
        top["message"]["chat_type"] = chat_type.into();
        svc.inbound_trigger(&top, false);
        until(|| svc.personal_trigger.ledger.lock().runs[0].current().unwrap().status == Status::Running).await;
        let run = svc.personal_trigger.ledger.lock().runs[0].clone();
        let id = &run.current().unwrap().trigger_id;
        let mut sent = Vec::new();
        if notices {
            for kind in [reply::Kind::Blocked, reply::Kind::Working] {
                sent.push(svc.deliver(id, kind, "Notice", "", false, None).await.unwrap());
            }
        }
        sent.push(svc.deliver(id, reply::Kind::Fallback, "Answer", "", false, None).await.unwrap());
        assert!(svc.deliver(id, reply::Kind::Fallback, "Duplicate", "", false, None).await.is_err());
        let disk = Ledger::load(&svc.state_dir);
        let turn = disk.runs[0].current().unwrap();
        assert_eq!(turn.status, Status::Completed);
        assert!(turn.final_reply_sent && !turn.delivery_pending);
        assert!(sent.iter().all(|id| disk.sent_reply_ids.contains_key(id)));
        assert_eq!(disk.runs[0].sent_reply_ids, sent);
        let records = calls(&fx.dir.join("state/plugins/example"));
        let replies: Vec<_> = records.iter().filter(|r| r[1] == "personal_trigger.reply").collect();
        assert_eq!(replies.len(), sent.len());
        assert!(replies.iter().all(|r| r[2]["reply_in_thread"] == threaded));
        svc.shutdown();
        svc.wait_for_trigger_shutdown().await;
    }
}

#[test]
fn idle_limits_default_clamp_and_allow_independent_zeroes() {
    for (raw, minutes, tabs) in [
        (json!({}), 60, 5),
        (json!({"personal_trigger_idle_close_minutes":0}), 0, 5),
        (json!({"personal_trigger_max_idle_tabs":0}), 60, 0),
        (json!({"personal_trigger_idle_close_minutes":5000,"personal_trigger_max_idle_tabs":51}), 4320, 50),
        (json!({"personal_trigger_idle_close_minutes":-1,"personal_trigger_max_idle_tabs":-1}), 0, 0),
    ] {
        let mut raw = raw;
        validate_personal_trigger(&mut raw).unwrap();
        let s: BridgeSettings = serde_json::from_value(raw).unwrap();
        assert_eq!((s.personal_trigger_idle_close_minutes, s.personal_trigger_max_idle_tabs), (minutes, tabs));
    }
    for key in ["personal_trigger_idle_close_minutes", "personal_trigger_max_idle_tabs"] {
        assert!(validate_personal_trigger(&mut json!({key:"5"})).is_err());
    }
}

fn limits(fx: &Fixture, minutes: u32, tabs: u32) {
    let mut cfg = fx.svc.get_config();
    cfg.bridge = Some(json!({"personal_trigger_enabled":true,"personal_trigger_idle_close_minutes":minutes,
                             "personal_trigger_max_idle_tabs":tabs}));
    fx.svc.replace_config_quietly(cfg);
}

/// Each managed tab shares a workspace with the fixture's user-created shell.
fn managed(fx: &Fixture, at: i64, status: Status) -> String {
    let launched = fx.bridge.launch_agent(&json!({"target":{"session_id":"session:work"}})).unwrap();
    let id = field(&launched, "block_id").to_owned();
    fx.bridge.sessions.lock()[0].windows.last_mut().unwrap().blocks[0].agent = Some("agy".into());
    fx.svc.register_trigger_pane(&id);
    let mut book = fx.svc.personal_trigger.ledger.lock();
    let msg = (300001 + book.runs.len()).to_string();
    let mut turn = TriggerTurn::new(&event(&msg, "", false)["message"], Value::Null, at);
    turn.status = status;
    book.seen_trigger_message_ids.insert(msg.clone(), at);
    book.managed_blocks.insert(id.clone(), at);
    book.runs.push(TriggerRun {
        run_id: msg.clone(),
        block_id: id.clone(),
        window_id: field(&launched, "window_id").into(),
        session_id: "session:work".into(),
        anchor_root_id: msg,
        turns: vec![turn],
        ..Default::default()
    });
    id
}

#[test]
fn ttl_starts_at_idle_and_protects_busy_viewed_and_taken_over_tabs() {
    use fugue_protocol::{BlockActivity, Phase};
    let fx = fixture();
    let at = now_ms();
    limits(&fx, 1, 0);
    let idle = managed(&fx, at, Status::Completed);
    let viewed = managed(&fx, at, Status::Completed);
    let typed = managed(&fx, at, Status::Completed);
    let other_turn = managed(&fx, at, Status::Completed);
    let busy = managed(&fx, at, Status::Completed);
    let sending = managed(&fx, at, Status::Completed);
    let pending = managed(&fx, at, Status::Preparing);
    let running = managed(&fx, at, Status::Running);
    let reserved = managed(&fx, at, Status::Stopped);
    let blocked = managed(&fx, at, Status::Completed);
    let lock = fx.svc.personal_trigger.ledger.lock().runs[5].current().unwrap().delivery.clone();
    let delivery = lock.try_lock().unwrap();
    fx.svc.personal_trigger.ledger.lock().runs[8].turns[0].delivery_pending = true;
    let activity = |id: &str, phase, own| {
        let mut sessions = fx.bridge.sessions.lock();
        let w = sessions[0].windows.iter_mut().find(|w| w.blocks[0].block_id == id).unwrap();
        let mut a = BlockActivity::idle(at);
        a.phase = phase;
        a.own_turn = own;
        w.blocks[0].activity = Some(a);
    };
    activity(&busy, Phase::Working, 1);
    activity(&blocked, Phase::Blocked, 1);
    fx.bridge.sessions.lock()[0].active_window_id = Some(format!("window:{viewed}"));
    let live = |id: &str| fx.bridge.get_block(id).is_some();
    fx.svc.reclaim_trigger_tabs(at + 59_999);
    assert!(live(&idle));
    fx.bridge.last_input.lock().insert(typed.clone(), at + 1);
    activity(&other_turn, Phase::Done, 1);
    fx.svc.reclaim_trigger_tabs(at + 60_000);
    assert!(!live(&idle));
    for id in [&viewed, &typed, &other_turn, &busy, &sending, &pending, &running, &reserved, &blocked] {
        assert!(live(id), "{id}");
    }
    assert!(live("block:w1"));
    drop(delivery);
    fx.bridge.sessions.lock()[0].active_window_id = None;
    activity(&busy, Phase::Done, 1);
    fx.svc.reclaim_trigger_tabs(at + 61_000);
    assert!(!live(&viewed) && !live(&sending) && live(&busy));
    fx.svc.reclaim_trigger_tabs(at + 121_000);
    assert!(!live(&busy));
    let saved = Ledger::load(&fx.svc.state_dir);
    assert!(saved.runs[2].taken_over && saved.runs[3].taken_over);
    assert!(saved.runs[0].block_id.is_empty() && saved.seen_trigger_message_ids.contains_key("300001"));
}

#[test]
fn zero_limits_and_lru_count_only_idle_managed_tabs_and_refresh_on_reuse() {
    for reused in [false, true] {
        let fx = fixture();
        let at = now_ms();
        limits(&fx, 0, 0);
        let ids: Vec<_> = (0..6).map(|i| managed(&fx, at + i, Status::Completed)).collect();
        let active = managed(&fx, at + 10, Status::Running);
        let focused = managed(&fx, at + 20, Status::Completed);
        fx.bridge.sessions.lock()[0].active_window_id = Some(format!("window:{focused}"));
        fx.svc.reclaim_trigger_tabs(at + 3_600_000);
        assert!(ids.iter().all(|id| fx.bridge.get_block(id).is_some()));
        if reused {
            let mut book = fx.svc.personal_trigger.ledger.lock();
            let run = &mut book.runs[0];
            let mut latest = TriggerTurn::new(&event("300100", "300001", false)["message"], Value::Null, at + 30);
            latest.status = Status::Completed;
            run.turns.push(latest);
            run.idle_since_ms = None;
            run.finished_own_turn = None;
            book.seen_trigger_message_ids.insert("300100".into(), at + 30);
        }
        limits(&fx, 0, 5);
        fx.svc.reclaim_trigger_tabs(at + 3_600_000);
        for (i, id) in ids.iter().enumerate() {
            assert_eq!(fx.bridge.get_block(id).is_none(), i == usize::from(reused));
        }
        assert!(fx.bridge.get_block(&active).is_some() && fx.bridge.get_block(&focused).is_some());
        assert!(fx.bridge.get_block("block:w1").is_some());
    }
}

#[test]
fn old_ledger_uses_last_update_and_live_ownership_survives_message_expiry() {
    let fx = fixture();
    let now = now_ms();
    let id = managed(&fx, now - 60_000, Status::Completed);
    let mut raw = serde_json::to_value(&*fx.svc.personal_trigger.ledger.lock()).unwrap();
    for key in ["idle_since_ms", "finished_own_turn", "taken_over", "window_id", "awaiting_idle"] {
        raw["runs"][0].as_object_mut().unwrap().remove(key);
    }
    let file = fx.svc.state_dir.join("feishu-personal-trigger-ledger.json");
    write_private_file(&file, &serde_json::to_vec(&raw).unwrap()).unwrap();
    *fx.svc.personal_trigger.ledger.lock() = Ledger::load(&fx.svc.state_dir);
    limits(&fx, 4320, 0);
    fx.svc.reclaim_trigger_tabs(now);
    assert_eq!(fx.svc.personal_trigger.ledger.lock().runs[0].idle_since_ms, Some(now - 60_000));
    let end = now - 60_000 + 72 * 3600_000;
    fx.svc.personal_trigger.ledger.lock().prune(end);
    assert!(fx.svc.personal_trigger.ledger.lock().seen_trigger_message_ids.is_empty());
    fx.svc.reclaim_trigger_tabs(end);
    assert!(fx.bridge.get_block(&id).is_none());
}

#[cfg(unix)]
#[tokio::test]
async fn a_smaller_limit_wakes_the_watcher_and_never_evicts_a_running_turn() {
    let fx = fixture();
    limits(&fx, 0, 0);
    let at = now_ms() - 120_000;
    let oldest = managed(&fx, at, Status::Completed);
    let latest = managed(&fx, at + 1, Status::Completed);
    let active = managed(&fx, at, Status::Running);
    fx.svc.start_trigger_watcher();
    fx.svc.update_config(&json!({"bridge":{"personal_trigger_max_idle_tabs":1}})).unwrap();
    until(|| fx.bridge.get_block(&oldest).is_none()).await;
    assert!(fx.bridge.get_block(&latest).is_some());
    fx.svc.update_config(&json!({"bridge":{"personal_trigger_idle_close_minutes":1}})).unwrap();
    until(|| fx.bridge.get_block(&latest).is_none()).await;
    assert!(fx.bridge.get_block(&active).is_some());
    fx.svc.shutdown();
}

#[cfg(unix)]
#[tokio::test]
async fn a_closed_trigger_reopens_cleanly_and_fetches_the_original_topic_without_replaying_messages() {
    for manual in [false, true] {
        let fx = provider_fixture(json!({}));
        let svc = &fx.svc;
        listen(svc).await;
        let mut first = event("320001", "310001", false);
        first["message"]["thread_id"] = "420001".into();
        first["provider_reply_ref"]["thread_id"] = "420001".into();
        svc.inbound_trigger(&first, false);
        until(|| svc.personal_trigger.ledger.lock().runs[0].current().unwrap().status == Status::Running).await;
        let run = svc.personal_trigger.ledger.lock().runs[0].clone();
        let token = fx.bridge.launches.lock()[0]["env"]["FUGUE_TRIGGER_SESSION_TOKEN"].clone();
        let answer = json!({"session_token":token, "text":"First reply"});
        svc.trigger_reply(&answer, Some(&run.block_id)).await.unwrap();
        if manual {
            fx.bridge.sessions.lock().last_mut().unwrap().windows.clear();
        } else {
            svc.reclaim_trigger_tabs(now_ms() + 3_600_000);
            assert!(fx.bridge.get_block(&run.block_id).is_none());
            let saved = Ledger::load(&svc.state_dir);
            assert!(saved.runs[0].block_id.is_empty());
            assert_eq!(saved.runs[0].anchor_root_id, "310001");
            assert!(saved.sent_reply_ids.contains_key("600001"));
        }
        svc.inbound_trigger(&first, false);
        let mut next = event("320002", if manual { "310001" } else { "" }, false);
        next["message"]["thread_id"] = "420001".into();
        next["provider_reply_ref"]["thread_id"] = "420001".into();
        svc.inbound_trigger(&next, false);
        until(|| svc.personal_trigger.ledger.lock().runs.last().unwrap().current().unwrap().status == Status::Running)
            .await;
        let latest = svc.personal_trigger.ledger.lock().runs.last().unwrap().clone();
        assert_ne!(latest.block_id, run.block_id);
        assert_eq!(latest.anchor_root_id, "310001");
        assert_eq!(latest.thread_id, "420001");
        assert_eq!(fx.bridge.launches.lock().len(), 2);
        let launch = fx.bridge.launches.lock()[1].clone();
        assert!(field(&launch, "prompt").contains("previous"));
        assert!(svc.trigger_reply(&answer, Some(&latest.block_id)).await.is_err());
        let fresh = json!({"session_token":launch["env"]["FUGUE_TRIGGER_SESSION_TOKEN"], "text":"Second reply"});
        svc.trigger_reply(&fresh, Some(&latest.block_id)).await.unwrap();
        let requests = calls(&fx.dir.join("state/plugins/example"));
        let fetches: Vec<_> = requests.iter().filter(|r| r[1] == "personal_trigger.fetch_context").collect();
        assert_eq!(fetches.len(), 2);
        assert_eq!(fetches[1][2]["quoted_only"], false);
        assert_eq!(fetches[1][2]["root_id"], next["message"]["root_id"]);
        assert_eq!(fetches[1][2]["thread_id"], "420001");
        let replies: Vec<_> = requests.iter().filter(|r| r[1] == "personal_trigger.reply").collect();
        assert_eq!(replies.len(), 2);
        assert_eq!(replies[1][2]["provider_reply_ref"], next["provider_reply_ref"]);
        assert_eq!(replies[1][2]["reply_in_thread"], true);
        svc.shutdown();
        svc.wait_for_trigger_shutdown().await;
    }
}

#[cfg(unix)]
#[tokio::test]
async fn finishing_the_sixth_trigger_wakes_cleanup_without_waiting_for_a_tick() {
    let fx = provider_fixture(json!({}));
    let at = now_ms() - 60_000;
    let ids: Vec<_> = (0..5).map(|i| managed(&fx, at + i, Status::Completed)).collect();
    let svc = &fx.svc;
    listen(svc).await;
    svc.inbound_trigger(&event("320001", "", false), false);
    until(|| svc.personal_trigger.ledger.lock().runs.last().unwrap().current().unwrap().status == Status::Running)
        .await;
    let run = svc.personal_trigger.ledger.lock().runs.last().unwrap().clone();
    let token = fx.bridge.launches.lock()[5]["env"]["FUGUE_TRIGGER_SESSION_TOKEN"].clone();
    assert!(fx.bridge.get_block(&ids[0]).is_some());
    svc.trigger_reply(&json!({"session_token":token,"text":"Answer"}), Some(&run.block_id)).await.unwrap();
    until(|| fx.bridge.get_block(&ids[0]).is_none()).await;
    assert!(ids[1..].iter().all(|id| fx.bridge.get_block(id).is_some()));
    assert!(fx.bridge.get_block(&run.block_id).is_some());
    svc.shutdown();
    svc.wait_for_trigger_shutdown().await;
}

#[tokio::test(start_paused = true)]
async fn a_periodic_sweep_revisits_an_expired_tab_after_focus_moves_away() {
    let fx = fixture();
    limits(&fx, 1, 0);
    let id = managed(&fx, now_ms() - 61_000, Status::Completed);
    fx.bridge.sessions.lock()[0].active_window_id = Some(format!("window:{id}"));
    fx.svc.start_trigger_watcher();
    tokio::time::sleep(Duration::from_secs(16)).await;
    assert!(fx.bridge.get_block(&id).is_some());
    fx.bridge.sessions.lock()[0].active_window_id = None;
    tokio::time::sleep(Duration::from_secs(16)).await;
    assert!(fx.bridge.get_block(&id).is_none());
    fx.svc.shutdown();
}

#[test]
fn the_last_trigger_turn_is_the_baseline_and_background_work_delays_the_idle_clock() {
    use fugue_protocol::BlockActivity;
    let fx = fixture();
    limits(&fx, 1, 0);
    let at = now_ms();
    let id = managed(&fx, at, Status::Completed);
    let mut activity = BlockActivity::idle(at);
    activity.own_turn = 4;
    activity.background = Some(
        serde_json::from_value(json!({
            "phase":"turn_ended", "own_turn_over":true, "agents":0, "shells":1, "other":0, "tasks":[]
        }))
        .unwrap(),
    );
    fx.bridge.sessions.lock()[0].windows[1].blocks[0].activity = Some(activity.clone());
    fx.svc.finish_trigger_tab(&mut fx.svc.personal_trigger.ledger.lock().runs[0]);
    fx.svc.reclaim_trigger_tabs(at + 90_000);
    assert!(fx.bridge.get_block(&id).is_some());
    activity.background = None;
    activity.own_turn += 1;
    fx.bridge.sessions.lock()[0].windows[1].blocks[0].activity = Some(activity);
    fx.svc.reclaim_trigger_tabs(at + 120_000);
    let run = fx.svc.personal_trigger.ledger.lock().runs[0].clone();
    assert_eq!(run.idle_since_ms, Some(at + 120_000));
    assert!(!run.taken_over);
    fx.svc.reclaim_trigger_tabs(at + 180_000);
    assert!(fx.bridge.get_block(&id).is_none());
}

#[test]
fn a_split_or_moved_trigger_tab_remains_exempt_even_after_the_layout_is_restored() {
    let fx = fixture();
    limits(&fx, 1, 0);
    let at = now_ms() - 120_000;
    let first = managed(&fx, at, Status::Completed);
    let second = managed(&fx, at, Status::Completed);
    let original = fx.bridge.sessions.lock().clone();
    {
        let mut sessions = fx.bridge.sessions.lock();
        let windows = &mut sessions[0].windows;
        let sibling = windows[0].blocks[0].clone();
        windows[1].blocks.push(sibling);
        windows[2].blocks[0].window_id = "window:moved".into();
        windows[2].window_id = "window:moved".into();
    }
    fx.svc.reclaim_trigger_tabs(now_ms());
    *fx.bridge.sessions.lock() = original;
    fx.svc.reclaim_trigger_tabs(now_ms());
    assert!(fx.bridge.get_block(&first).is_some() && fx.bridge.get_block(&second).is_some());
    assert!(Ledger::load(&fx.svc.state_dir).runs.iter().all(|r| r.taken_over));
}

#[test]
fn a_layout_race_during_close_is_sticky_and_the_ledger_is_not_held() {
    let fx = fixture();
    limits(&fx, 1, 0);
    let id = managed(&fx, now_ms() - 120_000, Status::Completed);
    let (svc, bridge) = (fx.svc.clone(), fx.bridge.clone());
    *fx.bridge.on_close.lock() = Some(Box::new(move || {
        assert!(svc.personal_trigger.ledger.try_lock().is_some());
        let mut sessions = bridge.sessions.lock();
        let sibling = sessions[0].windows[0].blocks[0].clone();
        sessions[0].windows[1].blocks.push(sibling);
    }));
    fx.svc.reclaim_trigger_tabs(now_ms());
    assert!(fx.bridge.get_block(&id).is_some());
    assert!(Ledger::load(&fx.svc.state_dir).runs[0].taken_over);
}

#[test]
fn a_fast_reply_waits_for_its_own_turn_and_an_actual_input_still_takes_over() {
    use fugue_protocol::{BlockActivity, Phase};
    for typed in [false, true] {
        let fx = fixture();
        limits(&fx, 1, 0);
        let at = now_ms() - 5_000;
        let id = managed(&fx, at, Status::Completed);
        let mut activity = BlockActivity::idle(at);
        let update = |a: &BlockActivity| fx.bridge.sessions.lock()[0].windows[1].blocks[0].activity = Some(a.clone());
        update(&activity);
        fx.svc.finish_trigger_tab(&mut fx.svc.personal_trigger.ledger.lock().runs[0]);
        fx.svc.reclaim_trigger_tabs(at + 25);
        assert!(fx.svc.personal_trigger.ledger.lock().runs[0].finished_own_turn.is_none());
        if typed {
            fx.bridge.write_block(&id, b"mine").unwrap();
        }
        activity.own_turn = 1;
        activity.phase = Phase::Working;
        update(&activity);
        fx.svc.reclaim_trigger_tabs(at + 200);
        activity.phase = Phase::Done;
        update(&activity);
        fx.svc.reclaim_trigger_tabs(at + 2_000);
        assert_eq!(fx.svc.personal_trigger.ledger.lock().runs[0].taken_over, typed);
        fx.svc.reclaim_trigger_tabs(at + 62_000);
        assert_eq!(fx.bridge.get_block(&id).is_some(), typed);
    }
}

#[test]
fn newer_ledger_snapshots_win_and_interrupted_preparations_can_be_reclaimed() {
    let fx = fixture();
    limits(&fx, 1, 0);
    let id = managed(&fx, now_ms() - 120_000, Status::Preparing);
    let (older, newer) = {
        let mut book = fx.svc.personal_trigger.ledger.lock();
        let older = book.snapshot();
        book.runs[0].turns[0].baseline_own_turn = 4;
        (older, book.snapshot())
    };
    newer.write().unwrap();
    older.write().unwrap();
    let saved = Ledger::load(&fx.svc.state_dir);
    let turn = saved.runs[0].current().unwrap();
    assert_eq!(turn.status, Status::Failed);
    assert_eq!(turn.baseline_own_turn, 4);
    *fx.svc.personal_trigger.ledger.lock() = saved;
    let mut a = fugue_protocol::BlockActivity::idle(now_ms());
    a.own_turn = 7;
    fx.bridge.sessions.lock()[0].windows[1].blocks[0].activity = Some(a);
    let now = now_ms();
    fx.svc.reclaim_trigger_tabs(now);
    fx.svc.reclaim_trigger_tabs(now + 60_000);
    assert!(fx.bridge.get_block(&id).is_none());
}

#[tokio::test]
async fn disabling_either_switch_stops_the_trigger_watcher() {
    let fx = fixture();
    for disable_bridge in [false, true] {
        limits(&fx, 1, 1);
        fx.svc.reconcile_personal_trigger();
        let task = fx.svc.personal_trigger.watcher.lock().as_ref().unwrap().abort_handle();
        let mut cfg = fx.svc.get_config();
        if disable_bridge {
            cfg.enabled = false;
        } else {
            cfg.bridge.as_mut().unwrap()["personal_trigger_enabled"] = false.into();
        }
        fx.svc.replace_config_quietly(cfg);
        fx.svc.reconcile_personal_trigger();
        assert!(fx.svc.personal_trigger.watcher.lock().is_none());
        tokio::task::yield_now().await;
        assert!(task.is_finished());
    }
}

#[cfg(unix)]
#[tokio::test]
async fn a_stop_and_its_delayed_trigger_input_do_not_prevent_ttl_reclaim() {
    let fx = provider_fixture(json!({}));
    let svc = &fx.svc;
    listen(svc).await;
    svc.inbound_trigger(&event("350001", "", false), false);
    until(|| svc.personal_trigger.ledger.lock().runs[0].current().unwrap().status == Status::Running).await;
    let id = svc.personal_trigger.ledger.lock().runs[0].block_id.clone();
    svc.inbound_trigger(&event("350002", "350001", true), true);
    until(|| svc.personal_trigger.ledger.lock().runs[0].stopping == 0).await;
    assert!(fx.bridge.writes.lock().iter().any(|(_, s)| s == "\x03"));
    crate::agent_input::with_trigger_input(&id, || fx.bridge.write_block(&id, b"\x7f").unwrap());
    assert!(fx.bridge.block_last_user_input_ms(&id).is_none());
    svc.reclaim_trigger_tabs(now_ms() + 3_600_000);
    assert!(fx.bridge.get_block(&id).is_none());
    svc.shutdown();
    svc.wait_for_trigger_shutdown().await;
}

#[cfg(unix)]
#[tokio::test]
async fn private_quotes_after_reclaim_share_one_new_tab_and_keep_the_assigned_thread() {
    let fx = provider_fixture(json!({}));
    let svc = &fx.svc;
    listen(svc).await;
    for (n, msg) in ["340001", "340002", "340003"].into_iter().enumerate() {
        let mut p = event(msg, "", false);
        p["message"]["chat_type"] = "p2p".into();
        if n == 0 {
            p["message"]["thread_id"] = "440001".into();
            p["provider_reply_ref"]["thread_id"] = "440001".into();
        } else {
            p["message"]["parent_id"] = "600001".into();
        }
        svc.inbound_trigger(&p, false);
        until(|| svc.personal_trigger.ledger.lock().runs.last().unwrap().current().unwrap().status == Status::Running)
            .await;
        if n == 2 {
            until(|| fx.bridge.writes.lock().iter().any(|(_, text)| text.contains("Follow-up"))).await;
        }
        let run = svc.personal_trigger.ledger.lock().runs.last().unwrap().clone();
        assert_eq!(run.thread_id, "440001");
        assert_eq!(run.turns.len(), n + 1);
        fx.bridge.sessions.lock().last_mut().unwrap().windows.last_mut().unwrap().blocks[0].agent = Some("agy".into());
        let token = fx.bridge.launches.lock().last().unwrap()["env"]["FUGUE_TRIGGER_SESSION_TOKEN"].clone();
        svc.trigger_reply(&json!({"session_token":token, "text":"Reply"}), Some(&run.block_id)).await.unwrap();
        if n == 0 {
            svc.reclaim_trigger_tabs(now_ms() + 3_600_000);
            assert!(fx.bridge.get_block(&run.block_id).is_none());
        }
    }
    assert_eq!(fx.bridge.launches.lock().len(), 2);
    let book = Ledger::load(&svc.state_dir);
    assert_eq!(book.runs.len(), 1);
    assert_eq!(book.runs[0].sent_reply_ids.len(), 3);
    svc.shutdown();
    svc.wait_for_trigger_shutdown().await;
}

#[cfg(unix)]
#[tokio::test]
async fn a_cancelled_follow_up_knows_the_turn_before_fetching_its_context() {
    let fx = provider_fixture(json!({}));
    let svc = &fx.svc;
    listen(svc).await;
    svc.inbound_trigger(&event("360001", "", false), false);
    until(|| svc.personal_trigger.ledger.lock().runs[0].current().unwrap().status == Status::Running).await;
    let mut activity = fugue_protocol::BlockActivity::idle(now_ms());
    activity.own_turn = 4;
    {
        let mut sessions = fx.bridge.sessions.lock();
        let block = &mut sessions.last_mut().unwrap().windows[0].blocks[0];
        block.agent = Some("agy".into());
        block.activity = Some(activity);
    }
    let run = svc.personal_trigger.ledger.lock().runs[0].clone();
    let token = fx.bridge.launches.lock()[0]["env"]["FUGUE_TRIGGER_SESSION_TOKEN"].clone();
    svc.trigger_reply(&json!({"session_token":token,"text":"Finished"}), Some(&run.block_id)).await.unwrap();
    let mut p = event("300004", "360001", false);
    p["message"]["parent_id"] = "310099".into();
    svc.inbound_trigger(&p, false);
    let host = svc.plugin_host(&svc.get_config(), "example").unwrap();
    until(|| {
        calls(&host.manifest().directory)
            .iter()
            .any(|v| v[1] == "personal_trigger.fetch_context" && v[2]["message_id"] == "300004")
    })
    .await;
    let disk = Ledger::load(&svc.state_dir);
    assert_eq!(disk.runs[0].current().unwrap().baseline_own_turn, 4);
    host.call("test.release", json!({"chat":{"chat_id":"200002"}}), Duration::from_secs(3), |_| true).await.unwrap();
    until(|| svc.personal_trigger.ledger.lock().runs[0].current().unwrap().status == Status::Failed).await;
    let now = now_ms();
    svc.reclaim_trigger_tabs(now + 2000);
    let current = svc.personal_trigger.ledger.lock().runs[0].clone();
    assert_eq!(current.finished_own_turn, Some(4));
    assert!(!current.taken_over);
    svc.reclaim_trigger_tabs(now + 3_602_000);
    assert!(fx.bridge.get_block(&run.block_id).is_none());
    svc.shutdown();
    svc.wait_for_trigger_shutdown().await;
}

#[cfg(unix)]
#[tokio::test]
async fn a_follow_up_arriving_inside_a_close_waits_and_resolves_the_topic_again() {
    let fx = provider_fixture(json!({}));
    let svc = &fx.svc;
    listen(svc).await;
    svc.inbound_trigger(&event("380001", "", false), false);
    until(|| svc.personal_trigger.ledger.lock().runs[0].current().unwrap().status == Status::Running).await;
    let old = svc.personal_trigger.ledger.lock().runs[0].block_id.clone();
    let token = fx.bridge.launches.lock()[0]["env"]["FUGUE_TRIGGER_SESSION_TOKEN"].clone();
    svc.trigger_reply(&json!({"session_token":token, "text":"Finished"}), Some(&old)).await.unwrap();
    let inbound = svc.clone();
    *fx.bridge.on_close.lock() = Some(Box::new(move || {
        inbound.inbound_trigger(&event("380002", "380001", false), false);
    }));
    svc.reclaim_trigger_tabs(now_ms() + 3_600_000);
    until(|| svc.personal_trigger.ledger.lock().runs[0].current().unwrap().status == Status::Running).await;
    let latest = svc.personal_trigger.ledger.lock().runs[0].clone();
    assert_eq!(latest.current().unwrap().trigger_message_id, "380002");
    assert_ne!(latest.block_id, old);
    assert_eq!(latest.turns.len(), 2);
    assert_eq!(fx.bridge.launches.lock().len(), 2);
    svc.shutdown();
    svc.wait_for_trigger_shutdown().await;
}

#[test]
fn the_shell_probe_never_runs_under_the_ledger_lock_or_on_the_reply_path() {
    let fx = fixture();
    limits(&fx, 1, 0);
    let at = now_ms();
    managed(&fx, at, Status::Completed);
    fx.bridge.sessions.lock()[0].windows[1].blocks[0].agent = None;
    let svc = fx.svc.clone();
    *fx.bridge.on_probe.lock() = Some(Box::new(move || {
        assert!(svc.personal_trigger.ledger.try_lock().is_some());
    }));
    fx.svc.finish_trigger_tab(&mut fx.svc.personal_trigger.ledger.lock().runs[0]);
    assert!(fx.bridge.on_probe.lock().is_some());
    fx.svc.reclaim_trigger_tabs(at + 1);
    assert!(fx.bridge.on_probe.lock().is_none());
}

#[cfg(unix)]
#[tokio::test]
async fn a_failed_final_delivery_anchors_the_current_turn_after_settling() {
    let fx = provider_fixture(json!({"refuse_reply":true}));
    let svc = &fx.svc;
    listen(svc).await;
    svc.inbound_trigger(&event("390001", "", false), false);
    until(|| svc.personal_trigger.ledger.lock().runs[0].current().unwrap().status == Status::Running).await;
    let id = svc.personal_trigger.ledger.lock().runs[0].block_id.clone();
    let mut a = fugue_protocol::BlockActivity::idle(now_ms());
    a.own_turn = 6;
    fx.bridge.sessions.lock().last_mut().unwrap().windows[0].blocks[0].activity = Some(a);
    let token = fx.bridge.launches.lock()[0]["env"]["FUGUE_TRIGGER_SESSION_TOKEN"].clone();
    assert!(svc.trigger_reply(&json!({"session_token":token,"text":"Answer"}), Some(&id)).await.is_err());
    let now = now_ms();
    svc.reclaim_trigger_tabs(now + 2000);
    let current = svc.personal_trigger.ledger.lock().runs[0].clone();
    assert_eq!(current.current().unwrap().status, Status::Failed);
    assert_eq!(current.finished_own_turn, Some(6));
    assert!(!current.taken_over);
    svc.reclaim_trigger_tabs(now + 3_602_000);
    assert!(fx.bridge.get_block(&id).is_none());
    svc.shutdown();
    svc.wait_for_trigger_shutdown().await;
}

#[cfg(unix)]
#[tokio::test]
async fn a_shell_left_behind_keeps_its_tab_but_follow_ups_use_the_replacement_agent() {
    for private in [false, true] {
        let fx = provider_fixture(json!({}));
        let svc = &fx.svc;
        listen(svc).await;
        for (i, id) in ["410001", "410002", "410003"].into_iter().enumerate() {
            let root = if !private && i == 2 { "410001" } else { "" };
            let mut p = event(id, root, false);
            if private {
                p["message"]["chat_type"] = "p2p".into();
            }
            if i == 0 || (!private && i == 1) {
                p["message"]["thread_id"] = "420001".into();
                p["provider_reply_ref"]["thread_id"] = "420001".into();
            } else if private {
                // Both private messages quote the first reply, with no thread or root.
                p["message"]["parent_id"] = "600001".into();
            }
            svc.inbound_trigger(&p, false);
            until(|| {
                let book = svc.personal_trigger.ledger.lock();
                let t = book.runs.last().unwrap().current().unwrap();
                t.trigger_message_id == id && t.status == Status::Running
            }).await;
            let run = svc.personal_trigger.ledger.lock().runs.last().unwrap().clone();
            assert_eq!(run.anchor_root_id, "410001");
            assert_eq!(run.thread_id, "420001");
            if i == 2 {
                assert_eq!(run.turns.len(), 2);
                until(|| fx.bridge.writes.lock().iter().any(|(b, s)| b == &run.block_id && s.contains("Follow-up"))).await;
                break;
            }
            let token = fx.bridge.launches.lock()[i]["env"]["FUGUE_TRIGGER_SESSION_TOKEN"].clone();
            fx.bridge.sessions.lock().last_mut().unwrap().windows.last_mut().unwrap().blocks[0].agent = Some("agy".into());
            svc.trigger_reply(&json!({"session_token":token,"text":"Reply"}), Some(&run.block_id)).await.unwrap();
            if i == 0 {
                fx.bridge.sessions.lock().last_mut().unwrap().windows[0].blocks[0].agent = None;
            }
        }
        assert_eq!(fx.bridge.launches.lock().len(), 2);
        let book = Ledger::load(&svc.state_dir);
        assert_eq!(book.runs.len(), 2);
        assert!(fx.bridge.get_block(&book.runs[0].block_id).unwrap().agent.is_none());
        assert_ne!(book.runs[0].block_id, book.runs[1].block_id);
        svc.shutdown();
        svc.wait_for_trigger_shutdown().await;
    }
}

#[test]
fn a_follow_up_observes_a_temporary_split_before_the_next_sweep() {
    let fx = fixture();
    limits(&fx, 1, 0);
    let id = managed(&fx, now_ms() - 120_000, Status::Completed);
    let block = fx.bridge.get_block(&id).unwrap();
    let original = fx.bridge.sessions.lock().clone();
    let sibling = original[0].windows[0].blocks[0].clone();
    fx.bridge.sessions.lock()[0].windows[1].blocks.push(sibling);
    fx.svc.observe_trigger_owner(&mut fx.svc.personal_trigger.ledger.lock().runs[0], &block);
    *fx.bridge.sessions.lock() = original;
    fx.svc.reclaim_trigger_tabs(now_ms());
    assert!(fx.svc.personal_trigger.ledger.lock().runs[0].taken_over);
    assert!(fx.bridge.get_block(&id).is_some());
}

#[cfg(unix)]
#[tokio::test]
async fn a_stop_during_launch_does_not_leave_a_managed_block() {
    let fx = provider_fixture(json!({}));
    let svc = &fx.svc;
    listen(svc).await;
    let service = svc.clone();
    *fx.bridge.on_launch.lock() = Some(Box::new(move || {
        service.inbound_trigger(&event("430002", "430001", true), true);
    }));
    svc.inbound_trigger(&event("430001", "", false), false);
    until(|| !fx.bridge.launches.lock().is_empty()).await;
    // Wait for the blocking launch, including its failed mark_running cleanup.
    let _workspace = svc.personal_trigger.workspace.lock().await;
    let book = svc.personal_trigger.ledger.lock().clone();
    assert_eq!(book.runs[0].current().unwrap().status, Status::Stopped);
    assert!(svc.personal_trigger.managed_blocks.read().is_empty());
    assert!(fx.bridge.get_block("block:launched").is_none());
    svc.shutdown();
    svc.wait_for_trigger_shutdown().await;
}
