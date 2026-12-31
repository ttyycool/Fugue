//! Host paths are opaque strings to the client. In particular, asking
//! Windows about the metadata of a remote path can consult the wrong disk.
use super::{natural, valid, Entry, FuguePreferences, MAX_ENTRIES, MAX_RECENT};
use crate::{model::SessionModel, remote::FugueClient};
use futures_util::{stream, StreamExt};
use serde_json::{json, Value};
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};
use uuid::Uuid;

#[derive(Clone)]
pub(in crate::workspace_view) struct Host {
    id: Uuid,
    pub(in crate::workspace_view) client: Arc<FugueClient>,
}

fn windows(path: &str) -> bool {
    path.starts_with(r"\\")
        || matches!(
            path.as_bytes(),
            [b'a'..=b'z' | b'A'..=b'Z', b':', b'\\' | b'/', ..]
        )
}

fn absolute(path: &str) -> bool {
    valid(path) && (path.starts_with('/') || windows(path))
}

fn directory(path: &str) -> String {
    let mut s = path.to_owned();
    if !s.ends_with('/') && !(windows(path) && s.ends_with('\\')) {
        s.push(if windows(path) { '\\' } else { '/' });
    }
    s
}

// Split only the final component into a prefix. Delegate dot components,
// home expansion and symlink spelling to the destination server.
fn split(base: &str, query: &str) -> (String, String) {
    let win = windows(base) || windows(query);
    let q = if win {
        query.replace('\\', "/")
    } else {
        query.to_string()
    };
    let (root, leaf) = q.split_at(q.rfind('/').map_or(0, |i| i + 1));
    let path = if root.starts_with("~/") || absolute(root) {
        root.to_string()
    } else if root.is_empty() {
        base.to_string()
    } else {
        format!("{}{root}", directory(base))
    };
    (
        if win { path.replace('/', "\\") } else { path },
        leaf.to_owned(),
    )
}

fn leaf(path: &str) -> &str {
    let tail = if windows(path) {
        path.rsplit(['/', '\\']).next()
    } else {
        path.rsplit('/').next()
    };
    tail.filter(|s| !s.is_empty()).unwrap_or(path)
}

fn children(list: &Value, folders_only: bool) -> Option<Vec<(String, bool)>> {
    let root = list["path"].as_str().filter(|s| absolute(s))?;
    let dirs = list["dirs"].as_array()?;
    let files = list["files"].as_array().filter(|_| !folders_only);
    let mut rows: Vec<_> = dirs
        .iter()
        .map(|v| (v, true))
        .chain(files.into_iter().flatten().map(|v| (v, false)))
        .filter_map(|(name, folder)| {
            let name = name.as_str()?;
            (valid(name)
                && !matches!(name, "." | "..")
                && !name.contains('/')
                && !(windows(root) && name.contains(['\\', ':'])))
            .then(|| (name.to_lowercase(), name, folder))
        })
        .collect();
    rows.sort_unstable_by(|a, b| natural(&a.0, &b.0).then_with(|| a.1.cmp(b.1)));
    let root = directory(root);
    Some(
        rows.into_iter()
            .map(|(_, name, folder)| (format!("{root}{name}"), folder))
            .collect(),
    )
}

impl Host {
    pub(in crate::workspace_view) fn for_session(session: &SessionModel) -> Option<Self> {
        session.server_session_id.as_ref()?;
        Self::connected(session.remote_host_id?, session.client.as_ref()?)
    }
    pub(in crate::workspace_view) fn connected(
        id: Uuid,
        client: &Arc<FugueClient>,
    ) -> Option<Self> {
        (client.host_id == Some(id) && client.is_connected() && client.supports_host_folders())
            .then(|| Self {
                id,
                client: client.clone(),
            })
    }

    pub(in crate::workspace_view) fn matches(&self, session: &SessionModel) -> bool {
        Self::for_session(session).is_some_and(|now| Arc::ptr_eq(&self.client, &now.client))
    }

    pub(in crate::workspace_view) fn seed(&self, base: &str, abbreviated: bool) -> String {
        if !absolute(base) {
            return "~/".into();
        }
        let full = directory(base);
        if !abbreviated {
            return full;
        }
        let shown = self.client.homes.display(base);
        if !shown.starts_with('~') {
            return full;
        }
        format!("{}{}", shown, if windows(base) { '\\' } else { '/' })
    }

    fn history_file(&self) -> PathBuf {
        FuguePreferences::config_path().with_file_name(format!("recent-paths-{}.json", self.id))
    }

