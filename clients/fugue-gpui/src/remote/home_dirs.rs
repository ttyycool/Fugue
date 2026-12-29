//! Display paths use the home directories of the PTY's host. No filesystem
//! lookups on a remote path, including when the pane is mirrored or detached.
use serde_json::Value;
use std::sync::{Arc, Mutex};

#[derive(Clone, Default)]
pub(crate) struct HomeDirs(Arc<Mutex<Vec<String>>>);

fn windows_drive(path: &str) -> bool {
    let b = path.as_bytes();
    b.len() >= 2 && b[0].is_ascii_alphabetic() && b[1] == b':'
}

fn normalized(path: &str) -> String {
    path.trim_end_matches(['/', '\\']).replace('\\', "/")
}

impl HomeDirs {
    pub(crate) fn local() -> Self {
        let dirs = Self::default();
        if let Some(home) = dirs::home_dir() {
            dirs.replace([home.to_string_lossy().as_ref()]);
        }
        dirs
    }

    fn replace<'a>(&self, paths: impl IntoIterator<Item = &'a str>) {
        let mut homes: Vec<_> = paths
            .into_iter()
            .map(normalized)
            .filter(|p| !p.is_empty() && !(p.len() == 2 && windows_drive(p)))
            .collect();
        homes.sort_by_key(|p| std::cmp::Reverse(p.len()));
        homes.dedup();
        // Older server.info replies can omit the fields entirely.
        if !homes.is_empty() {
            *self.0.lock().unwrap() = homes;
        }
    }

    pub(super) fn record(&self, info: &Value) {
        self.replace(
            ["home_dir", "canonical_home_dir"]
                .into_iter()
                .filter_map(|field| info[field].as_str()),
        );
    }

    pub(crate) fn display(&self, path: &str) -> String {
        let homes = self.0.lock().unwrap();
        if homes.is_empty() || path.is_empty() {
            return path.to_owned();
        }
        let value = normalized(path);
        for home in homes.iter() {
            // Require a complete directory component, including on Windows
            // where the original drive case and separator can change.
            let Some(prefix) = value.get(..home.len()) else {
                continue;
            };
            if prefix != home && !(windows_drive(home) && prefix.eq_ignore_ascii_case(home)) {
                continue;
            }
            let suffix = &value[home.len()..];
            if suffix.is_empty() {
                return "~".into();
            }
            if suffix.starts_with('/') {
                return if path.contains('\\') && !path.contains('/') {
                    format!("~{}", suffix.replace('/', "\\"))
                } else {
                    format!("~{suffix}")
                };
            }
        }
        path.to_owned()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn windows_home_requires_a_component_boundary_and_preserves_separator() {
        let homes = HomeDirs::default();
        homes.record(&json!({"home_dir": "C:\\Users\\Dev\\"}));
        assert_eq!(homes.display(r"c:\USERS\Dev"), "~");
        assert_eq!(homes.display(r"C:\Users\Dev\工作\代码"), r"~\工作\代码");
        assert_eq!(homes.display("c:/Users/dev/repo/"), "~/repo");
        assert_eq!(homes.display(r"C:\Users\Developer"), r"C:\Users\Developer");
        assert_eq!(homes.display(r"D:\Users\Dev"), r"D:\Users\Dev");
    }

    #[test]
    fn hosts_and_mirrors_use_the_longest_server_home_without_local_fallback() {
        let first = HomeDirs::default();
        let mirror = first.clone();
        let other = HomeDirs::default();
        let path = "/srv/dev/real/src";
        assert_eq!(first.display(path), path);
        first.record(&json!({"home_dir":"/srv/dev","canonical_home_dir":"/srv/dev/real"}));
        first.record(&json!({"home_dir":null}));
        assert_eq!(mirror.display(path), "~/src");
        assert_eq!(first.display("/srv/dev/bin"), "~/bin");
        assert_eq!(first.display("/srv/Dev/bin"), "/srv/Dev/bin");
        assert_eq!(other.display(path), path);
        other.record(&json!({"home_dir":"/","canonical_home_dir":"D:/"}));
        assert_eq!(other.display(path), path);
        assert_eq!(other.display("D:/Work"), "D:/Work");
    }
}
