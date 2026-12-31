//! Read the workspace of the selected terminal. A disconnected host must
//! never turn into a local filesystem lookup with a remote working directory.
use super::{Backend, TerminalPane};
use anyhow::{anyhow, ensure, Result};
use serde_json::{json, Value};
use std::{
    io::Read,
    path::Path,
    process::{Command, Stdio},
};

#[derive(Clone, Debug)]
pub(crate) enum Query {
    Changes,
    Files(String),
    Preview(String),
}
impl TerminalPane {
    /// Only local terminals and the local pipe can have files opened by Windows.
    /// The displayed host label and path syntax cannot establish locality.
    /// The saved host whose terminal this is; none for this machine's.
    pub(crate) fn host_id(&self) -> Option<uuid::Uuid> {
        match self.backend.lock().ok()?.as_ref()? {
            Backend::Server { client, .. } => client.host_id,
            Backend::Local { .. } => None,
        }
    }

    pub(crate) fn preview_is_local(&self) -> Result<bool> {
        let backend = self.backend.lock().map_err(|_| anyhow!("No terminal"))?;
        match backend.as_ref() {
            Some(Backend::Server { client, .. }) => {
                ensure!(client.is_connected(), "Disconnected");
                Ok(client.host_id.is_none())
            }
            Some(Backend::Local { .. }) => Ok(true),
            None => Err(anyhow!("No terminal")),
        }
    }

    pub(crate) fn inspect_workspace(&self, query: Query, cwd: &str) -> Result<Value> {
        let server = match self
            .backend
            .lock()
            .map_err(|_| anyhow!("No terminal"))?
            .as_ref()
        {
            Some(Backend::Server {
                client, block_id, ..
            }) => Some((client.clone(), block_id.clone())),
            Some(Backend::Local { .. }) => None,
            None => return Err(anyhow!("No terminal")),
        };
        if let Some((client, id)) = server {
            ensure!(client.is_connected(), "Disconnected");
            let (method, rel) = match query {
                Query::Changes => ("block.git_status", String::new()),
                Query::Files(rel) => ("block.list_files", rel),
                Query::Preview(rel) => ("block.read_file", rel),
            };
            let mut params = json!({"block_id":id,"rel_path":rel});
            if method == "block.git_status" {
                params["include_staged"] = json!(true);
            }
            return client.call_rpc(method, params);
        }
        inspect_local(cwd, query)
    }
}

fn local_root(cwd: &str) -> Result<std::path::PathBuf> {
    let root = if cwd == "~" {
        dirs::home_dir().ok_or_else(|| anyhow!("No home"))?
    } else {
        cwd.into()
    };
    ensure!(root.is_absolute(), "No working directory");
    Ok(root)
}
pub(crate) fn local_workspace_path(cwd: &str, rel: &str) -> Result<std::path::PathBuf> {
    resolve(&local_root(cwd)?.canonicalize()?, rel)
}
pub(crate) fn inspect_local(cwd: &str, query: Query) -> Result<Value> {
    local(&local_root(cwd)?, query)
}

fn resolve(root: &Path, rel: &str) -> Result<std::path::PathBuf> {
    let path = root.join(rel).canonicalize()?;
    ensure!(path.starts_with(root), "Outside workspace");
    Ok(path)
}

fn local(cwd: &Path, query: Query) -> Result<Value> {
    let root = cwd.canonicalize()?;
    match query {
        Query::Files(rel) => {
            let mut entries = Vec::new();
            for item in std::fs::read_dir(resolve(&root, &rel)?)?.flatten() {
                let name = item.file_name().to_string_lossy().to_string();
                if matches!(
                    name.as_str(),
                    ".git" | "node_modules" | "target" | ".build" | ".DS_Store"
                ) {
                    continue;
                }
                let Ok(meta) = item.metadata() else { continue };
                let path = item.path();
                let path = path
                    .strip_prefix(&root)?
                    .to_string_lossy()
                    .replace('\\', "/");
                entries.push((
                    !meta.is_dir(),
                    name.to_lowercase(),
                    json!({"name":name,"rel_path":path,"is_dir":meta.is_dir(),"size":meta.len()}),
                ));
            }
            entries.sort_by(|a, b| a.0.cmp(&b.0).then(a.1.cmp(&b.1)));
            Ok(
                json!({"root":cwd,"rel_path":rel,"entries":entries.into_iter().take(200).map(|e|e.2).collect::<Vec<_>>()}),
            )
        }
        Query::Preview(rel) => local_text(&resolve(&root, &rel)?, &rel),
        Query::Changes => local_changes(cwd),
    }
}

pub(crate) fn local_text(path: &Path, rel: &str) -> Result<Value> {
    const LIMIT: usize = 1024 * 1024;
    let file = std::fs::File::open(path)?;
    let meta = file.metadata()?;
    ensure!(meta.is_file(), "Not a file");
    let mut bytes = Vec::new();
    file.take((LIMIT + 1) as u64).read_to_end(&mut bytes)?;
    let truncated = bytes.len() > LIMIT;
    if truncated {
        bytes.truncate(LIMIT);
        if let Some(end) = bytes.iter().rposition(|b| *b == b'\n') {
            bytes.truncate(end);
        }
    }
    Ok(
        json!({"rel_path":rel,"content":String::from_utf8_lossy(&bytes),"truncated":truncated,"size":meta.len()}),
    )
}

