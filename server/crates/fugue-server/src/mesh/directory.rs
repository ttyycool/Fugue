//! Only local mesh.list can consult the address books of saved, authenticated
//! servers. These are suggestions for the host editor, never routes or dial
//! targets. No credentials or suggested addresses go into advertisements.
use super::*;
use fugue_core::address::{parse, AddressKind};
use fugue_protocol::{Frame, FrameKind};
use std::collections::HashSet;
use tokio::time::{timeout, Instant};

#[derive(Default)]
pub(super) struct Directory {
    entries: BTreeMap<Uuid, Entry>,
    saved: HashSet<String>,
}
struct Entry {
    started: Instant,
    hosts: Vec<Hint>,
    task: tokio::task::JoinHandle<()>,
}
struct Hint {
    data: Value,
    // Only for older directories without server-side URL filtering.
    legacy_match: bool,
}

impl Drop for Entry {
    fn drop(&mut self) {
        self.task.abort();
    }
}

impl Directory {
    pub fn clear(&mut self) {
        self.entries.clear();
        self.saved.clear();
    }

    pub fn visible(&self, nodes: &[Value], table: &Table) -> Vec<Value> {
        let mut known: HashSet<&str> = self.saved.iter().map(String::as_str).collect();
        for node in nodes {
            known.extend(node["direct_address"].as_str());
            known.extend(node["address"].as_str());
        }
        // A route exposes the destination ID and path, but not its dial URL.
        // Match an old address book only against a unique direct child of the
        // peer that supplied it. This affects display only, never routing or auth.
        let mut children = HashMap::new();
        for (_, route) in table.routes() {
            if let [.., parent, _] = route.path.as_slice() {
                *children
                    .entry((*parent, route.name.as_str()))
                    .or_insert(0usize) += 1;
            }
        }
        let mut out = Vec::new();
        for (id, entry) in &self.entries {
            if !nodes.iter().any(|n| n["id"] == id.to_string()) {
                continue;
            }
            for hint in &entry.hosts {
                if hint.legacy_match
                    && hint.data["name"]
                        .as_str()
                        .is_some_and(|name| children.get(&(*id, name)) == Some(&1))
                {
                    continue;
                }
                let Some(address) = hint.data["address"].as_str() else {
                    continue;
                };
                if !table.points_back_to_us(*id, address) && known.insert(address) {
                    out.push(hint.data.clone());
                    if out.len() == route::MAX_NODES {
                        return out;
                    }
                }
            }
        }
        out
    }
}

impl Mesh {
    pub(crate) fn filter_routed(&self, reply: &mut Value) {
        let table = self.table.lock();
        reply["unrouted_only"] = json!(true);
        if let Some(hosts) = reply["hosts"].as_array_mut() {
            hosts.retain(|h| {
                !h["address"]
                    .as_str()
                    .and_then(|raw| link_url(raw).ok())
                    .is_some_and(|url| table.connected(&url))
            });
        }
    }

    pub(super) fn refresh_directory(self: &Arc<Self>) {
        let Some(state) = self.state.upgrade() else {
            return;
        };
        let cfg = self.config.lock();
        if !cfg.enabled || self.token().is_none() {
            return;
        }
        let hosts = state.remote_hosts().list();
        let table = self.table.lock();
        let mut directory = self.directory.lock();
        directory.saved = hosts.iter().map(|(h, _)| h.address.clone()).collect();
        // A relay identifies the destination by its full tunnel URL.
        if let Some(public) = state.feishu().relay_public_url() {
            if let Ok(addr) = parse(&public, None) {
                if addr.relay_tunnel_id.is_some() {
                    directory.saved.insert(addr.normalized);
                }
            }
        }
        let mut sources = BTreeMap::new();
        for (host, _) in hosts {
            let Some(token) = host.token.filter(|s| !s.is_empty()) else {
                continue;
            };
            // An incoming link has no outbound URL. It can still have a saved
            // target token at this server's own loopback gateway.
            if let Some((id, _)) = table.routes().find(|(id, _)| {
                host.address == format!("http://127.0.0.1:{}/t/{}", cfg.port, id.simple())
                    || table.address(*id).as_deref() == Some(&host.address)
            }) {
                sources.insert(id, token);
                if sources.len() >= MAX_LINKS {
                    break;
                }
            }
        }
        directory.entries.retain(|id, _| sources.contains_key(id));
        for (id, token) in sources {
            if directory
                .entries
                .get(&id)
                .is_some_and(|e| e.started.elapsed() < Duration::from_secs(20))
            {
                continue;
            }
            let started = Instant::now();
            let weak = Arc::downgrade(self);
            let task = tokio::spawn(async move {
                let Some(mesh) = weak.upgrade() else { return };
                let result = timeout(CONNECT, query(&mesh, id, &token)).await;
                let mut directory = mesh.directory.lock();
                if let Some(entry) = directory
                    .entries
                    .get_mut(&id)
                    .filter(|e| e.started == started)
                {
                    entry.hosts = result.ok().and_then(Result::ok).unwrap_or_default();
                }
            });
            let hosts = directory
                .entries
                .remove(&id)
                .map(|mut e| std::mem::take(&mut e.hosts))
                .unwrap_or_default();
            directory.entries.insert(
                id,
                Entry {
                    started,
                    hosts,
                    task,
                },
            );
        }
    }
}

