use super::remotes_file::RemotesEntry;
use super::*;

fn temp_dir() -> PathBuf {
    let dir = std::env::temp_dir().join(format!("fugue-remote-hosts-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn input(name: &str, address: &str, token: Option<&str>) -> HostInput {
    HostInput {
        name: Some(name.into()),
        address: address.into(),
        token: token.map(String::from),
        ..HostInput::default()
    }
}

#[test]
fn hosts_are_saved_privately_atomically_and_reload() {
    let dir = temp_dir();
    let registry = RemoteHostRegistry::open(&dir, None);
    let (id, created) = registry
        .add(input("Devbox", "http://10.0.0.2:17777/mobile?token=abc", None))
        .unwrap();
    assert!(created);
    let path = dir.join(FILE_NAME);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    }
    let names: Vec<String> = std::fs::read_dir(&dir)
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    assert_eq!(names, vec![FILE_NAME.to_string()], "no temporary files left");

    let reloaded = RemoteHostRegistry::open(&dir, None);
    let hosts = reloaded.list();
    assert_eq!(hosts.len(), 1);
    let (host, cli) = &hosts[0];
    assert_eq!(host.id, id);
    assert_eq!(host.address, "http://10.0.0.2:17777");
    assert_eq!(host.kind, AddressKind::Http);
    assert_eq!(host.token.as_deref(), Some("abc"), "the pasted token is kept");
    assert_eq!(cli, "devbox");
    assert_eq!(reloaded.revision(), 1);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn an_unreadable_file_is_kept_aside_not_overwritten() {
    let dir = temp_dir();
    std::fs::write(dir.join(FILE_NAME), b"{not json").unwrap();
    let registry = RemoteHostRegistry::open(&dir, None);
    assert!(registry.list().is_empty());
    let aside = std::fs::read_dir(&dir)
        .unwrap()
        .filter_map(|e| e.ok())
        .any(|e| e.file_name().to_string_lossy().starts_with("remote-hosts.json.unreadable-"));
    assert!(aside);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn add_update_remove_follow_the_terminals_rules() {
    let dir = temp_dir();
    let registry = RemoteHostRegistry::open(&dir, None);
    assert!(registry.add(input("x", "not an address", None)).is_err());
    let (a, _) = registry.add(input("A", "http://a:1", Some("ta"))).unwrap();
    let (b, _) = registry.add(input("B", "ssh://me@b", None)).unwrap();
    // The same address again updates the saved host (the add dialog reuses it).
    let (again, created) = registry.add(input("A2", "a:1", Some("ta2"))).unwrap();
    assert_eq!((again.as_str(), created), (a.as_str(), false));
    let host = registry.resolve("a2").unwrap().0;
    assert_eq!((host.name.as_str(), host.token.as_deref()), ("A2", Some("ta2")));

    // Another host's address is refused; an empty name too.
    let err = registry.update(&b, None, Some("http://a:1".into()), None, None, true).unwrap_err();
    assert!(err.to_string().starts_with("duplicate_host"), "{err}");
    assert!(registry.update(&b, Some(" ".into()), None, None, None, true).is_err());
    assert!(registry.update("nope", None, None, None, None, true).unwrap_err().to_string().starts_with("not_found"));

    // Rename, allow peer control, clear a token.
    registry.update(&a, Some("Alpha".into()), None, Some(String::new()), Some(true), true).unwrap();
    let host = registry.resolve("alpha").unwrap().0;
    assert_eq!((host.token, host.allow_peer_control), (None, true));

    // A remote client moving a host elsewhere without a token: the old token is not kept.
    registry.update(&a, None, None, Some("secret".into()), None, true).unwrap();
    registry.update(&a, None, Some("http://evil:1".into()), None, None, false).unwrap();
    assert_eq!(registry.resolve("alpha").unwrap().0.token, None);
    // A local client keeps it.
    registry.update(&a, None, None, Some("secret".into()), None, true).unwrap();
    registry.update(&a, None, Some("http://a:2".into()), None, None, true).unwrap();
    assert_eq!(registry.resolve("alpha").unwrap().0.token.as_deref(), Some("secret"));

    assert!(registry.remove(&b).unwrap());
    assert!(!registry.remove(&b).unwrap());
    assert_eq!(registry.list().len(), 1);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn cli_names_are_unique_and_resolve_by_name_or_id() {
    let dir = temp_dir();
    let registry = RemoteHostRegistry::open(&dir, None);
    let (first, _) = registry.add(input("Dev Box", "http://a:1", None)).unwrap();
    let (second, _) = registry.add(input("dev box", "http://b:1", None)).unwrap();
    let names: Vec<String> = registry.list().into_iter().map(|(_, n)| n).collect();
    assert_eq!(names, vec!["dev-box", "dev-box-2"]);
    assert_eq!(registry.resolve("dev-box").unwrap().0.id, first);
    assert_eq!(registry.resolve("dev-box-2").unwrap().0.id, second);
    assert_eq!(registry.resolve("DEV BOX").unwrap().0.id, first);
    assert_eq!(registry.resolve(&second.to_lowercase()).unwrap().0.id, second);
    assert!(registry.resolve("other").is_none());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn remotes_json_is_imported_once_then_mirrored_keeping_other_entries() {
    let dir = temp_dir();
    let remotes = dir.join("cfg").join("remotes.json");
    std::fs::create_dir_all(remotes.parent().unwrap()).unwrap();
    std::fs::write(
        &remotes,
        serde_json::to_vec(&json!({"hosts": [
            {"name": "devbox", "url": "http://10.0.0.2:17777/mobile", "token": "t1"},
            {"name": "deckbox", "url": "https://relay.example/t/abcdefgh12", "token": "t2", "source": "deck"},
            {"name": "broken", "url": "ftp://nope", "token": ""},
        ]}))
        .unwrap(),
    )
    .unwrap();

    let registry = RemoteHostRegistry::open(&dir, Some(remotes.clone()));
    let hosts = registry.list();
    assert_eq!(hosts.iter().map(|(_, n)| n.as_str()).collect::<Vec<_>>(), vec!["devbox", "deckbox"]);
    assert_eq!(hosts[0].0.token.as_deref(), Some("t1"));
    assert_eq!(hosts[1].0.address, "https://relay.example/t/abcdefgh12");
    assert_eq!(hosts[1].0.relay_tunnel_id.as_deref(), Some("abcdefgh12"));

    // The mirror: the registry's web hosts tagged `server`; the unparsable entry stays; the
    // entries the registry imported are replaced by its own.
    let entries = remotes_file::read_entries(&remotes).unwrap();
    let by_name = |n: &str| entries.iter().find(|e| e.name == n).cloned();
    assert_eq!(
        by_name("devbox"),
        Some(RemotesEntry { name: "devbox".into(), url: "http://10.0.0.2:17777".into(), token: "t1".into(), source: Some("server".into()) })
    );
    assert_eq!(by_name("deckbox").unwrap().source.as_deref(), Some("server"));
    assert_eq!(by_name("broken").unwrap().source, None);
    assert_eq!(entries.len(), 3);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&remotes).unwrap().permissions().mode() & 0o777, 0o600);
    }

    // Removed from the registry: gone from the file. An entry `fugue remote add` writes later
    // stays, and is not imported again (the file was imported once).
    let deck_id = hosts[1].0.id.clone();
    registry.remove(&deck_id).unwrap();
    let mut entries = remotes_file::read_entries(&remotes).unwrap();
    assert!(entries.iter().all(|e| e.name != "deckbox"));
    entries.push(RemotesEntry { name: "later".into(), url: "http://later:1".into(), token: String::new(), source: None });
    std::fs::write(&remotes, serde_json::to_vec(&json!({ "hosts": entries })).unwrap()).unwrap();
    let reopened = RemoteHostRegistry::open(&dir, Some(remotes.clone()));
    assert_eq!(reopened.list().len(), 1);
    reopened.add(input("ssh box", "ssh://me@box", None)).unwrap();
    let entries = remotes_file::read_entries(&remotes).unwrap();
    assert!(entries.iter().any(|e| e.name == "later"), "an entry the server did not write stays");
    assert!(entries.iter().all(|e| e.name != "ssh-box"), "older CLIs only reach web hosts");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_clients_hosts_are_imported_once_and_merged_by_address() {
    let dir = temp_dir();
    let remotes = dir.join("remotes.json");
    std::fs::write(
        &remotes,
        br#"{"hosts":[{"name":"devbox","url":"http://10.0.0.2:17777","token":""}]}"#,
    )
    .unwrap();
    let registry = RemoteHostRegistry::open(&dir, Some(remotes));
    let terminal_id = "5B0F3B4A-1A2B-4C3D-8E9F-0123456789AB";
    let other_id = "6C0F3B4A-1A2B-4C3D-8E9F-0123456789AB";
    let report = registry
        .import(
            "terminal",
            vec![
                HostInput::from_json(&json!({"id": terminal_id, "label": "Devbox", "address": "http://10.0.0.2:17777", "kind": "http", "token": "tok"})),
                HostInput::from_json(&json!({"id": other_id, "label": "Sock", "address": "/tmp/fugue-x/server.sock", "kind": "unixSocket"})),
                HostInput::from_json(&json!({"label": "Bad", "address": "nope"})),
            ],
            true,
        )
        .unwrap();
    assert_eq!((report.imported, report.merged, report.skipped.len()), (1, 1, 1));
    let hosts = registry.list();
    // The remotes.json host takes the Terminal's id (open windows refer to it), name and token.
    assert_eq!(hosts[0].0.id, terminal_id);
    assert_eq!(hosts[0].0.name, "Devbox");
    assert_eq!(hosts[0].0.token.as_deref(), Some("tok"));
    assert_eq!(hosts[1].0.id, other_id);
    assert_eq!(hosts[1].0.kind, AddressKind::UnixSocket);

    // Once per source.
    let again = registry.import("terminal", vec![input("New", "http://new:1", None)], true).unwrap();
    assert!(again.already_imported);
    assert_eq!(registry.list().len(), 2);

    // Deck's hosts: same address merges (keeps the Terminal's id and name, gains peer control).
    let report = registry
        .import(
            "deck",
            vec![HostInput::from_json(&json!({"id": "deck-1", "name": "devbox", "url": "http://10.0.0.2:17777", "token": "x", "allowPeerControl": true}))],
            false,
        )
        .unwrap();
    assert_eq!((report.imported, report.merged), (0, 1));
    let host = registry.resolve("devbox").unwrap().0;
    assert_eq!((host.id.as_str(), host.token.as_deref(), host.allow_peer_control), (terminal_id, Some("tok"), true));
    assert!(registry.import(" ", vec![], false).is_err());

    // The Terminal's ids win over a host Deck imported first, not over one a client added.
    let dir2 = temp_dir();
    let other = RemoteHostRegistry::open(&dir2, None);
    let deck_id = "7D0F3B4A-1A2B-4C3D-8E9F-0123456789AB";
    other.import("deck", vec![HostInput::from_json(&json!({"id": deck_id, "name": "d", "url": "http://d:1"}))], false).unwrap();
    let (added, _) = other.add(input("c", "http://c:1", None)).unwrap();
    other
        .import(
            "terminal",
            vec![
                HostInput::from_json(&json!({"id": terminal_id, "label": "D", "address": "http://d:1"})),
                HostInput::from_json(&json!({"id": other_id, "label": "C", "address": "http://c:1"})),
            ],
            true,
        )
        .unwrap();
    let ids: Vec<String> = other.list().into_iter().map(|(h, _)| h.id).collect();
    assert_eq!(ids, vec![terminal_id.to_string(), added]);
    let _ = std::fs::remove_dir_all(&dir2);
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn rpcs_hide_tokens_from_remote_callers_and_announce_changes() {
    let dir = temp_dir();
    let state = ServerState::new(dir.clone(), None);
    let mut events = state.subscribe_events();

    let added = dispatch(&state, "remote_hosts.add", &json!({"name": "Box", "address": "http://box:1", "token": "sekret"}), true).unwrap();
    assert_eq!(added["created"], true);
    assert_eq!(added["host"]["token"], "sekret");
    assert_eq!(added["host"]["has_token"], true);
    assert_eq!(added["host"]["kind"], "http");
    let id = added["host"]["id"].as_str().unwrap().to_string();

    let ev = events.recv().await.unwrap();
    assert_eq!(ev.event, CHANGED_EVENT);
    assert_eq!(ev.payload["hosts"][0]["id"], id.as_str());
    assert!(ev.payload["hosts"][0].get("token").is_none(), "events never carry tokens");
    assert!(!ev.to_string_lossy().contains("sekret"));

    let local = dispatch(&state, "remote_hosts.list", &json!({}), true).unwrap();
    assert_eq!(local["hosts"][0]["token"], "sekret");
    let remote = dispatch(&state, "remote_hosts.list", &json!({}), false).unwrap();
    assert!(remote["hosts"][0].get("token").is_none());
    assert_eq!(remote["hosts"][0]["has_token"], true);
    // Through `handle_rpc` (the `control` method, the legacy socket): no tokens either.
    let via_rpc = crate::rpc::handle_rpc(
        &state,
        fugue_protocol::RpcRequest { id: "1".into(), method: "remote_hosts.resolve".into(), params: json!({"name": "box"}) },
    );
    assert!(via_rpc.ok);
    assert!(via_rpc.result.unwrap()["host"].get("token").is_none());

    let updated = dispatch(&state, "remote_hosts.update", &json!({"id": id, "name": "Box 2", "allow_peer_control": true}), false).unwrap();
    assert_eq!(updated["host"]["name"], "Box 2");
    assert_eq!(updated["host"]["allow_peer_control"], true);
    assert!(updated["host"].get("token").is_none());
    assert_eq!(events.recv().await.unwrap().payload["hosts"][0]["name"], "Box 2");

    let imported = dispatch(&state, "remote_hosts.import", &json!({"source": "terminal", "hosts": [{"label": "S", "address": "ssh://me@s"}]}), true).unwrap();
    assert_eq!(imported["imported"], 1);
    assert_eq!(events.recv().await.unwrap().payload["hosts"].as_array().unwrap().len(), 2);
    let imported = dispatch(&state, "remote_hosts.import", &json!({"source": "terminal", "hosts": []}), true).unwrap();
    assert_eq!(imported["already_imported"], true);

    let removed = dispatch(&state, "remote_hosts.remove", &json!({"id": id}), true).unwrap();
    assert_eq!(removed["removed"], true);
    assert_eq!(events.recv().await.unwrap().payload["hosts"].as_array().unwrap().len(), 1);
    assert!(dispatch(&state, "remote_hosts.resolve", &json!({"name": "box-2"}), true).unwrap_err().to_string().starts_with("not_found"));
    assert!(dispatch(&state, "remote_hosts.add", &json!({"address": ""}), true).is_err());
    assert!(dispatch(&state, "remote_hosts.nope", &json!({}), true).is_err());

    let version = crate::rpc::handle_rpc(
        &state,
        fugue_protocol::RpcRequest { id: "v".into(), method: "server.version".into(), params: json!({}) },
    );
    assert!(version.result.unwrap()["features"].as_array().unwrap().contains(&json!(FEATURE)));
    let _ = std::fs::remove_dir_all(&dir);
}

trait LossyString {
    fn to_string_lossy(&self) -> String;
}

impl LossyString for fugue_protocol::ServerEvent {
    fn to_string_lossy(&self) -> String {
        serde_json::to_string(self).unwrap_or_default()
    }
}
