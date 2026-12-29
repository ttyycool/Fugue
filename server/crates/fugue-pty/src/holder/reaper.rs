//! Holders this process started are its children until it exits: reap them as they end, without
//! `waitpid(-1)` (which would take the statuses of children other code waits for).

use std::sync::{Mutex, Once};
use std::time::Duration;

static CHILDREN: Mutex<Vec<i32>> = Mutex::new(Vec::new());
static START: Once = Once::new();

/// Reaps `pid` once it has exited. Holders that are not this process's children (a previous
/// server started them) are dropped from the list at the first try; those a previous image of
/// this process started (a relaunch in place) are reaped like its own.
pub fn watch(pid: i32) {
    if pid <= 0 {
        return;
    }
    // A restore registers the same shared host once per live block.
    let mut children = CHILDREN.lock().unwrap_or_else(|e| e.into_inner());
    if children.contains(&pid) {
        return;
    }
    children.push(pid);
    drop(children);
    START.call_once(|| {
        let _ = std::thread::Builder::new()
            .name("pty-holder-reaper".into())
            .stack_size(64 * 1024)
            .spawn(|| loop {
                std::thread::sleep(Duration::from_millis(500));
                reap_now();
            });
    });
}

/// Reaps every watched holder that has exited.
pub fn reap_now() {
    let mut children = CHILDREN.lock().unwrap_or_else(|e| e.into_inner());
    children.retain(|&pid| {
        let mut status = 0;
        let r = unsafe { libc::waitpid(pid, &mut status, libc::WNOHANG) };
        r == 0
    });
}
