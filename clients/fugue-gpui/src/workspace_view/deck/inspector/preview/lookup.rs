//! Resolve a user-clicked Deck link on the file worker. Tree and diff
//! selections always use exact workspace paths, even after a rename.
use super::*;
use crate::terminal::workspace::local_workspace_path;
use crate::workspace_view::deck::composer;
use anyhow::{ensure, Result};

#[derive(Default)]
pub(in crate::workspace_view::deck::inspector) struct Lookup {
    changed: Vec<String>,
    cached: Option<Arc<Vec<String>>>,
}

impl Lookup {
    pub(in crate::workspace_view::deck::inspector) fn capture(v: &Agents) -> Self {
        Self {
            changed: v.inspector.changed_paths(),
            cached: v.composer.cached_paths(v.inspector.workspace_root()),
        }
    }

    fn find(&self, cwd: &str, relative: &str) -> Option<(PathBuf, String)> {
        let entries = self
            .cached
            .clone()
            .unwrap_or_else(|| Arc::new(composer::index(cwd)));
        let suffix = format!("/{relative}");
        let mut candidates = entries
            .iter()
            .filter(|p| !p.ends_with('/') && (p.as_str() == relative || p.ends_with(&suffix)))
            .take(50)
            .collect::<Vec<_>>();
        // As in DeckStore.workspaceMatch, prefer the first changed file.
        // Otherwise use the shortest path, preserving index order on ties.
        candidates.sort_by_key(|p| {
            if self.changed.contains(p) {
                0
            } else {
                p.chars().count()
            }
        });
        candidates.into_iter().find_map(|p| {
            let path = local_workspace_path(cwd, p).ok()?;
            path.is_file().then(|| (path, p.clone()))
        })
    }
}

fn absolute(cwd: &str, path: &str) -> Result<(PathBuf, String)> {
    let input = if let Some(tail) = path.strip_prefix("~/") {
        dirs::home_dir()
            .ok_or_else(|| anyhow::anyhow!("No home directory"))?
            .join(tail)
    } else {
        PathBuf::from(path)
    };
    ensure!(
        input.is_absolute() && !path.starts_with("//"),
        "Not a local absolute path"
    );
    let full = input.canonicalize()?;
    // Use a workspace-relative path for citations and subsequent Markdown links.
    let relative = local_workspace_path(cwd, ".").ok().and_then(|root| {
        full.strip_prefix(root)
            .ok()
            .filter(|p| !p.as_os_str().is_empty())
            .map(Path::to_path_buf)
    });
    let display = relative
        .as_deref()
        .unwrap_or(&input)
        .to_string_lossy()
        .replace('\\', "/");
    Ok((full, display))
}

pub(super) fn local(cwd: &str, path: &str, link: Option<&Lookup>) -> Result<(PathBuf, String)> {
    if link.is_some() && markdown::rooted(path) {
        return absolute(cwd, path);
    }
    match local_workspace_path(cwd, path) {
        Ok(full) => Ok((full, path.to_owned())),
        Err(error) => {
            if error
                .downcast_ref::<std::io::Error>()
                .is_some_and(|e| e.kind() == std::io::ErrorKind::NotFound)
            {
                if let Some(matched) = link.and_then(|l| l.find(cwd, path)) {
                    return Ok(matched);
                }
            }
            Err(error)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn exact_file_then_changed_suffix_then_shortest_existing_path() {
        let dir = tempfile::tempdir().unwrap();
        let cwd = dir.path().to_str().unwrap();
        let entries = [
            "badname.rs",
            "old/name.rs",
            "a/name.rs",
            "lib/inner/name.rs",
            "src/name.rs/",
        ]
        .map(String::from)
        .to_vec();
        for p in [&entries[0], &entries[2], &entries[3]] {
            let full = dir.path().join(p);
            std::fs::create_dir_all(full.parent().unwrap()).unwrap();
            std::fs::write(full, "").unwrap();
        }
        let mut lookup = Lookup {
            changed: vec![entries[1].clone(), entries[3].clone()],
            cached: Some(Arc::new(entries)),
        };
        assert!(local(cwd, "name.rs", None).is_err());
        assert_eq!(
            local(cwd, "name.rs", Some(&lookup)).unwrap().1,
            "lib/inner/name.rs"
        );
        lookup.changed.clear();
        assert_eq!(local(cwd, "name.rs", Some(&lookup)).unwrap().1, "a/name.rs");
        assert_eq!(
            local(cwd, "inner/name.rs", Some(&lookup)).unwrap().1,
            "lib/inner/name.rs"
        );
        std::fs::write(dir.path().join("name.rs"), "").unwrap();
        assert_eq!(local(cwd, "name.rs", Some(&lookup)).unwrap().1, "name.rs");
    }
    #[test]
    fn absolute_link_uses_workspace_spelling_only_inside_root() {
        let dir = tempfile::tempdir().unwrap();
        let project = dir.path().join("project");
        std::fs::create_dir(&project).unwrap();
        let cwd = project.to_str().unwrap();
        let lookup = Lookup::default();
        for base in [project.as_path(), dir.path()] {
            let full = base.join("文 件.rs");
            std::fs::write(&full, "").unwrap();
            let input = full.to_string_lossy().replace('\\', "/");
            let (path, display) = local(cwd, &input, Some(&lookup)).unwrap();
            assert_eq!(path, full.canonicalize().unwrap());
            if base == project {
                assert_eq!(display, "文 件.rs")
            } else {
                assert_eq!(display, input);
                assert!(local(cwd, &input, None).is_err());
            }
        }
    }
}
