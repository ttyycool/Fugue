//! A stand-in for an agent's terminal UI whose environment can be read, as a real agent's can: a
//! link named after the agent to this very test program, run with [`TUI`]. (macOS withholds the
//! environment of its own programs, a link to `perl` or `sh` included.) Linked as `agy` it is an
//! Antigravity ([`AGY`]).
#![allow(dead_code)]

use std::path::{Path, PathBuf};

/// What the link is run with.
pub const TUI: [&str; 5] = ["--quiet", "--ignored", "--nocapture", "--exact", "stub_agent::terminal_ui"];
/// The conversation it is on; it does nothing without one.
pub const THREAD: &str = "STUB_THREAD";

/// `<dir>/<agent>`, the link.
pub fn link(dir: &Path, agent: &str) -> PathBuf {
    std::fs::create_dir_all(dir).unwrap();
    let link = dir.join(agent);
    std::os::unix::fs::symlink(std::env::current_exe().unwrap(), &link).unwrap();
    link
}

/// The shell line that runs `agent` on conversation `thread` with these variables of its own.
pub fn line(agent: &Path, thread: &str, vars: &[(&str, &Path)]) -> String {
    let own: String = vars.iter().map(|(name, value)| format!("{name}='{}' ", value.display())).collect();
    format!("{own}{THREAD}={thread} '{}' {}", agent.display(), TUI.join(" "))
}

/// Codex in the folder it keeps its account and conversations in: its conversation's log there and
/// the writer lock held open, its input raw. Until it is killed.
#[test]
#[ignore = "the stand-in agent, for the tests that run one"]
fn terminal_ui() {
    let Ok(thread) = std::env::var(THREAD) else { return };
    let home = std::env::var_os("CODEX_HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from(std::env::var_os("HOME").unwrap()).join(".codex"));
    let locks = home.join("thread-writer-locks");
    std::fs::create_dir_all(&locks).unwrap();
    let _lock = std::fs::File::create(locks.join(format!("{thread}.lock"))).unwrap();
    let day = home.join("sessions/2026/12/23");
    std::fs::create_dir_all(&day).unwrap();
    let meta = serde_json::json!({ "type": "session_meta", "payload": { "id": thread, "cwd": "/tmp" } });
    std::fs::write(day.join(format!("rollout-2026-12-23T10-00-00-{thread}.jsonl")), format!("{meta}\n")).unwrap();
    std::process::Command::new("/bin/stty").args(["-icanon", "-echo"]).status().unwrap();
    println!("STUB READY");
    std::thread::sleep(std::time::Duration::from_secs(600));
}

/// The conversation the stand-in Antigravity is on without `--conversation`.
pub const AGY: &str = "7c1d2e3f-0000-4000-8000-0000000000a9";

/// Antigravity names its folder in its arguments, which the test runner would not take: under the
/// name `agy` this program is the stand-in before that starts.
#[cfg(target_os = "macos")]
#[used]
#[link_section = "__DATA,__mod_init_func"]
static BEFORE_MAIN: extern "C" fn() = {
    extern "C" fn start() {
        let args: Vec<String> = std::env::args().collect();
        if args.first().is_some_and(|program| program.ends_with("/agy")) {
            antigravity(&args[1..]);
            std::process::exit(0);
        }
    }
    start
};

/// Antigravity 1.6.3 as far as Fugue looks: its version, its models, `acp` waiting for requests,
/// and its terminal UI, which holds its conversation's lock in the folder it was given.
fn antigravity(args: &[String]) {
    let has = |word: &str| args.iter().any(|arg| arg == word);
    let value = |name: &str| {
        let at = args.iter().position(|arg| arg.split('=').next() == Some(name))?;
        Some(args[at].split_once('=').map_or_else(|| args[at + 1].clone(), |(_, value)| value.to_string()))
    };
    if has("--version") {
        return println!("1.6.3");
    }
    if has("models") {
        return println!("gemini-lab-1  Gemini Lab 1");
    }
    if has("acp") {
        std::io::copy(&mut std::io::stdin(), &mut std::io::sink()).unwrap();
        return;
    }
    let folder = PathBuf::from(std::env::var_os("HOME").unwrap()).join(value("--gemini_dir").unwrap_or_else(|| ".gemini".into()));
    let (data, id) = (folder.join("antigravity-cli"), value("--conversation").unwrap_or_else(|| AGY.into()));
    let logs = data.join("brain").join(&id).join(".system_generated/logs");
    for dir in [&logs, &data.join("presence"), &data.join("conversations")] {
        std::fs::create_dir_all(dir).unwrap();
    }
    let said = serde_json::json!({ "step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": format!("Said in {}.", folder.file_name().unwrap().to_str().unwrap()) });
    let asked = serde_json::json!({ "step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE", "content": "<USER_REQUEST>where</USER_REQUEST>" });
    std::fs::write(logs.join("transcript.jsonl"), format!("{asked}\n{said}\n")).unwrap();
    std::fs::write(data.join("conversations").join(format!("{id}.db")), "").unwrap();
    let _lock = std::fs::File::create(data.join("presence").join(format!("{id}.lock"))).unwrap();
    std::process::Command::new("/bin/stty").args(["-icanon", "-echo"]).status().unwrap();
    println!("STUB READY");
    std::thread::sleep(std::time::Duration::from_secs(600));
}