    fn recent(&self) -> Vec<String> {
        let mut history = std::fs::read(self.history_file())
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Vec<String>>(&bytes).ok())
            .unwrap_or_default();
        history.retain(|p| absolute(p));
        history.truncate(MAX_RECENT);
        history
    }

    pub(in crate::workspace_view) fn remember(&self, path: &Path, add: bool) {
        let Some(path) = path.to_str().filter(|s| absolute(s)) else {
            return;
        };
        let mut history = self.recent();
        history.retain(|old| old != path && !(windows(path) && old.eq_ignore_ascii_case(path)));
        if add {
            history.insert(0, path.to_owned());
        }
        history.truncate(MAX_RECENT);
        let file = self.history_file();
        if let Some(parent) = file.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        if let Ok(bytes) = serde_json::to_vec(&history) {
            let _ = std::fs::write(file, bytes);
        }
    }

    // Called on a background executor only. Do not use the local catalog on
    // errors or from a disconnected session, even for a Windows drive path.
    pub(in crate::workspace_view) fn scan(
        &self,
        base: &str,
        query: &str,
        folders_only: bool,
        recent: bool,
        cancelled: impl Fn() -> bool,
    ) -> Option<Vec<Entry>> {
        if query.chars().any(char::is_control) || cancelled() {
            return Some(Vec::new());
        }
        let mut result = Vec::new();
        let mut seen = std::collections::HashSet::new();
        let mut add = |path: String, folder: bool, history: bool| {
            let key = if windows(&path) {
                path.to_lowercase()
            } else {
                path.clone()
            };
            if !absolute(&path) || result.len() >= MAX_ENTRIES || !seen.insert(key) {
                return;
            }
            let name = if history {
                self.client.homes.display(&path)
            } else {
                leaf(&path).to_owned()
            };
            // The field and inline suffix retain a typed home alias. Keep
            // the absolute host path separately for quoting and window.new.
            let shorten = !history && !absolute(query);
            result.push(Entry {
                input: if folder {
                    self.seed(&path, shorten)
                } else if shorten {
                    self.client.homes.display(&path)
                } else {
                    path.clone()
                },
                path: path.into(),
                name,
                directory: folder,
                recent: history,
            });
        };
        if query == "~" {
            let info = self
                .client
                .call_rpc("fs.dir_info", json!({"path":"~"}))
                .ok()?;
            if info["is_dir"] == true {
                add(info["path"].as_str()?.to_owned(), true, false);
            }
            return Some(result);
        }
        let (path, prefix) = split(if absolute(base) { base } else { "~" }, query);
        let list = self
            .client
            .call_rpc(
                "fs.list_dirs",
                json!({
                    "path": path, "prefix": prefix, "limit": MAX_ENTRIES, "files": !folders_only
                }),
            )
            .ok()?;
        if cancelled() {
            return Some(Vec::new());
        }
        if recent && !folders_only && query.is_empty() {
            // Bounded concurrent checks retain history order without twenty
            // serialized network round trips or displaying removed entries.
            let rows = crate::remote::runtime().block_on(
                stream::iter(self.recent())
                    .map(|path| async {
                        if cancelled() {
                            return None;
                        }
                        let info = self
                            .client
                            .call_rpc_async("fs.dir_info", json!({"path":path}))
                            .await
                            .ok()?;
                        (info["exists"] == true).then(|| (path, info["is_dir"] == true))
                    })
                    .buffered(5)
                    .collect::<Vec<_>>(),
            );
            for (path, folder) in rows.into_iter().flatten() {
                add(path, folder, true);
            }
        } else if !query.is_empty() && prefix.is_empty() {
            add(list["path"].as_str()?.to_owned(), true, false);
        }
        for (path, folder) in children(&list, folders_only)? {
            add(path, folder, false);
        }
        Some(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolve_relative_to_pane_on_target_not_clients_home() {
        for (base, query, dir, prefix) in [
            ("/srv/a", "../beta/wo", "/srv/a/../beta/", "wo"),
            ("/srv/a", "~/src/a", "~/src/", "a"),
            ("/srv/a", "/opt/", "/opt/", ""),
            (r"D:\project", r"..\Docs\Re", r"D:\project\..\Docs\", "Re"),
            (r"C:\here", "D:/other/", "D:\\other\\", ""),
            (r"C:\here", r"~\data\雪", r"~\data\", "雪"),
        ] {
            assert_eq!(split(base, query), (dir.into(), prefix.into()));
        }
    }

    #[test]
    fn files_and_directories_merge_naturally_and_respect_host_separator() {
        let list = json!({"path":"/opt", "dirs":["work10","..","bad/name","work1"],"files":["work2","x\n"]});
        assert_eq!(
            children(&list, false).unwrap(),
            [
                ("/opt/work1".into(), true),
                ("/opt/work2".into(), false),
                ("/opt/work10".into(), true)
            ]
        );
        let win = json!({"path":r"C:\","dirs":["bad\\file","工作 区"]});
        assert_eq!(
            children(&win, false).unwrap(),
            [(r"C:\工作 区".into(), true)]
        );
        assert_eq!(children(&list, true).unwrap().len(), 2);
        assert!(children(&json!({"path":"relative","dirs":[]}), true).is_none());
        assert_eq!(directory("/"), "/");
        assert_eq!(directory("C:\\"), "C:\\");
    }
}
