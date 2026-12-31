use super::*;
use crate::bridge::{launcher_flow_tests::fixture, settings::validate_personal_trigger};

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
    svc.trigger_reply(&json!({"session_token":token,"text":"Follow-up answer"}), pane).await.unwrap();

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
