//! Profile-scoped activation for the two independent GUIs. Only navigation
//! crosses this boundary. Sessions, transcripts and input stay on the server.
use super::{
    activation::{self, Kind},
    *,
};
use std::{
    cell::RefCell,
    fs::File,
    path::{Path, PathBuf},
    time::Instant,
};
use windows_sys::Win32::{
    Foundation::HWND,
    System::DataExchange::COPYDATASTRUCT,
    UI::{Shell::*, WindowsAndMessaging::*},
};

#[derive(Clone, Copy, Debug, Eq, PartialEq, serde::Serialize, serde::Deserialize)]
pub(crate) enum Destination {
    Show,
    Pane { host: Option<Uuid>, pane: Uuid },
    AddHost,
    EditHost(Uuid),
}

const TAG: usize = 0x4647_4e31;
const MAX_BYTES: usize = 192;
thread_local! {
    static RELOAD: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    static PENDING: RefCell<Option<(Destination, Instant)>> = const { RefCell::new(None) };
}

fn decode(bytes: &[u8]) -> Option<Destination> {
    if bytes.len() > MAX_BYTES {
        return None;
    }
    serde_json::from_slice(bytes).ok()
}

fn queue(target: Destination) {
    PENDING.replace(Some((target, Instant::now())));
}

fn deliver(hwnd: HWND, target: Destination) -> bool {
    let Ok(mut bytes) = serde_json::to_vec(&target) else {
        return false;
    };
    let data = COPYDATASTRUCT {
        dwData: TAG,
        cbData: bytes.len() as u32,
        lpData: bytes.as_mut_ptr().cast(),
    };
    unsafe {
        let mut pid = 0;
        GetWindowThreadProcessId(hwnd, &mut pid);
        if pid == 0 {
            return false;
        }
        AllowSetForegroundWindow(pid);
        let mut received = 0;
        SendMessageTimeoutW(
            hwnd,
            WM_COPYDATA,
            0,
            std::ptr::from_ref(&data) as isize,
            SMTO_ABORTIFHUNG | SMTO_BLOCK,
            750,
            &mut received,
        ) != 0
            && received == 1
    }
}

unsafe extern "system" fn receive(
    hwnd: HWND,
    msg: u32,
    w: usize,
    l: isize,
    id: usize,
    marker: usize,
) -> isize {
    if msg >= 0xc000 && msg == preferences_message() {
        RELOAD.set(true);
        return 0;
    }
    if msg == WM_COPYDATA && l != 0 {
        let data = &*(l as *const COPYDATASTRUCT);
        if data.dwData == TAG && !data.lpData.is_null() && data.cbData as usize <= MAX_BYTES {
            let bytes = std::slice::from_raw_parts(data.lpData.cast::<u8>(), data.cbData as usize);
            if let Some(target) = decode(bytes) {
                queue(target);
                return 1;
            }
        }
    }
    if msg == WM_NCDESTROY {
        if marker != 0 {
            RemovePropW(hwnd, marker as _);
        }
        RemoveWindowSubclass(hwnd, Some(receive), id);
    }
    DefSubclassProc(hwnd, msg, w, l)
}

pub(in crate::workspace_view) fn register(window: &Window, kind: Kind) {
    let Some(hwnd) = crate::app_icon::native::hwnd(window) else {
        return;
    };
    let marker = kind.marker();
    unsafe {
        if SetWindowSubclass(hwnd as _, Some(receive), TAG, marker as usize) != 0 {
            SetPropW(hwnd as _, marker, hwnd as _);
        }
    }
}

fn find(agents: bool) -> Option<HWND> {
    if agents {
        activation::find(Kind::Agents)
    } else {
        activation::find(Kind::Terminal).or_else(|| activation::find(Kind::Desktop))
    }
}

fn existing(agents: bool, target: Destination) -> bool {
    find(agents).is_some_and(|hwnd| deliver(hwnd, target))
}

fn preferences_message() -> u32 {
    static MESSAGE: std::sync::LazyLock<u32> = std::sync::LazyLock::new(|| unsafe {
        RegisterWindowMessageW(windows_sys::w!("Fugue.PreferencesChanged"))
    });
    *MESSAGE
}

// Post only an invalidation. The recipient reads its own profile after
// atomic replacement, so no tokens or other settings travel in messages.
pub(crate) fn preferences_saved() {
    let msg = preferences_message();
    if msg != 0 {
        if let Some(hwnd) = find(!crate::agents_app()) {
            unsafe {
                PostMessageW(hwnd, msg, 0, 0);
            }
        }
    }
}

fn sibling(exe: &Path, agents: bool) -> PathBuf {
    // Resolve only beside this installation. Never search PATH (the CLI
    // beside fugue-server.exe has the same filename as the terminal GUI).
    let dev = matches!(
        exe.file_stem().and_then(|s| s.to_str()),
        Some("fugue-gpui" | "fugue-agents-gpui")
    );
    exe.with_file_name(match (dev, agents) {
        (true, true) => "fugue-agents-gpui.exe",
        (true, false) => "fugue-gpui.exe",
        (false, true) => "Fugue Agents.exe",
        (false, false) => "Fugue.exe",
    })
}

pub(in crate::workspace_view) fn open(agents: bool, target: Destination) -> anyhow::Result<()> {
    use std::{
        os::windows::process::CommandExt,
        process::{Command, Stdio},
    };
    if existing(agents, target) {
        return Ok(());
    }
    let exe = sibling(&std::env::current_exe()?, agents);
    Command::new(exe)
        .arg("--navigate")
        .arg(serde_json::to_string(&target)?)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(0x08000000)
        .spawn()?;
    Ok(())
}