async fn query(mesh: &Arc<Mesh>, id: Uuid, token: &str) -> Result<Vec<Hint>> {
    let _permit = mesh.connecting.clone().try_acquire_owned()?;
    let mut io = stream::connect(mesh, id, token).await?;
    let request =
        json!({"id":"directory","method":"remote_hosts.list","params":{"unrouted_only":true}});
    Frame::json(FrameKind::RpcRequest, 1, &request)?
        .write_to(&mut io)
        .await?;
    let frame = Frame::read_from(&mut io).await?.context("closed")?;
    ensure!(frame.kind == FrameKind::RpcResponse && frame.stream_id == 1);
    let reply: Value = serde_json::from_slice(&frame.payload)?;
    ensure!(reply["ok"] == true && reply["id"] == "directory");
    let hosts = reply["result"]["hosts"]
        .as_array()
        .context("invalid host list")?;
    Ok(suggestions(
        id,
        hosts,
        reply["result"]["unrouted_only"] == true,
    ))
}

fn suggestions(id: Uuid, hosts: &[Value], filtered: bool) -> Vec<Hint> {
    let mut names = HashMap::new();
    if !filtered {
        // Count before truncating or filtering: duplicate aliases are ambiguous.
        for name in hosts.iter().filter_map(|h| h["name"].as_str()) {
            *names.entry(name).or_insert(0usize) += 1;
        }
    }
    hosts
        .iter()
        .filter_map(|h| {
            let data = candidate(id, h)?;
            let legacy_match = !filtered
                && data["kind"] != "ssh"
                && h["has_token"] == true
                && h["name"]
                    .as_str()
                    .is_some_and(|name| names.get(name) == Some(&1));
            Some(Hint { data, legacy_match })
        })
        .take(MAX_LINKS)
        .collect()
}

