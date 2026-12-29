//! The images of this computer a reply names, on a Web Shell page (`web_terminal::deck_images`): the
//! conversation carries an id for each, and only a signed-in owner page gets a file, by an id its
//! own conversation gave out, when the file is an image by its content. Over HTTP, with two Claude
//! Code conversations of a scratch home.
#![cfg(unix)]

use base64::Engine;
use fugue_feishu::web_terminal::page_id;
use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::server_config::CliOverrides;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method}: {:?}", resp.error);
    resp.result.unwrap()
}

/// A 2 x 1 PNG's header, with `mark` after it.
fn png(mark: &str) -> Vec<u8> {
    [b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR\0\0\0\x02\0\0\0\x01\x08\x02\0\0\0".as_slice(), mark.as_bytes()].concat()
}

/// A pane whose program is Claude Code, as far as the server can tell, with a conversation in which
/// the user says `prompt`, a tool puts out `output` and the agent says `reply`.
fn conversation(state: &Arc<ServerState>, home: &Path, name: &str, [prompt, output, reply]: [&str; 3]) -> String {
    let cwd = home.join("work").join(name);
    std::fs::create_dir_all(&cwd).unwrap();
    let command = ["/bin/sh", "-c", "stty -icanon -echo; exec /bin/cat"];
    let session = rpc(state, "session.create", json!({ "cwd": cwd, "command": command, "cols": 80, "rows": 24 }));
    let block = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let pid = &rpc(state, "block.inspect", json!({ "block_id": block }))["pid"];
    let (sessions, project) = (home.join(".claude/sessions"), home.join(".claude/projects/-work"));
    std::fs::create_dir_all(&sessions).unwrap();
    std::fs::create_dir_all(&project).unwrap();
    std::fs::write(sessions.join(format!("{pid}.json")), json!({ "sessionId": name, "cwd": "/work" }).to_string()).unwrap();
    let records = [
        json!({ "type": "user", "message": { "role": "user", "content": prompt } }),
        json!({ "type": "assistant", "message": { "role": "assistant", "content": [{ "type": "tool_use", "id": "t1", "name": "Bash", "input": { "command": "ls" } }] } }),
        json!({ "type": "user", "message": { "role": "user", "content": [{ "type": "tool_result", "tool_use_id": "t1", "content": output }] } }),
        json!({ "type": "assistant", "message": { "role": "assistant", "content": [{ "type": "text", "text": reply }] } }),
    ];
    let lines = records.into_iter().enumerate().map(|(k, mut record)| {
        record["uuid"] = json!(format!("{name}-{k}"));
        record["parentUuid"] = if k == 0 { Value::Null } else { json!(format!("{name}-{}", k - 1)) };
        format!("{record}\n")
    });
    std::fs::write(project.join(format!("{name}.jsonl")), lines.collect::<String>()).unwrap();
    rpc(state, "block.write", json!({ "block_id": block, "data": "\u{1b}]7501;state=done:app=claude-code\u{7}\n" }));
    block
}

/// A page's requests: `/nav` of `pane` with the session `token`.
struct Page {
    http: reqwest::Client,
    base: String,
    pane: String,
}

impl Page {
    async fn post(&self, token: Option<&str>, headers: &[(&str, &str)], body: Value) -> (u16, Value, reqwest::header::HeaderMap) {
        let mut request = self.http.post(format!("{}/s/{}/nav", self.base, self.pane)).json(&body);
        if let Some(token) = token {
            request = request.header("X-Fugue-Token", token);
        }
        for (name, value) in headers {
            request = request.header(*name, *value);
        }
        let resp = request.send().await.unwrap();
        let (status, headers) = (resp.status().as_u16(), resp.headers().clone());
        (status, resp.json().await.unwrap_or(Value::Null), headers)
    }

    /// What the reply of `pane`'s conversation names, once the server reads it.
    async fn named(&self, token: &str, pane: &str) -> Vec<Value> {
        for _ in 0..100 {
            let (_, answer, _) = self.post(Some(token), &[], json!({ "action": "deckTranscript", "pane": pane, "slim": true })).await;
            let turns = answer["transcript"]["turns"].as_array().cloned().unwrap_or_default();
            if let Some(turn) = turns.iter().find(|turn| turn["kind"] == "assistant") {
                let all = answer.to_string().matches("\"named\"").count();
                let named: Vec<Value> = turn["steps"].as_array().unwrap().iter().filter_map(|step| step["named"].as_array()).flatten().cloned().collect();
                assert_eq!(all, usize::from(!named.is_empty()), "beside the reply only: {answer}");
                // On a busy computer the next read has them.
                if !named.is_empty() {
                    return named;
                }
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        panic!("the conversation of {pane} was never read");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn only_an_image_the_conversations_reply_names_reaches_a_signed_in_page() {
    let dir = PathBuf::from(format!("/tmp/fg-named-{}", &uuid::Uuid::new_v4().simple().to_string()[..8]));
    let home = dir.join("home");
    let files = dir.join("files");
    std::fs::create_dir_all(&files).unwrap();
    let files = files.canonicalize().unwrap();
    std::env::set_var("HOME", &home);
    std::env::set_var("FUGUE_AGENT_HOME", &home);
    std::env::remove_var("CLAUDE_CONFIG_DIR");
    let write = |name: &str, bytes: &[u8]| {
        std::fs::write(files.join(name), bytes).unwrap();
        files.join(name).to_string_lossy().into_owned()
    };
    let secret = b"-----BEGIN OPENSSH PRIVATE KEY-----";
    let (shot, other, asked, listed) = (write("shot.png", &png("shot")), write("other.png", &png("other")), write("asked.png", &png("asked")), write("listed.png", &png("listed")));
    let unnamed = write("unnamed.png", &png("unnamed"));
    let not_images = [write("key.png", secret), write("drawing.png", b"<svg xmlns='http://www.w3.org/2000/svg' onload='alert(1)'/>"), files.join("link.png").to_string_lossy().into_owned()];
    std::os::unix::fs::symlink(write("key", secret), files.join("link.png")).unwrap();

    let state = ServerState::new(dir.join("state"), None);
    state.init_server_config(CliOverrides::default()).unwrap();
    state.start_http_listener().await.unwrap();
    let base = state.http_base_url().unwrap();
    let first = conversation(&state, &home, "first", [&asked, &listed, &format!("Saved to {shot}\n\n{}", not_images.join("\n"))]);
    let second = conversation(&state, &home, "second", ["go", "ok", &format!("![other]({other})")]);
    let second_block = second.clone();
    let (first, second) = (page_id(&first), page_id(&second));

    let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let http = reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).no_proxy().build().unwrap();
    let entry = http.get(&url).send().await.unwrap();
    let cookie = entry.headers()["set-cookie"].to_str().unwrap().split(';').next().unwrap().to_string();
    let token = cookie.split_once('=').unwrap().1.to_string();
    let page = Page { http, base: base.clone(), pane: first.clone() };

    // The reply's image, and neither the prompt's, the tool's, nor what is no image.
    let named = page.named(&token, &first).await;
    assert_eq!(named.iter().map(|n| (&n["path"], &n["w"], &n["h"])).collect::<Vec<_>>(), [(&json!(shot), &json!(2), &json!(1))]);
    let id = named[0]["id"].as_str().unwrap().to_string();
    let ask = |pane: &str, id: &str| json!({ "action": "deckNamedImage", "pane": pane, "id": id });
    let (status, answer, headers) = page.post(Some(&token), &[], ask(&first, &id)).await;
    assert_eq!((status, &answer["media_type"]), (200, &json!("image/png")));
    assert_eq!(base64::engine::general_purpose::STANDARD.decode(answer["data"].as_str().unwrap()).unwrap(), png("shot"));
    assert_eq!((&headers["x-content-type-options"], &headers["cache-control"]), (&"nosniff".parse().unwrap(), &"no-store".parse().unwrap()));
    assert!(headers["content-security-policy"].to_str().unwrap().contains("default-src 'none'"));

    // Not signed in, a session that is none, the cookie alone, and a page of another site.
    let refused = |(status, answer, _): (u16, Value, reqwest::header::HeaderMap)| {
        assert!(status == 403 && !answer.to_string().contains("data"), "{status} {answer}");
    };
    refused(page.post(None, &[], ask(&first, &id)).await);
    refused(page.post(Some("not-a-session"), &[], ask(&first, &id)).await);
    refused(page.post(None, &[("Cookie", &cookie)], ask(&first, &id)).await);
    refused(page.post(Some(&token), &[("Origin", "https://evil.example")], ask(&first, &id)).await);
    refused(page.post(Some(&token), &[("Sec-Fetch-Site", "same-site")], ask(&first, &id)).await);

    // Another conversation's image, by its id and by the pane; and whatever is no id given out.
    let theirs = page.named(&token, &second).await[0]["id"].as_str().unwrap().to_string();
    assert_eq!(page.post(Some(&token), &[], ask(&second, &theirs)).await.0, 200);
    let up = format!("{}/../files/shot.png", files.display());
    let encoded = shot.replace('/', "%2f").replace('.', "%2e");
    let mut tried = vec![ask(&first, &theirs), ask(&second, &id), ask("", &id), ask(&format!("{first}@a1b2"), &id)];
    tried.extend([&shot, &other, &asked, &listed, &unnamed, &up, &encoded].into_iter().chain(&not_images).map(|path| ask(&first, path)));
    // A path beside the id, or in the ways the page asked before, changes nothing.
    tried.extend([json!({ "action": "deckNamedImage", "pane": first, "path": shot }), json!({ "action": "deckPathImage", "pane": first, "path": shot })]);
    for body in tried {
        let (status, answer, _) = page.post(Some(&token), &[], body.clone()).await;
        assert!((400..500).contains(&status) && answer.get("data").is_none(), "{body}: {status} {answer}");
    }

    // The file became a link to something else since its id was given out, another image included; the
    // image it leads to has an id of its own.
    for other in [files.join("key"), files.join("unnamed.png")] {
        std::fs::remove_file(&shot).unwrap();
        std::os::unix::fs::symlink(other, &shot).unwrap();
        assert_eq!(page.post(Some(&token), &[], ask(&first, &id)).await.0, 404);
    }
    tokio::time::sleep(Duration::from_millis(1100)).await;
    let now = page.named(&token, &first).await[0]["id"].as_str().unwrap().to_string();
    let (status, answer, _) = page.post(Some(&token), &[], ask(&first, &now)).await;
    assert_eq!((status, base64::engine::general_purpose::STANDARD.decode(answer["data"].as_str().unwrap()).unwrap()), (200, png("unnamed")));
    assert_ne!(now, id);

    // Its pane closed: a page may still show the conversation it handed on.
    rpc(&state, "block.close", json!({ "block_id": second_block }));
    assert_eq!(page.post(Some(&token), &[], json!({ "action": "deckTranscript", "pane": second })).await.0, 409);
    assert_eq!(page.post(Some(&token), &[], ask(&second, &theirs)).await.0, 200);

    // The link made anew: the ids ended with the old one's sessions, and the new one's page gets others.
    let url = rpc(&state, "webshell.rotate", json!({}))["url"].as_str().unwrap().to_string();
    refused(page.post(Some(&token), &[], ask(&first, &now)).await);
    let entry = page.http.get(&url).send().await.unwrap();
    let token = entry.headers()["set-cookie"].to_str().unwrap().split([';', '=']).nth(1).unwrap().to_string();
    for (pane, id) in [(&first, &now), (&second, &theirs)] {
        assert_eq!(page.post(Some(&token), &[], ask(pane, id)).await.0, 404);
    }
    let last = page.named(&token, &first).await[0]["id"].as_str().unwrap().to_string();
    assert!(last != now && page.post(Some(&token), &[], ask(&first, &last)).await.0 == 200);

    // The Web Shell turned off: the session is over.
    rpc(&state, "webshell.set_enabled", json!({ "enabled": false }));
    refused(page.post(Some(&token), &[], ask(&first, &last)).await);
    state.shutdown_all();
    std::fs::remove_dir_all(&dir).ok();
}
