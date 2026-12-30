//! Read a file through the terminal's original server connection. A disconnect
//! or a failed request must never fall through to the local filesystem.
use super::{Backend, FugueClient, TerminalPane};
use anyhow::{ensure, Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use std::{
    io::Write,
    path::{Path, PathBuf},
    sync::Arc,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum DownloadError {
    Disconnected,
    OldServer,
    Read,
    Save,
}

#[derive(Clone)]
pub(crate) struct RemoteFile {
    client: Arc<FugueClient>,
    block: String,
}

impl TerminalPane {
    pub(crate) fn remote_files(&self) -> Option<RemoteFile> {
        let backend = self.backend.lock().ok()?;
        let Backend::Server {
            client, block_id, ..
        } = backend.as_ref()?
        else {
            return None;
        };
        client.host_id?;
        Some(RemoteFile {
            client: client.clone(),
            block: block_id.clone(),
        })
    }
}

#[derive(serde::Deserialize)]
struct Chunk {
    path: String,
    size: u64,
    offset: u64,
    data: String,
    eof: bool,
}

const PART: u64 = 512 * 1024;

impl RemoteFile {
    pub(crate) fn supports_bytes(&self) -> Result<bool> {
        ensure!(self.client.is_connected(), "Disconnected");
        Ok(crate::remote::runtime()
            .block_on(self.client.settings_features())?
            .iter()
            .any(|s| s == "file_bytes.v1"))
    }

    fn transfer(
        &self,
        path: &str,
        out: &mut impl Write,
        limit: Option<u64>,
        progress: impl FnMut(u64, u64),
    ) -> Result<u64> {
        stream(path, out, limit, progress, |path, offset| {
            self.chunk(path, offset, PART)
        })
    }

    fn chunk(&self, path: &str, offset: u64, length: u64) -> Result<Chunk> {
        ensure!(self.client.is_connected(), "Disconnected");
        let value = self.client.call_rpc(
            "block.read_bytes",
            serde_json::json!({
                "block_id": self.block, "path": path, "offset": offset, "length": length,
            }),
        )?;
        Ok(serde_json::from_value(value)?)
    }

    #[cfg(windows)]
    pub(crate) fn resolve_page(&self, path: &str) -> Result<String> {
        let first = self.chunk(path, 0, 1)?;
        ensure!(first.offset == 0 && !first.path.is_empty(), "Missing page");
        Ok(first.path.replace('\\', "/"))
    }

    // A page may name a sibling through a symlink. Only release bytes when
    // the canonical path returned by the server is inside the selected root.
    #[cfg(windows)]
    pub(crate) fn page_resource(
        &self,
        path: &str,
        root: &str,
        alive: &std::sync::Weak<()>,
    ) -> Result<Vec<u8>> {
        const LIMIT: u64 = 64 * 1024 * 1024;
        let mut bytes = Vec::new();
        stream(
            path,
            &mut bytes,
            Some(LIMIT),
            |_, _| {},
            |name, offset| {
                ensure!(alive.upgrade().is_some(), "Closed page");
                let chunk = self.chunk(name, offset, PART)?;
                ensure!(chunk.size <= LIMIT, "Resource too large");
                ensure!(
                    chunk.path.replace('\\', "/").starts_with(root),
                    "Outside page root"
                );
                Ok(chunk)
            },
        )?;
        Ok(bytes)
    }

    pub(crate) fn preview(&self, path: &str, image: bool) -> Result<(Vec<u8>, u64)> {
        let mut data = Vec::new();
        let limit = if image { 64 * 1024 * 1024 } else { 1024 * 1024 };
        let size = self.transfer(path, &mut data, Some(limit), |_, _| {})?;
        ensure!(!image || size <= limit, "Image too large");
        Ok((data, size))
    }

    pub(crate) fn download(
        &self,
        path: &str,
        folder: &Path,
        progress: impl FnMut(u64, u64),
    ) -> std::result::Result<PathBuf, DownloadError> {
        match self.supports_bytes() {
            Ok(true) => (),
            Ok(false) => return Err(DownloadError::OldServer),
            Err(_) => return Err(DownloadError::Disconnected),
        }
        let mut failure = DownloadError::Save;
        save(path, folder, |out| {
            if let Err(err) = self.transfer(path, out, None, progress) {
                failure = if !self.client.is_connected() {
                    DownloadError::Disconnected
                } else if err.is::<std::io::Error>() {
                    DownloadError::Save
                } else {
                    DownloadError::Read
                };
                return Err(err);
            }
            Ok(())
        })
        .map_err(|_| failure)
    }
}

// Resolve a relative name exactly once. Shell cwd can change mid-download.
fn stream(
    path: &str,
    out: &mut impl Write,
    limit: Option<u64>,
    mut progress: impl FnMut(u64, u64),
    mut read: impl FnMut(&str, u64) -> Result<Chunk>,
) -> Result<u64> {
    let mut part = read(path, 0)?;
    let total = part.size;
    let resolved = part.path.clone();
    ensure!(!resolved.is_empty(), "Missing remote path");
    let mut done = 0;
    loop {
        ensure!(
            part.path == resolved && part.size == total && part.offset == done,
            "Remote file changed"
        );
        let bytes = STANDARD.decode(part.data)?;
        ensure!(
            bytes.len() as u64 <= PART && (!bytes.is_empty() || done == total),
            "Invalid file chunk"
        );
        done = done
            .checked_add(bytes.len() as u64)
            .context("File size overflow")?;
        ensure!(
            done <= total && part.eof == (done == total),
            "Incomplete remote file"
        );
        out.write_all(&bytes)?;
        progress(done, total);
        if part.eof || limit.is_some_and(|max| total > max) {
            return Ok(total);
        }
        part = read(&resolved, done)?;
    }
}

/// Keep a decoded image's original bytes in an isolated directory only
/// for the lifetime of this preview. Reuse the download name validation.
pub(crate) fn cache_image(path: &str, data: &[u8]) -> Result<(tempfile::TempDir, PathBuf)> {
    let dir = tempfile::Builder::new().prefix("Fugue-image-").tempdir()?;
    let local = save(path, dir.path(), |out| Ok(out.write_all(data)?))?;
    Ok((dir, local))
}

fn save(
    path: &str,
    folder: &Path,
    write: impl FnOnce(&mut std::fs::File) -> Result<()>,
) -> Result<PathBuf> {
    // Only use the final component of the user-selected path, never a name
    // or directory returned by the server. Exclude Windows device names.
    let name = path.rsplit(['/', '\\']).next().unwrap_or_default();
    let base = name
        .split('.')
        .next()
        .unwrap()
        .trim_end()
        .to_ascii_uppercase();
    let device = matches!(
        base.as_str(),
        "CON" | "AUX" | "PRN" | "NUL" | "CONIN$" | "CONOUT$"
    ) || (base.starts_with("COM") || base.starts_with("LPT"))
        && base[3..].chars().count() == 1
        && base[3..].chars().all(|c| c.is_numeric());
    ensure!(
        !name.is_empty()
            && !name.ends_with(['.', ' '])
            && !device
            && !name.contains([':', '<', '>', '"', '|', '?', '*'])
            && !name.chars().any(char::is_control),
        "Invalid download name"
    );
    std::fs::create_dir_all(folder)?;
    let mut tmp = tempfile::Builder::new()
        .prefix("Fugue-")
        .suffix(".download")
        .tempfile_in(folder)?;
    write(tmp.as_file_mut())?;
    tmp.as_file_mut().flush()?;
    let file = Path::new(name);
    let stem = file
        .file_stem()
        .and_then(|s| s.to_str())
        .context("Invalid file name")?;
    let ext = &name[stem.len()..];
    for n in 1..=10000 {
        let next = if n == 1 {
            name.to_owned()
        } else {
            format!("{stem} {n}{ext}")
        };
        if folder.join(format!("{next}.download")).exists() {
            continue;
        }
        let target = folder.join(next);
        match tmp.persist_noclobber(&target) {
            Ok(_) => return Ok(target),
            Err(e) if e.error.kind() == std::io::ErrorKind::AlreadyExists => tmp = e.file,
            Err(e) => return Err(e.error.into()),
        }
    }
    anyhow::bail!("No free download name")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn part(offset: u64, data: &[u8]) -> Chunk {
        Chunk {
            path: "/repo/name".into(),
            size: 4,
            offset,
            data: STANDARD.encode(data),
            eof: offset + data.len() as u64 == 4,
        }
    }

    #[test]
    fn later_chunks_use_resolved_path_and_report_actual_progress() {
        let mut bytes = vec![];
        let mut progress = vec![];
        let size = stream(
            "name",
            &mut bytes,
            None,
            |n, total| progress.push((n, total)),
            |path, offset| match (path, offset) {
                ("name", 0) => Ok(part(0, b"ab")),
                ("/repo/name", 2) => Ok(part(2, b"cd")),
                _ => panic!("unexpected path or offset"),
            },
        )
        .unwrap();
        assert_eq!(size, 4);
        assert_eq!(bytes, b"abcd");
        assert_eq!(progress, [(2, 4), (4, 4)]);
    }

    #[test]
    fn changing_or_stalled_streams_leave_no_partial_file() {
        let dir = tempfile::tempdir().unwrap();
        for invalid in [
            part(2, b""),
            part(1, b"cd"),
            Chunk {
                size: 5,
                ..part(2, b"cd")
            },
            Chunk {
                path: "/other".into(),
                ..part(2, b"cd")
            },
        ] {
            let mut chunks = [part(0, b"ab"), invalid].into_iter();
            assert!(save("report", dir.path(), |out| {
                stream(
                    "report",
                    out,
                    None,
                    |_, _| {},
                    |_, _| Ok(chunks.next().unwrap()),
                )?;
                Ok(())
            })
            .is_err());
            assert_eq!(dir.path().read_dir().unwrap().count(), 0);
        }
    }

    #[test]
    fn cached_images_use_distinct_paths_and_follow_the_preview_lifetime() {
        let (temp, first) = cache_image("repo/images/one.png", b"first").unwrap();
        let (_other, second) = cache_image(r"X:\one.png", b"second").unwrap();
        assert_ne!(first, second);
        assert_eq!(first.file_name().unwrap(), "one.png");
        assert_eq!(std::fs::read(&first).unwrap(), b"first");
        drop(temp);
        assert!(!first.exists());
        assert_eq!(std::fs::read(second).unwrap(), b"second");
        assert!(cache_image("aux.png", b"").is_err());
    }

    #[test]
    fn downloads_preserve_existing_and_pending_files_and_reject_device_names() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        std::fs::write(root.join("a.tar.gz"), "old").unwrap();
        std::fs::write(root.join("a.tar 2.gz.download"), "pending").unwrap();
        let saved = save(r"D:\other\a.tar.gz", root, |f| Ok(f.write_all(b"new")?)).unwrap();
        assert_eq!(saved, root.join("a.tar 3.gz"));
        assert_eq!(std::fs::read(saved).unwrap(), b"new");
        assert_eq!(std::fs::read(root.join("a.tar.gz")).unwrap(), b"old");
        for name in ["", "..", "out:zone", "COM1.txt", "aux", "NUL.", "x ", "ab?"] {
            assert!(save(name, root, |_| Ok(())).is_err());
        }
    }
}