fn local_changes(cwd: &Path) -> Result<Value> {
    let git = |args: &[&str], limit: u64| -> Result<Vec<u8>> {
        let mut cmd = Command::new("git");
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(0x08000000);
        }
        let mut child = cmd
            .args(["--no-optional-locks", "-c", "core.quotepath=false", "-C"])
            .arg(cwd)
            .args(args)
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .stdout(Stdio::piped())
            .spawn()?;
        let mut bytes = vec![];
        let result = child
            .stdout
            .take()
            .unwrap()
            .take(limit + 1)
            .read_to_end(&mut bytes);
        let status = child.wait()?;
        result?;
        ensure!(
            status.success() || bytes.len() as u64 > limit,
            "Not a repository"
        );
        Ok(bytes)
    };
    let Ok(raw) = git(&["status", "--porcelain=v1", "-b", "-z"], 512 * 1024) else {
        return Ok(json!({"is_repo":false}));
    };
    let status = String::from_utf8_lossy(&raw);
    let mut lines = status.split('\0');
    let branch = lines
        .next()
        .unwrap_or("")
        .trim_start_matches("## ")
        .trim_start_matches("No commits yet on ")
        .split("...")
        .next()
        .unwrap_or("");
    let mut files = vec![];
    let mut tracked = false;
    while let Some(line) = lines.next() {
        let Some((code, path)) = line.get(..2).zip(line.get(3..)) else {
            continue;
        };
        tracked |= code != "??";
        files.push(json!({"status":code.trim(),"path":path}));
        if code.contains(['R', 'C']) {
            lines.next();
        }
        if files.len() == 80 {
            break;
        }
    }
    let mut diff = String::new();
    if tracked {
        let mut bytes = git(
            &[
                "diff",
                "--no-ext-diff",
                "--no-textconv",
                "--no-color",
                "HEAD",
                "--",
            ],
            49152,
        )
        .ok()
        .filter(|v| !v.is_empty())
        .map(Ok)
        .unwrap_or_else(|| {
            git(
                &["diff", "--no-ext-diff", "--no-textconv", "--no-color", "--"],
                49152,
            )
        })?;
        let truncated = bytes.len() > 49152;
        bytes.truncate(49152);
        diff = String::from_utf8_lossy(&bytes).to_string();
        if truncated {
            diff.push_str("\n… (diff truncated)");
        }
    }
    Ok(json!({"is_repo":true,"branch":branch,"files":files,"diff":diff}))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn local_status_keeps_unborn_edits_and_staged_changes() {
        let root = tempfile::tempdir().unwrap();
        let git = |args: &[&str]| {
            let mut cmd = Command::new("git");
            #[cfg(windows)]
            {
                use std::os::windows::process::CommandExt;
                cmd.creation_flags(0x08000000);
            }
            let result = cmd.args(args).current_dir(root.path()).output().unwrap();
            assert!(
                result.status.success(),
                "{}",
                String::from_utf8_lossy(&result.stderr)
            );
        };
        git(&["init", "-q", "-b", "dense"]);
        let file = root.path().join("note.txt");
        std::fs::write(&file, "one\n").unwrap();
        git(&["add", "--", "note.txt"]);
        std::fs::write(&file, "two\n").unwrap();
        assert!(local_changes(root.path()).unwrap()["diff"]
            .as_str()
            .unwrap()
            .contains("+two"));
        git(&[
            "-c",
            "user.name=Fugue",
            "-c",
            "user.email=test@example.invalid",
            "-c",
            "core.hooksPath=disabled",
            "commit",
            "--no-gpg-sign",
            "-qm",
            "base",
        ]);
        git(&["add", "--", "note.txt"]);
        let changes = local_changes(root.path()).unwrap();
        assert_eq!(changes["branch"], "dense");
        assert!(changes["diff"].as_str().unwrap().contains("-one"));
    }
    #[test]
    fn local_files_stay_inside_root_and_bound_previews() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("workspace");
        std::fs::create_dir_all(root.join("src")).unwrap();
        std::fs::create_dir_all(root.join(".git")).unwrap();
        std::fs::write(root.join("中文.md"), vec![b'a'; 1024 * 1024 + 10]).unwrap();
        std::fs::write(dir.path().join("outside"), "not part of project").unwrap();
        let cwd = root.to_str().unwrap();
        assert!(inspect_local("relative", Query::Files(String::new())).is_err());
        assert!(local_workspace_path(cwd, "../outside").is_err());
        assert_eq!(
            local_workspace_path(cwd, "中文.md").unwrap(),
            root.join("中文.md").canonicalize().unwrap()
        );
        let listing = inspect_local(cwd, Query::Files(String::new())).unwrap();
        assert_eq!(listing["entries"].as_array().unwrap().len(), 2);
        assert_eq!(listing["entries"][0]["name"], "src");
        assert!(local(&root, Query::Preview("../outside".into())).is_err());
        let file = local(&root, Query::Preview("中文.md".into())).unwrap();
        assert_eq!(file["truncated"], true);
        assert_eq!(file["content"].as_str().unwrap().len(), 1024 * 1024);
        std::fs::write(
            root.join("完整.txt"),
            format!("完整行\n{}", "a".repeat(1024 * 1024)),
        )
        .unwrap();
        let file = local(&root, Query::Preview("完整.txt".into())).unwrap();
        assert_eq!(file["content"], "完整行");
        assert!(file["size"].as_u64().unwrap() > 1024 * 1024);
    }
}
