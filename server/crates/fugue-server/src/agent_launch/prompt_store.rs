//! First prompts kept in private files, so the line typed into a terminal stays short: macOS cuts
//! a line typed into a terminal at 1024 bytes (`MAX_CANON`), and a file needs no escaping
//! (`FeishuLaunchPromptStore`). Files older than a day are removed when a new one is written.

use anyhow::Result;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

pub const MAX_AGE: Duration = Duration::from_secs(24 * 60 * 60);

/// Writes `prompt` to a new file in `dir` (created private to the user) and returns its path.
pub fn write_prompt(dir: &Path, prompt: &str) -> Result<PathBuf> {
    create_private_dir(dir)?;
    prune(dir, SystemTime::now());
    let path = dir.join(format!("{}.txt", uuid::Uuid::new_v4().to_string().to_lowercase()));
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    let mut file = options.open(&path)?;
    if let Err(e) = file.write_all(prompt.as_bytes()) {
        let _ = std::fs::remove_file(&path);
        return Err(e.into());
    }
    Ok(path)
}

fn create_private_dir(dir: &Path) -> Result<()> {
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

/// Removes prompt files last changed more than [`MAX_AGE`] before `now`.
pub fn prune(dir: &Path, now: SystemTime) -> usize {
    let Ok(entries) = std::fs::read_dir(dir) else { return 0 };
    let mut removed = 0;
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("txt") {
            continue;
        }
        let old = entry
            .metadata()
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| now.duration_since(t).ok())
            .is_some_and(|age| age > MAX_AGE);
        if old && std::fs::remove_file(&path).is_ok() {
            removed += 1;
        }
    }
    removed
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn writes_private_files_and_prunes_old_ones() {
        let dir = std::env::temp_dir().join(format!("fugue-prompts-{}", uuid::Uuid::new_v4().simple()));
        let path = write_prompt(&dir, "line one\nit's \"quoted\"").unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "line one\nit's \"quoted\"");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
            assert_eq!(std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777, 0o700);
        }
        assert_eq!(prune(&dir, SystemTime::now()), 0);
        assert_eq!(prune(&dir, SystemTime::now() + MAX_AGE + Duration::from_secs(5)), 1);
        assert!(!path.exists());
        let _ = std::fs::remove_dir_all(dir);
    }
}
