//! The server classifies background work as both apps do: Fugue's `BackgroundBadgeParityTests`
//! and Deck's `DeckBackgroundBadgeParityTests` read the same cases file. A row shows the working
//! dots when the phase is working or the agent rests on background work (Deck's
//! `showsWorkingDots`); background work alone is phase working (decision D5), never idle or done.

use fugue_agents::records::classify_background;
use fugue_agents::{ActivityMachine, Signal};
use fugue_protocol::{BgPhase, Phase, ProgramStatusRecord};
use serde_json::Value;
use std::collections::BTreeMap;
use std::path::Path;

fn state(v: &str) -> i32 {
    ["idle", "working", "done", "blocked", "error"]
        .iter()
        .position(|s| *s == v)
        .expect("state") as i32
}

fn kind(v: Option<&Value>) -> i32 {
    match v.and_then(|k| k.as_str()) {
        Some("permission") => 1,
        Some("question") => 2,
        Some("auth") => 3,
        _ => 0,
    }
}

#[test]
fn background_badge_cases_match_both_apps() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../Tests/FugueTests/Fixtures/background-badge-cases.json");
    let raw = std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    let file: Value = serde_json::from_str(&raw).unwrap();
    let cases = file["cases"].as_array().unwrap();
    assert!(cases.len() >= 10);
    let mut failures = Vec::new();
    for case in cases {
        let name = case["name"].as_str().unwrap();
        let mut records = BTreeMap::new();
        for (i, (id, r)) in case["records"].as_object().unwrap().iter().enumerate() {
            let s = |k: &str| r.get(k).and_then(|v| v.as_str()).unwrap_or("").to_string();
            records.insert(
                id.clone(),
                ProgramStatusRecord {
                    id: id.clone(),
                    state: state(r["state"].as_str().unwrap()),
                    kind: kind(r.get("kind")),
                    progress: -1,
                    app: s("app"),
                    message: s("msg"),
                    title: s("title"),
                    updated_at_ms: 1_000 + i as i64,
                    seen: false,
                },
            );
        }
        let want_phase = match case["phase"].as_str() {
            None => None,
            Some("alongside") => Some(BgPhase::Alongside),
            Some("waitingForAgents") => Some(BgPhase::WaitingForAgents),
            Some("turnEnded") => Some(BgPhase::TurnEnded),
            Some(other) => panic!("{name}: unknown phase {other}"),
        };
        let got = classify_background(&records).map(|b| b.phase);
        if case.get("dots").is_some_and(|d| !d.is_null()) && got != want_phase {
            failures.push(format!(
                "{name}: background phase {got:?}, expected {want_phase:?}"
            ));
        }
        if let Some(dots) = case["dots"].as_bool() {
            let mut machine = ActivityMachine::new(2_000, false);
            machine.apply(Signal::Records(records.clone()), 2_000);
            let a = machine.activity();
            let resting = a.background.as_ref().is_some_and(|b| b.own_turn_over);
            if (a.phase == Phase::Working || resting) != dots {
                failures.push(format!("{name}: phase {:?}, dots expected {dots}", a.phase));
            }
            if resting && !matches!(a.phase, Phase::Working | Phase::Blocked) {
                failures.push(format!(
                    "{name}: background work alone is {:?}, not working",
                    a.phase
                ));
            }
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}
