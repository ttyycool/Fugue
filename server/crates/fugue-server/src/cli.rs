//! `fugue` from the server binary: when it is called `fugue` (a symlink to `fugue-server`) or as
//! `fugue-server ctl …`, it runs the `fugue` CLI (`fugue-cli` crate), the same command the
//! standalone `fugue` binary and the Fugue app's `Contents/Resources/bin/fugue` are.

use serde_json::{json, Value};

/// True when this process should act as the `fugue` CLI rather than the server.
pub fn invoked_as_cli(argv0: &str, args: &[String]) -> bool {
    let name = std::path::Path::new(argv0)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("");
    let name = name.strip_suffix(".exe").unwrap_or(name);
    name == "fugue" || args.first().map(String::as_str) == Some("ctl")
}

/// Runs the CLI (arguments without argv0; a leading `ctl` is dropped) and returns the exit code.
pub fn run(args: Vec<String>) -> i32 {
    let args: Vec<String> = if args.first().map(String::as_str) == Some("ctl") { args[1..].to_vec() } else { args };
    fugue_cli::run(args)
}

/// What stopping this machine's server would interrupt, one line per terminal
/// (`server.busy_terminals`), for a client that asks before it stops the server (the Windows
/// tray's "停止服务并完全退出"). None when the server does not answer within 2 s (not running,
/// or too old to have the method).
pub fn busy_terminal_lines() -> Option<Vec<String>> {
    let env: fugue_cli::state_dir::Env = std::env::vars().collect();
    let path = fugue_cli::framed::server_socket_path(&env)?;
    let mut socket = fugue_cli::framed::FramedSocket::open(&path, std::time::Duration::from_secs(2))?;
    let reply = socket.rpc("server.busy_terminals", json!({})).ok()?;
    Some(busy_lines(&reply))
}

/// `server.busy_terminals`'s terminals as "name：reason" lines, worded like the tray's other text.
pub fn busy_lines(reply: &Value) -> Vec<String> {
    reply
        .get("terminals")
        .and_then(Value::as_array)
        .map(|list| {
            list.iter()
                .map(|t| {
                    let name = t.get("name").and_then(Value::as_str).unwrap_or("终端");
                    let reason = match t.get("reason").and_then(Value::as_str) {
                        Some("blocked") => "在等你回应",
                        Some("unseen") => "有未读的回复",
                        _ => "正在工作",
                    };
                    format!("{name}：{reason}")
                })
                .collect()
        })
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn busy_lines_name_each_terminal_and_its_reason() {
        let reply = json!({"count": 3, "terminals": [
            {"block_id": "block:a", "name": "MR 1234567 报错", "reason": "working"},
            {"block_id": "block:b", "name": "登录页面需求", "reason": "blocked"},
            {"block_id": "block:c", "name": "SnackShop 设计预览", "reason": "unseen"},
        ]});
        assert_eq!(busy_lines(&reply), vec![
            "MR 1234567 报错：正在工作",
            "登录页面需求：在等你回应",
            "SnackShop 设计预览：有未读的回复",
        ]);
        assert!(busy_lines(&json!({})).is_empty());
    }

    fn args(s: &str) -> Vec<String> {
        s.split_whitespace().map(String::from).collect()
    }

    #[test]
    fn the_binary_becomes_the_cli_by_name_or_ctl() {
        assert!(invoked_as_cli("/home/u/.local/bin/fugue", &[]));
        assert!(invoked_as_cli("fugue-server", &args("ctl ls")));
        assert!(!invoked_as_cli("/usr/bin/fugue-server", &args("--state-dir /tmp/x")));
    }
}
