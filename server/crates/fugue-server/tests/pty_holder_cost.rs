//! What a PTY holder costs: keystroke-to-echo latency through a holder against a terminal the
//! server runs itself, and one host's memory for five idle terminals (set
//! FUGUE_HOLDER_COST_TABS=100 for a larger run). Ignored by default.
//!
//! cargo test --release -p fugue-server --test pty_holder_cost -- --ignored --nocapture
#![cfg(unix)]

mod holder_support;

use holder_support::*;
use std::sync::Arc;
use std::time::{Duration, Instant};

const KEYS: usize = 300;

/// Median and 95th percentile (µs) from typing a key to its echo reaching the server's output.
async fn echo_latency(state: &Arc<fugue_server::ServerState>, block: &str) -> (u128, u128) {
    let actor = state.get_block(block).unwrap();
    let mut output = actor.subscribe_raw();
    // Let the program settle.
    tokio::time::sleep(Duration::from_millis(300)).await;
    while output.try_recv().is_ok() {}
    let mut samples = Vec::with_capacity(KEYS);
    for i in 0..KEYS {
        let key = [b'a' + (i % 26) as u8];
        let start = Instant::now();
        actor.write_input(&key).unwrap();
        loop {
            let chunk = tokio::time::timeout(Duration::from_secs(2), output.recv()).await.expect("echo").expect("open");
            if chunk.contains(&key[0]) {
                break;
            }
        }
        samples.push(start.elapsed().as_micros());
    }
    samples.sort_unstable();
    (samples[KEYS / 2], samples[KEYS * 95 / 100])
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn keystroke_echo_latency_through_a_holder_and_direct() {
    let scratch = Scratch::new("lat");
    // `cat` in the terminal's cooked mode: the echo comes from the terminal itself.
    let direct = fugue_server::ServerState::new(scratch.dir.join("d"), None);
    let held = server_with_holders(&scratch.dir.join("h"));
    let d = new_session(&direct, &scratch.dir, &["/bin/cat"]);
    let h = new_session(&held, &scratch.dir, &["/bin/cat"]);
    assert!(holder_of(&held, &h).is_some() && holder_of(&direct, &d).is_none());
    for round in 0..2 {
        let (dm, dp) = echo_latency(&direct, &d).await;
        let (hm, hp) = echo_latency(&held, &h).await;
        println!("round {round}: direct median {dm} µs p95 {dp} µs; holder median {hm} µs p95 {hp} µs ({KEYS} keys each)");
    }
    direct.shutdown_all();
    held.shutdown_all();
    scratch.assert_no_holders(Duration::from_secs(2));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore]
async fn an_idle_holders_memory() {
    let scratch = Scratch::new("mem");
    let held = server_with_holders(&scratch.dir);
    let count = std::env::var("FUGUE_HOLDER_COST_TABS").ok().and_then(|n| n.parse::<usize>().ok()).unwrap_or(5);
    let blocks: Vec<String> = (0..count).map(|_| new_session(&held, &scratch.dir, &["/bin/cat"])).collect();
    tokio::time::sleep(Duration::from_secs(2)).await;
    let hosts: std::collections::BTreeSet<_> = blocks.iter()
        .map(|block| holder_of(&held, block).unwrap()["holder_pid"].as_i64().unwrap()).collect();
    assert_eq!(hosts.len(), 1);
    println!("{} terminals in one host", blocks.len());
    for pid in hosts {
        let out = std::process::Command::new("/bin/ps").args(["-o", "rss=,vsz=", "-p", &pid.to_string()]).output().unwrap();
        let fields: Vec<String> = String::from_utf8_lossy(&out.stdout).split_whitespace().map(String::from).collect();
        let footprint = std::process::Command::new("/usr/bin/footprint").args(["-p", &pid.to_string()]).output().ok();
        let phys = footprint
            .map(|o| String::from_utf8_lossy(&o.stdout).lines().find(|l| l.contains("Footprint:") || l.contains("phys_footprint")).unwrap_or("").trim().to_string())
            .unwrap_or_default();
        println!("holder {pid}: rss {} KiB, vsz {} KiB; {phys}", fields.first().map_or("?", |s| s), fields.get(1).map_or("?", |s| s));
    }
    held.shutdown_all();
    scratch.assert_no_holders(Duration::from_secs(2));
}
