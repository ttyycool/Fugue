//! Reading folders that may never answer.
//!
//! macOS holds a program's `open` while it asks the user whether the app may read a protected folder
//! (Desktop, Documents, Downloads, another disk), and that question can stand for hours on a screen
//! nobody looks at. A network disk that is gone holds it as well. A request that waits along with it
//! keeps its thread, and a Web Shell page's keeps one of the six connections its browser has for this
//! server: a few of them, and every other request of the page waits too (user report 2026-12-31).
//!
//! `within` does such work on a thread of its own and gives up on it: soon when the folder does not even
//! open, later when it does and the work is long (Git in a large repository). The thread stays until the
//! folder answers. Two at most are left at one folder; until one of them comes back, the next requests
//! for that folder are told at once.

use parking_lot::Mutex;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{sync_channel, RecvTimeoutError};
use std::time::{Duration, Instant};

/// The folder did not answer in time.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NoAnswer;

impl std::fmt::Display for NoAnswer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the folder does not answer: macOS may be asking on the computer's screen whether Fugue may read it, or its disk is gone")
    }
}

impl std::error::Error for NoAnswer {}

/// How long a folder may take to open.
const OPEN_WAIT: Duration = Duration::from_secs(4);
/// The same while an earlier request still waits for that folder to open.
const OPEN_WAIT_AGAIN: Duration = Duration::from_secs(1);
/// Threads left waiting at one folder, and threads in all.
const LEFT_AT_FOLDER: usize = 2;
const THREADS: usize = 64;

struct Run {
    number: u64,
    folder: PathBuf,
    /// The folder has opened: the work itself goes on.
    opened: bool,
    /// Nobody waits for it any more.
    left: bool,
}

#[derive(Default)]
struct Runs {
    next: u64,
    now: Vec<Run>,
}

static RUNS: Mutex<Runs> = Mutex::new(Runs { next: 0, now: Vec::new() });

/// A run in `RUNS`, until its thread is done with it.
struct Listed(u64);

impl Drop for Listed {
    fn drop(&mut self) {
        RUNS.lock().now.retain(|run| run.number != self.0);
    }
}

/// `work`, which reads in `folder`, given up when the folder does not open in a few seconds or `work`
/// takes longer than `wait`. Blocks the calling thread for as long: not for an async worker.
pub fn within<T: Send + 'static>(folder: &Path, wait: Duration, work: impl FnOnce() -> T + Send + 'static) -> Result<T, NoAnswer> {
    within_open(folder, OPEN_WAIT, wait, work)
}

fn within_open<T: Send + 'static>(folder: &Path, open: Duration, wait: Duration, work: impl FnOnce() -> T + Send + 'static) -> Result<T, NoAnswer> {
    let (listed, open) = {
        let mut runs = RUNS.lock();
        let left: Vec<&Run> = runs.now.iter().filter(|run| run.left && run.folder == folder).collect();
        if left.len() >= LEFT_AT_FOLDER || runs.now.len() >= THREADS {
            return Err(NoAnswer);
        }
        let open = if left.iter().any(|run| !run.opened) { open.min(OPEN_WAIT_AGAIN) } else { open };
        let number = runs.next;
        runs.next += 1;
        runs.now.push(Run { number, folder: folder.to_path_buf(), opened: false, left: false });
        (Listed(number), open.min(wait))
    };
    let number = listed.0;
    let (done, answer) = sync_channel::<Option<T>>(2);
    let at = folder.to_path_buf();
    let started = std::thread::Builder::new().name("folder-read".into()).spawn(move || {
        let _listed = listed;
        // What macOS asks about, it asks when the folder is opened. An error is the work's to find.
        let _ = std::fs::read_dir(&at).map(|mut entries| entries.next().is_some());
        if let Some(run) = RUNS.lock().now.iter_mut().find(|run| run.number == number) {
            run.opened = true;
        }
        let _ = done.send(None);
        let _ = done.send(Some(work()));
    });
    if let Err(error) = started {
        tracing::warn!(%error, "no thread to read a folder");
        return Err(NoAnswer);
    }
    let mut until = Instant::now() + open;
    loop {
        match answer.recv_timeout(until.saturating_duration_since(Instant::now())) {
            Ok(Some(value)) => return Ok(value),
            Ok(None) => until = Instant::now() + wait,
            Err(RecvTimeoutError::Disconnected) => return Err(NoAnswer),
            Err(RecvTimeoutError::Timeout) => {
                if let Some(run) = RUNS.lock().now.iter_mut().find(|run| run.number == number) {
                    run.left = true;
                }
                // It may have come between the two.
                return answer.try_iter().flatten().next().ok_or(NoAnswer);
            }
        }
    }
}

/// `within` for async code: the wait is off the async workers.
pub async fn within_async<T: Send + 'static>(folder: &Path, wait: Duration, work: impl FnOnce() -> T + Send + 'static) -> Result<T, NoAnswer> {
    let folder = folder.to_path_buf();
    tokio::task::spawn_blocking(move || within(&folder, wait, work)).await.unwrap_or(Err(NoAnswer))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::channel;

    const LONG: Duration = Duration::from_secs(20);

    fn folder(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("fugue-folder-wait-{name}-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn work_in_a_folder_that_answers_is_done() {
        let dir = folder("answers");
        std::fs::write(dir.join("a.txt"), "x").unwrap();
        let at = dir.clone();
        assert_eq!(within(&dir, LONG, move || std::fs::read_to_string(at.join("a.txt")).unwrap()), Ok("x".into()));
        assert_eq!(within(&dir.join("missing"), LONG, || 7), Ok(7), "a folder that is not there answers too");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_folder_that_does_not_answer_is_given_up_and_soon_told_at_once() {
        let dir = folder("silent");
        let short = Duration::from_millis(40);
        let mut releases = Vec::new();
        for _ in 0..LEFT_AT_FOLDER {
            let (release, held) = channel::<()>();
            assert_eq!(within(&dir, short, move || held.recv().is_ok()), Err(NoAnswer));
            releases.push(release);
        }
        let asked = Instant::now();
        assert_eq!(within(&dir, LONG, || 1), Err(NoAnswer), "two threads wait there already");
        assert!(asked.elapsed() < Duration::from_secs(5), "told at once, not after another wait");
        assert_eq!(within(&folder("other"), LONG, || 2), Ok(2), "another folder is not held up");
        // The folder answers: it is read again.
        drop(releases);
        let until = Instant::now() + LONG;
        while RUNS.lock().now.iter().any(|run| run.folder == dir) {
            assert!(Instant::now() < until, "the threads left there end");
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(within(&dir, LONG, || 3), Ok(3));
    }

    #[test]
    fn work_that_fails_is_no_answer_and_leaves_nothing_behind() {
        let dir = folder("fails");
        assert_eq!(within(&dir, LONG, || -> u8 { std::panic::resume_unwind(Box::new("failed")) }), Err(NoAnswer));
        let until = Instant::now() + LONG;
        while RUNS.lock().now.iter().any(|run| run.folder == dir) {
            assert!(Instant::now() < until);
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    #[test]
    fn long_work_has_its_own_wait_once_the_folder_opened() {
        let dir = folder("slow");
        let slow = || {
            std::thread::sleep(Duration::from_millis(300));
            4
        };
        assert_eq!(within_open(&dir, Duration::from_millis(250), LONG, slow), Ok(4), "the opening's wait does not count for the work");
    }
}
