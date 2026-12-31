//! Files that hold secrets (the server's token, the relay tunnel's secret, the Feishu app
//! secret) are written readable by their owner only, and replaced atomically so a crash never
//! leaves half a file behind.

use std::io::Write;
use std::path::Path;

/// Writes `bytes` to `path` with mode 0600 (owner only on Unix): a temporary file next to it,
/// then a rename over it.
pub fn write_private_file(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let dir = path.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new("."));
    std::fs::create_dir_all(dir)?;
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let tmp = dir.join(format!(".{name}.tmp-{}-{}", std::process::id(), uuid::Uuid::new_v4().simple()));
    let result = (|| {
        let mut file = open_private(&tmp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        std::fs::rename(&tmp, path)
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    restrict_permissions(path);
    result
}

/// Makes an existing file readable by its owner only (Unix); a no-op elsewhere.
pub fn restrict_permissions(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
    }
    #[cfg(not(unix))]
    {
        let _ = path;
    }
}

/// Creates `path` (which must not exist) with mode 0600 on Unix.
pub fn open_private(path: &Path) -> std::io::Result<std::fs::File> {
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options.open(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn writes_owner_only_and_replaces_the_old_file() {
        let dir = std::env::temp_dir().join(format!("fugue-private-file-{}", uuid::Uuid::new_v4()));
        let path = dir.join("server.token");
        write_private_file(&path, b"one\n").unwrap();
        write_private_file(&path, b"two\n").unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "two\n");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }
        let leftovers: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .filter(|n| n != "server.token")
            .collect();
        assert!(leftovers.is_empty(), "no temporary files left: {leftovers:?}");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
