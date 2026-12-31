//! A desktop launch owns both the menu and the server. Only the menu
//! runs on the window thread. A stopped menu can yield to a new process.
use super::*;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;

static FINISHED: AtomicBool = AtomicBool::new(false);
static KEEP_MENU: AtomicBool = AtomicBool::new(false);
static HIDDEN: AtomicBool = AtomicBool::new(false);
static YIELDING: AtomicBool = AtomicBool::new(false);
static INTEGRATED: AtomicBool = AtomicBool::new(false);

pub fn run_with_server(
    server: fn(Option<mpsc::Sender<()>>) -> anyhow::Result<()>,
) -> anyhow::Result<()> {
    let args: Vec<_> = std::env::args().skip(1).collect();
    if !start_on_open(args.iter().map(String::as_str)) {
        run(false);
        return Ok(());
    }
    let (ready, started) = mpsc::channel();
    let worker = std::thread::Builder::new()
        .name("fugue-server".into())
        .spawn(move || {
            struct Complete;
            impl Drop for Complete {
                fn drop(&mut self) {
                    FINISHED.store(true, Ordering::Release);
                }
            }
            let _complete = Complete;
            server(Some(ready))
        })?;
    // The instance lock and IPC endpoints must belong to this generation
    // before it asks the previous menu to yield.
    let owns = started.recv().is_ok();
    if owns {
        INTEGRATED.store(true, Ordering::Release);
        run(true);
    }
    worker
        .join()
        .map_err(|_| anyhow::anyhow!("server worker panicked"))??;
    if !owns {
        // The lock winner also owns the menu. A login launch can reveal a
        // hidden status icon even when no settings window was requested.
        run(false);
    }
    Ok(())
}

pub(super) fn stopped(pid: u32) -> bool {
    if pid == std::process::id() {
        FINISHED.load(Ordering::Acquire)
    } else {
        !is_process_alive(pid)
    }
}

pub(super) fn keep_stopped_menu() {
    KEEP_MENU.store(true, Ordering::Release);
}

fn menu_exits(integrated: bool, finished: bool, keep: bool, yielding: bool) -> bool {
    if integrated && !finished {
        return false;
    }
    yielding || (integrated && !keep)
}

pub(super) fn should_exit() -> bool {
    menu_exits(
        INTEGRATED.load(Ordering::Acquire),
        FINISHED.load(Ordering::Acquire),
        KEEP_MENU.load(Ordering::Acquire),
        YIELDING.load(Ordering::Acquire),
    )
}

pub(super) fn hidden() -> bool {
    HIDDEN.load(Ordering::Acquire)
}

pub(super) unsafe fn quit_menu(hwnd: HWND) {
    if INTEGRATED.load(Ordering::Acquire) && !FINISHED.load(Ordering::Acquire) {
        // Like the Mac status item, Quit does not end live terminals.
        HIDDEN.store(true, Ordering::Release);
        remove_tray_icon(hwnd);
        ShowWindow(hwnd, SW_HIDE);
    } else {
        DestroyWindow(hwnd);
    }
}

pub(super) unsafe fn reveal(hwnd: HWND) {
    HIDDEN.store(false, Ordering::Release);
    refresh_runtime_state(hwnd);
}

pub(super) unsafe fn yield_to_server(hwnd: HWND, pid: u32) {
    let dir = UI.with(|cell| cell.borrow().as_ref().map(|s| s.state_dir.clone()));
    if pid == 0
        || pid == std::process::id()
        || dir.as_deref().and_then(running_server_pid) != Some(pid)
    {
        return;
    }
    YIELDING.store(true, Ordering::Release);
    if should_exit() && !service_job::working() {
        DestroyWindow(hwnd);
    }
}

#[test]
fn only_the_stopped_menu_waits_for_a_successor() {
    assert!(!menu_exits(true, false, false, true));
    assert!(menu_exits(true, true, false, false));
    assert!(!menu_exits(true, true, true, false));
    assert!(menu_exits(true, true, true, true));
    assert!(!menu_exits(false, false, false, false));
    assert!(menu_exits(false, false, false, true));
}