fn candidate(source: Uuid, host: &Value) -> Option<Value> {
    let raw = host["address"].as_str()?;
    if raw.len() > 1024 || raw.contains(['?', '#', '\\']) || raw.chars().any(char::is_control) {
        return None;
    }
    let addr = parse(raw, None).ok()?;
    if addr.kind == AddressKind::UnixSocket || addr.extracted_token.is_some() {
        return None;
    }
    if addr.kind == AddressKind::Ssh {
        let target = raw.strip_prefix("ssh://")?;
        if target
            .split('@')
            .any(|s| s.is_empty() || s.starts_with('-'))
            || !target
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || "@.:-_[]".contains(c))
            || target
                .split_once('@')
                .is_some_and(|(user, _)| user.contains(':'))
        {
            return None;
        }
    } else if raw.contains('@') {
        return None;
    }
    let uri = addr.normalized.parse::<axum::http::Uri>().ok()?;
    let host_name = uri.host()?.trim_end_matches('.').trim_matches(['[', ']']);
    if host_name.eq_ignore_ascii_case("localhost")
        || host_name
            .parse::<std::net::IpAddr>()
            .is_ok_and(|ip| ip.is_loopback() || ip.is_unspecified())
    {
        return None;
    }
    let name = host["name"]
        .as_str()
        .filter(|s| valid_name(s))
        .unwrap_or(&addr.display_host);
    let kind = if addr.relay_tunnel_id.is_some() {
        "relay"
    } else {
        addr.kind.as_str()
    };
    Some(json!({"via":source,"name":name,"address":addr.normalized,"kind":kind}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn older_peer_omits_our_forwarded_endpoint_only_for_its_live_inbound_link() {
        let source = Uuid::new_v4();
        let link = Uuid::new_v4();
        let mut table = Table::default();
        let forwarded = "box.example:38001";
        table
            .add(
                link,
                source,
                None,
                Some(forwarded.parse().unwrap()),
                mpsc::channel(1).0,
            )
            .unwrap();
        let mut directory = Directory::default();
        let nodes = [json!({"id":source})];
        let hosts = [
            "http://BOX.example:38001",
            "http://box.example:38002",
            "http://box.example:38001/t/other-host",
            "ssh://box.example:38001",
        ]
        .iter()
        .map(|address| json!({"name":"Example","address":address}))
        .collect::<Vec<_>>();
        let hosts = suggestions(source, &hosts, false);
        directory.entries.insert(
            source,
            Entry {
                started: Instant::now(),
                hosts,
                task: tokio::spawn(async {}),
            },
        );
        let suggestions = directory.visible(&nodes, &table);
        assert_eq!(suggestions.len(), 3);
        assert_eq!(suggestions[0]["address"], "http://box.example:38002");
        assert_eq!(suggestions[1]["kind"], "relay");
        assert_eq!(suggestions[2]["kind"], "ssh");
        assert!(!table.points_back_to_us(Uuid::new_v4(), "http://box.example:38001"));
        table.remove(link);
        assert_eq!(directory.visible(&nodes, &table).len(), 4);
    }

    #[tokio::test]
    async fn routed_child_suppresses_only_an_unambiguous_legacy_suggestion() {
        let source = Uuid::new_v4();
        let link = Uuid::new_v4();
        let me = Uuid::new_v4();
        let mut table = Table::default();
        table
            .add(link, source, None, None, mpsc::channel(1).0)
            .unwrap();
        let route = |name: &str, path| route::Route {
            name: name.to_owned(),
            path,
        };
        let parent = route("Parent", vec![source]);
        let child = route("Child", vec![source, Uuid::new_v4()]);
        let nodes = [json!({"id":source})];
        let host = json!({"name":"Child","address":"https://relay.example/t/example-box","has_token":true});
        let hints = |hosts: &[Value], filtered: bool| {
            let mut dir = Directory::default();
            dir.entries.insert(
                source,
                Entry {
                    started: Instant::now(),
                    hosts: suggestions(source, hosts, filtered),
                    task: tokio::spawn(async {}),
                },
            );
            dir
        };
        let one = std::slice::from_ref(&host);
        let cached = hints(one, false);
        assert_eq!(cached.visible(&nodes, &table).len(), 1);
        table
            .replace(me, link, vec![parent.clone(), child.clone()])
            .unwrap();
        assert!(cached.visible(&nodes, &table).is_empty());
        assert_eq!(hints(one, true).visible(&nodes, &table).len(), 1);
        let other = json!({"name":"Child","address":"https://second.example","has_token":true});
        assert_eq!(
            hints(&[host.clone(), other], false)
                .visible(&nodes, &table)
                .len(),
            2
        );
        for address in ["ssh://box.example", "https://other.example"] {
            let no_token = json!({"name":"Child","address":address,"has_token":false});
            assert_eq!(hints(&[no_token], false).visible(&nodes, &table).len(), 1);
        }
        let sibling = route("Child", vec![source, Uuid::new_v4()]);
        table
            .replace(me, link, vec![parent.clone(), child, sibling])
            .unwrap();
        assert_eq!(cached.visible(&nodes, &table).len(), 1);
        let deeper = route("Child", vec![source, Uuid::new_v4(), Uuid::new_v4()]);
        table
            .replace(me, link, vec![parent.clone(), deeper])
            .unwrap();
        assert_eq!(cached.visible(&nodes, &table).len(), 1);
        table.replace(me, link, vec![parent]).unwrap();
        assert_eq!(cached.visible(&nodes, &table).len(), 1);
    }

    #[test]
    fn candidates_are_only_safe_editor_inputs() {
        let via = Uuid::new_v4();
        for url in [
            "http://127.0.0.1:80/t/aaaaaaaa",
            "http://localhost:100",
            "https://[::1]:8000",
            "/tmp/server.sock",
            "https://box.example?token=private",
            "https://user@box.example",
            "ssh://-oOption@box",
            "ssh://user:password@box",
        ] {
            assert!(candidate(via, &json!({"address":url})).is_none(), "{url}");
        }
        for (url, kind) in [
            ("https://relay.example/t/example-box", "relay"),
            ("ssh://user@box.example", "ssh"),
        ] {
            let item = candidate(via, &json!({"address":url, "token":"private"})).unwrap();
            assert_eq!(item["kind"], kind);
            assert!(item.get("token").is_none());
        }
    }
}
