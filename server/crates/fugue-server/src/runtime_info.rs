//! The tray reads server-info.json independently of the daemon. Publish
//! complete snapshots, and prevent a late blocking write after shutdown.
use parking_lot::Mutex;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};

pub(super) struct RuntimeInfo {
    path: PathBuf,
    closed: Mutex<bool>,
}

impl RuntimeInfo {
    pub(super) fn new(dir: &Path) -> Self {
        Self {
            path: dir.join("server-info.json"),
            closed: Mutex::new(false),
        }
    }

    pub(super) fn write(&self, bytes: &[u8]) -> io::Result<()> {
        self.publish(|file| file.write_all(bytes))
    }

    fn publish(&self, write: impl FnOnce(&mut fs::File) -> io::Result<()>) -> io::Result<()> {
        let tmp = self
            .path
            .with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&tmp)?;
        let result = write(&mut file);
        drop(file);
        // Only serialize the rename with shutdown. Slow writes may still
        // finish after Tokio aborts the task awaiting spawn_blocking.
        let result = result.and_then(|()| {
            let closed = self.closed.lock();
            if *closed {
                return Ok(false);
            }
            fs::rename(&tmp, &self.path).map(|()| true)
        });
        if !matches!(result, Ok(true)) {
            let _ = fs::remove_file(&tmp);
        }
        result.map(|_| ())
    }

    pub(super) fn close(&self) {
        let mut closed = self.closed.lock();
        *closed = true;
        let _ = fs::remove_file(&self.path);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn readers_keep_the_previous_snapshot_until_publish_and_shutdown_wins() {
        let dir = std::env::temp_dir().join(format!("fugue-info-{}", uuid::Uuid::new_v4()));
        fs::create_dir(&dir).unwrap();
        let info = RuntimeInfo::new(&dir);
        info.write(b"first").unwrap();
        let failed = info.publish(|file| {
            file.write_all(b"partial")?;
            assert_eq!(fs::read(&info.path)?, b"first");
            Err(io::Error::other("write interrupted"))
        });
        assert!(failed.is_err());
        assert_eq!(fs::read(&info.path).unwrap(), b"first");
        info.write(b"next").unwrap();
        assert_eq!(fs::read(&info.path).unwrap(), b"next");
        info.publish(|file| {
            info.close();
            file.write_all(b"late")
        })
        .unwrap();
        assert!(!info.path.exists());
        fs::remove_dir(dir).unwrap();
    }
}
