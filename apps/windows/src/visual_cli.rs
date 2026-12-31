//! Offline console endpoints used ONLY by visual_switch's private server.
//! No network, third-party CLI or credentials are required.
use serde_json::json;
use std::{fs, io::Write};
pub(super) fn run() -> bool {
    let Ok(exe) = std::env::current_exe() else {
        return false;
    };
    let Some(root) = exe.parent() else {
        return false;
    };
    if !root.join("isolated-switch").is_file() {
        return false;
    }
    let args: Vec<_> = std::env::args().skip(1).collect();
    // Keep the second PTY alive across both updates. Neither response
    // is present in the input echo, and there is no transcript to read.
    if exe.file_name().unwrap() == "gemini.exe" {
        if args.iter().any(|a| a == "--fugue-test-buffer") {
            println!("Notes ready");
            for line in std::io::stdin().lines() {
                match line.as_deref() {
                    Ok("ready") => println!("Meridian workspace ready"),
                    Ok("pending") => println!("Agent log pending"),
                    Ok(_) => continue,
                    Err(_) => break,
                }
            }
        }
        return true;
    }
    if exe.file_name().unwrap() == "codex.exe" {
        // The source comes up through the existing ConPTY history fixture.
        return !args.iter().any(|a| a == "--fugue-test-history");
    }
    if exe.file_name().unwrap() != "claude.exe" {
        return false;
    }
    if args.iter().any(|a| a == "--print") {
        println!(
            "{}",
            json!({"type":"control_response","response":{"subtype":"success","response":{"models":[
          {"value":"sonnet","displayName":"Sonnet 4.6","supportsEffort":true,"supportedEffortLevels":["low","medium","high"]}]}}})
        );
        return true;
    }
    if args.iter().any(|a| a == "--help" || a == "--version") {
        return true;
    }
    let Some(i) = args.iter().position(|s| s == "--") else {
        return true;
    };
    let Some(prompt) = args.get(i + 1) else {
        return true;
    };
    let cwd = std::env::current_dir().unwrap();
    assert_eq!(cwd, root.join("Meridian"));
    let encoded: String = cwd
        .to_string_lossy()
        .encode_utf16()
        .map(|ch| match u8::try_from(ch) {
            Ok(n) if n.is_ascii_alphanumeric() => n as char,
            _ => '-',
        })
        .collect();
    let id = uuid::Uuid::new_v4().to_string();
    let folder = root.join(".claude/projects").join(encoded);
    let sessions = root.join(".claude/sessions");
    fs::create_dir_all(&sessions).unwrap();
    fs::create_dir_all(&folder).unwrap();
    fs::write(
        sessions.join(format!("{}.json", std::process::id())),
        json!({"sessionId":id,"cwd":cwd}).to_string(),
    )
    .unwrap();
    let mut output = fs::File::create(folder.join(format!("{id}.jsonl"))).unwrap();
    for line in [
        json!({"type":"user","uuid":"user-1","sessionId":id,"message":{"role":"user","content":prompt}}),
        json!({"type":"assistant","uuid":"agent-1","sessionId":id,"message":{"id":"answer","role":"assistant","content":[{"type":"text","text":"The replacement terminal is ready."}]}}),
    ] {
        writeln!(output, "{line}").unwrap()
    }
    drop(output);
    let mut launches = fs::OpenOptions::new()
        .append(true)
        .create(true)
        .open(root.join("received.jsonl"))
        .unwrap();
    writeln!(
        launches,
        "{}",
        json!({"args":args,"prompt":prompt,"cwd":cwd,"pid":std::process::id()})
    )
    .unwrap();
    drop(launches);
    println!("Meridian handoff ready.");
    loop {
        let mut text = String::new();
        if !matches!(std::io::stdin().read_line(&mut text), Ok(n) if n>0) {
            break;
        }
        let mut inputs = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(root.join("typed.txt"))
            .unwrap();
        writeln!(inputs, "{}", text.trim()).unwrap();
    }
    true
}
