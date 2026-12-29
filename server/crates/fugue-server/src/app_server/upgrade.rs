//! A keeper cannot transfer its child. Keepers of earlier builds are a process of their own or
//! a worker in the terminals' host, which they then keep alive after its terminals moved on.
//! During a planned restart, before reconnecting the CLIs, retire such a keeper only if its
//! local app-server confirms that every loaded thread is idle and persisted. Busy or
//! unrecognized servers are adopted as they are, including after an unexpected crash.

use super::keeper;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::path::Path;
use std::time::Duration;
use tokio_tungstenite::tungstenite::{client::IntoClientRequest, http::header, Message};

type Socket = tokio_tungstenite::WebSocketStream<tokio::net::TcpStream>;

async fn call(socket: &mut Socket, id: usize, method: &str, params: Value) -> Option<Value> {
    let request = json!({"id": id, "method": method, "params": params});
    socket.send(Message::text(request.to_string())).await.ok()?;
    while let Some(Ok(frame)) = socket.next().await {
        let Message::Text(text) = frame else { continue };
        let mut reply: Value = serde_json::from_str(text.as_str()).ok()?;
        if reply["id"] == id {
            return reply.get_mut("result").map(Value::take);
        }
    }
    None
}

fn safe_to_reconnect(thread: &Value) -> bool {
    thread["status"]["type"] == "idle"
        && thread["ephemeral"] == false
        && thread["path"].as_str().is_some_and(|p| Path::new(p).is_file())
}

async fn idle(url: &str, token: &str) -> Option<()> {
    // Only the local upstream the previous host started. Never send a token to
    // an address from an arbitrary record or follow a redirect.
    let port = url.strip_prefix("ws://127.0.0.1:")?.parse::<u16>().ok()?;
    let mut req = url.into_client_request().ok()?;
    req.headers_mut().insert(header::AUTHORIZATION, format!("Bearer {token}").parse().ok()?);
    let stream = tokio::net::TcpStream::connect((std::net::Ipv4Addr::LOCALHOST, port)).await.ok()?;
    let (mut socket, _) = tokio_tungstenite::client_async(req, stream).await.ok()?;
    call(
        &mut socket,
        1,
        "initialize",
        json!({
            "clientInfo":{"name":"fugue_update","version":env!("CARGO_PKG_VERSION")},
            "capabilities":{"experimentalApi":true}
        }),
    )
    .await?;
    socket.send(Message::text(r#"{"method":"initialized"}"#)).await.ok()?;
    let list = call(&mut socket, 2, "thread/loaded/list", json!({})).await?;
    if !list["nextCursor"].is_null() {
        return None;
    }
    for (i, id) in list["data"].as_array()?.iter().enumerate() {
        let id = id.as_str()?;
        let result = call(&mut socket, i + 3, "thread/read", json!({"threadId":id,"includeTurns":false})).await?;
        if result["thread"]["id"] != id || !safe_to_reconnect(&result["thread"]) {
            return None;
        }
    }
    Some(())
}

pub async fn retire_idle_legacy_keepers(runtime: &Path) {
    let dir = runtime.join("app-server");
    let Ok(files) = std::fs::read_dir(&dir) else { return };
    for file in files.flatten() {
        let path = file.path();
        if !path.to_string_lossy().ends_with(".keeper.json") {
            continue;
        }
        let Some(record) = keeper::read_record(&path) else { continue };
        if record.own_host || !matches!(record.provider.as_str(), "codex" | "traex") {
            continue;
        }
        let socket = path.with_extension("sock");
        let token_path = dir.join(format!("{}-{}.token", record.provider, record.proxy_port));
        if socket != Path::new(&record.keeper_socket) || token_path != Path::new(&record.token_file) {
            continue;
        }
        let Ok(token) = std::fs::read_to_string(token_path) else { continue };
        if !matches!(tokio::time::timeout(Duration::from_secs(2), idle(&record.url, token.trim())).await, Ok(Some(()))) {
            continue;
        }
        let Ok(link) = keeper::attach(&socket, Duration::from_millis(500)) else { continue };
        if link.welcome.keeper_pid != record.keeper_pid
            || link.welcome.app_server_pid != record.app_server_pid
            || link.welcome.own_host
            || link.welcome.url != record.url
        {
            continue;
        }
        if keeper::tell(&link.stream, false).is_err() {
            continue;
        }
        for _ in 0..40 {
            if !path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_idle_saved_threads_can_migrate_from_legacy_keepers() {
        let path = std::env::current_exe().unwrap();
        let mut t = json!({"status":{"type":"idle"},"ephemeral":false,"path":path});
        assert!(safe_to_reconnect(&t));
        t["status"]["type"] = json!("active");
        assert!(!safe_to_reconnect(&t));
        t["status"]["type"] = json!("idle");
        t["ephemeral"] = json!(true);
        assert!(!safe_to_reconnect(&t));
        t["ephemeral"] = json!(false);
        t["path"] = Value::Null;
        assert!(!safe_to_reconnect(&t));
        assert!(!safe_to_reconnect(&Value::Null));
    }
}
