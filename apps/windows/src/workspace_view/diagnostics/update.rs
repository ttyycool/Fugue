//! Compare the local Windows daemon with this installation, off the UI thread.
//! A release feed and the macOS bundle revision are not involved.
use super::*;
use serde_json::Value;
use std::{path::Path, sync::Mutex, time::SystemTime};

#[derive(Clone, Debug, PartialEq, Eq)]
pub(in crate::workspace_view) struct Update {
    pid: u64,
    started: i64,
    path: PathBuf,
    running: String,
    installed: String,
}

#[derive(PartialEq, Eq)]
struct Stamp(PathBuf, u64, SystemTime, Option<SystemTime>);

fn stamp(path: &Path) -> Option<Stamp> {
    let m = std::fs::metadata(path).ok()?;
    if !m.is_file() || m.len() == 0 {
        return None;
    }
    Some(Stamp(path.to_owned(), m.len(), m.modified().ok()?, m.created().ok()))
}

// The app menu, mirrors and Diagnostics can all be open at the same time.
// Cache a single install, and bypass the cache just before a restart.
fn installed_hash(path: &Path, fresh: bool) -> Option<String> {
    static LAST: Mutex<Option<(Stamp, String)>> = Mutex::new(None);
    let mut last = LAST.lock().ok()?;
    let before = stamp(path)?;
    if !fresh {
        if let Some((key, value)) = last.as_ref() {
            if *key == before {
                return Some(value.clone());
            }
        }
    }
    let hash = runtime::digest(path).ok()?;
    if stamp(path)? != before {
        return None;
    }
    *last = Some((before, hash.clone()));
    Some(hash)
}

fn path_key(path: &str) -> &str {
    path.strip_prefix(r"\\?\").unwrap_or(path)
}

impl Update {
    #[cfg(feature = "visual-tests")]
    pub(super) fn fixture(pid: u64) -> Self {
        Self {
            pid, started: 1, path: PathBuf::new(),
            running: "a".repeat(64), installed: "b".repeat(64),
        }
    }

    fn matches(&self, info: &ServerInfoSummary) -> bool {
        self.pid == u64::from(info.server_pid) && self.started == info.started_at_ms
            && self.running.eq_ignore_ascii_case(&info.executable_sha256)
    }

    pub(super) fn applied(&self, info: &Value) -> bool {
        info["executable_sha256"].as_str().is_some_and(|v| self.installed.eq_ignore_ascii_case(v))
            && info["executable"].as_str().is_some_and(|p| {
                self.path.to_str().is_some_and(|v| path_key(p).eq_ignore_ascii_case(path_key(v)))
            })
    }
}

impl Service {
    fn compare_image(&self, pid: u64, started: i64, executable: &str, running: &str,
                     socket: &str, runtime_dir: &str, fresh: bool) -> Option<Update> {
        if self.isolated || pid == 0 || started <= 0 || !socket.eq_ignore_ascii_case(&self.pipe)
            || !path_key(self.dir.to_str()?).eq_ignore_ascii_case(path_key(runtime_dir))
            || running.len() != 64 || !running.bytes().all(|b| b.is_ascii_hexdigit())
        {
            return None;
        }
        // Never stat a server-provided pathname. Resolve only the companion
        // selected from the GUI's installation directory.
        let path = std::fs::canonicalize(&self.exe).ok()?;
        if !path_key(path.to_str()?).eq_ignore_ascii_case(path_key(executable)) {
            return None;
        }
        let installed = installed_hash(&path, fresh)?;
        (!running.eq_ignore_ascii_case(&installed)).then(|| Update {
            pid, started, path, running: running.to_ascii_lowercase(), installed,
        })
    }

    pub(super) fn available_update(&self, info: &Value, fresh: bool) -> Option<Update> {
        self.compare_image(
            info["server_pid"].as_u64()?, info["started_at_ms"].as_i64()?,
            info["executable"].as_str()?, info["executable_sha256"].as_str()?,
            info["server_socket"].as_str()?, info["runtime_dir"].as_str()?, fresh,
        )
    }
}

impl FugueWorkspace {
    pub(in crate::workspace_view) fn server_update_offer(&self) -> Option<&Update> {
        let info = self.local_server_info.as_ref()?;
        self.server_update.as_ref().filter(|update| {
            update.matches(info) && self.local_server.as_ref()
                .is_some_and(|c| c.host_id.is_none() && c.is_connected())
        })
    }
}

pub(in crate::workspace_view) fn observe(w: &mut Window, cx: &mut Context<FugueWorkspace>) {
    cx.spawn_in(w, async move |weak, cx| {
        loop {
            let Ok(info) = weak.update(cx, |v, _| v.local_server_info.clone()) else { break };
            let offer = cx.background_executor().spawn(async move {
                let info = info?;
                if info.executable_sha256.is_empty() {
                    return None;
                }
                let server = Installation::inspect(&std::env::current_exe().ok()?, String::new()).server;
                Service::new(server).compare_image(
                    info.server_pid.into(), info.started_at_ms, &info.executable,
                    &info.executable_sha256, &info.server_socket, &info.runtime_dir, false,
                )
            }).await;
            if weak.update_in(cx, |v, w, cx| {
                let offer = offer.filter(|o| v.local_server_info.as_ref().is_some_and(|info| o.matches(info))
                    && !managing_service(cx));
                // Keep menu rows stationary under the pointer. Execution
                // still checks the connection and the installed file again.
                if offer != v.server_update && !matches!(v.overlay, ActiveOverlay::AppMenu(..)) {
                    v.refresh_palette_entries(w, cx, |v| v.server_update = offer);
                    cx.notify();
                }
            }).is_err() { break; }
            cx.background_executor().timer(Duration::from_secs(4)).await;
        }
    }).detach();
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn only_same_install_with_two_known_different_images_can_update() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("fugue-server.exe");
        std::fs::write(&path, b"old daemon").unwrap();
        let service = Service {
            exe: path.clone(), pipe: "test-pipe".into(), dir: dir.path().to_owned(), isolated: false,
        };
        let mut info = json!({
            "runtime_dir": dir.path(), "server_pid": 19, "started_at_ms": 47, "server_socket": "test-pipe",
            "executable": std::fs::canonicalize(&path).unwrap(),
            "executable_sha256": runtime::digest(&path).unwrap()
        });
        assert!(service.available_update(&info, false).is_none());
        std::fs::write(&path, b"replacement daemon").unwrap();
        let expected = service.available_update(&info, false).unwrap();
        for key in ["runtime_dir", "server_pid", "started_at_ms", "server_socket", "executable", "executable_sha256"] {
            let mut incomplete = info.clone();
            incomplete[key] = Value::Null;
            assert!(service.available_update(&incomplete, false).is_none());
        }
        let mut foreign = info.clone();
        foreign["runtime_dir"] = json!(dir.path().join("other"));
        assert!(service.available_update(&foreign, false).is_none());
        foreign = info.clone();
        foreign["executable"] = json!(dir.path().join("other.exe"));
        assert!(service.available_update(&foreign, false).is_none());
        info["started_at_ms"] = json!(48);
        assert_ne!(service.available_update(&info, true).as_ref(), Some(&expected));
        info["executable_sha256"] = json!(runtime::digest(&path).unwrap());
        assert!(expected.applied(&info));
        assert!(service.available_update(&info, true).is_none());
    }
}