// Hold a file lock until process exit. Two simultaneous first launches
// may race before either HWND is discoverable. The loser only reactivates.
pub(crate) enum Startup {
    Forwarded,
    Start { lock: Option<File>, reveal: bool },
}

pub(crate) fn prepare() -> anyhow::Result<Startup> {
    use Startup::*;
    let mut args = std::env::args().skip(1);
    let first = args.next();
    let request = match first.as_deref() {
        Some("--navigate") => Some(
            args.next()
                .and_then(|s| decode(s.as_bytes()))
                .ok_or_else(|| anyhow::anyhow!("Invalid navigation target"))?,
        ),
        Some("--show-window") => Some(Destination::Show),
        // Preserve explicit connection, settings and test launches.
        Some(_) if !crate::agents_app() => {
            return Ok(Start {
                lock: None,
                reveal: false,
            })
        }
        _ => None,
    };
    let agents = crate::agents_app();
    let target = request.unwrap_or(Destination::Show);
    if existing(agents, target) {
        return Ok(Forwarded);
    }
    let path = FuguePreferences::config_path().with_file_name(if agents {
        "agents.lock"
    } else {
        "terminal.lock"
    });
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let lock = File::options()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(path)?;
    let deadline = Instant::now() + Duration::from_secs(12);
    while Instant::now() < deadline {
        match lock.try_lock() {
            Ok(()) => {
                if let Some(request) = request {
                    queue(request);
                }
                return Ok(Start {
                    lock: Some(lock),
                    reveal: request.is_some(),
                });
            }
            Err(std::fs::TryLockError::WouldBlock) => {
                if existing(agents, target) {
                    return Ok(Forwarded);
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            Err(std::fs::TryLockError::Error(e)) => return Err(e.into()),
        }
    }
    anyhow::bail!("The other instance is still starting")
}

pub(super) fn poll(cx: &mut App) {
    if RELOAD.replace(false) {
        shared_preferences::reload(cx);
        #[cfg(feature = "agents-ui")]
        if let Some(handle) = deck::handle(cx) {
            let _ = handle.update(cx, |v, _, cx| {
                v.send_shortcut = agents_settings::SendShortcut::load();
                cx.notify();
            });
        }
    }
    let Some((target, since)) = PENDING.take() else {
        return;
    };
    #[cfg(feature = "agents-ui")]
    if crate::agents_app() {
        if let Some(handle) = deck::handle(cx) {
            let _ = handle.update(cx, |v, w, cx| {
                hotkey::show(w, cx);
                v.activate_target(target, w, cx);
            });
        }
        return;
    }
    #[cfg(feature = "terminal-ui")]
    poll_terminal(target, since, cx);
    #[cfg(not(feature = "terminal-ui"))]
    let _ = since;
}

#[cfg(feature = "terminal-ui")]
fn poll_terminal(target: Destination, since: Instant, cx: &mut App) {
    if workspace(cx).is_none() {
        dispatch(TrayAction::ShowWindow, cx);
    }
    let mut handles: Vec<_> = cx
        .windows()
        .into_iter()
        .filter_map(|w| w.downcast::<FugueWorkspace>())
        .collect();
    let preferred = workspace(cx).map(|w| w.window_id());
    handles.sort_by_key(|h| Some(h.window_id()) != preferred);
    for handle in handles {
        let handled = handle
            .update(cx, |v, w, cx| {
                if v.destination_blocked() {
                    return false;
                }
                match target {
                    Destination::Show => {}
                    Destination::AddHost => v.execute_command(AppCommand::AddRemoteHost, w, cx),
                    Destination::EditHost(id) => {
                        if !v.remote_hosts.iter().any(|h| h.record.id == id) {
                            return false;
                        }
                        v.begin_host_edit(id);
                    }
                    Destination::Pane { host, pane } => {
                        let Some((session, tab)) = v
                            .sessions
                            .iter_mut()
                            .filter(|s| s.remote_host_id == host)
                            .find_map(|s| {
                                let tab = s.tabs.iter().find(|t| t.pane_ids().contains(&pane))?.id;
                                Some((s, tab))
                            })
                        else {
                            return false;
                        };
                        if !session.focus_in_tab(tab, pane) {
                            return false;
                        }
                        session.collapsed = false;
                        v.active_session = session.id;
                        v.focus_destination(w);
                    }
                }
                hotkey::show(w, cx);
                cx.notify();
                true
            })
            .unwrap_or(false);
        if handled {
            return;
        }
    }
    // A session created in Agents may precede the structure event, and
    // remote hosts may still be connecting after a cold launch.
    if since.elapsed() < Duration::from_secs(12) {
        PENDING.replace(Some((target, since)));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn navigation_is_bounded_and_preserves_the_host() {
        let target = Destination::Pane {
            host: Some(Uuid::new_v4()),
            pane: Uuid::new_v4(),
        };
        assert_eq!(decode(&serde_json::to_vec(&target).unwrap()), Some(target));
        assert_eq!(decode(br#""Quit""#), None);
        assert_eq!(decode(&[b' '; MAX_BYTES + 1]), None);
    }

    #[test]
    fn both_launch_directions_stay_in_the_same_installation() {
        for (terminal, agents) in [
            ("Fugue.exe", "Fugue Agents.exe"),
            ("fugue-gpui.exe", "fugue-agents-gpui.exe"),
        ] {
            let root = Path::new("sample folder");
            assert_eq!(sibling(&root.join(terminal), true), root.join(agents));
            assert_eq!(sibling(&root.join(agents), false), root.join(terminal));
        }
    }
}
