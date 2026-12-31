//! The thread that writes the topic store's file for `TopicStore::save_in_background`.
//!
//! The store's owner encodes the store under its lock and hands the bytes over; this thread
//! does the slow part (create, fsync, rename). Only the newest bytes matter, so a save that
//! arrives while another is being written replaces any that still waits. Saves reach the disk
//! in the order they were handed over, and dropping the saver writes the last one before it
//! returns.

use fugue_conversations::private_file::write_private_file;
use std::path::PathBuf;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread::JoinHandle;
use tracing::warn;

#[derive(Default)]
struct Slot {
    /// The newest bytes not yet picked up by the thread.
    waiting: Option<Vec<u8>>,
    writing: bool,
    /// The last write failed and nothing newer has been written since.
    failed: bool,
    stop: bool,
}

#[derive(Default)]
struct Shared {
    slot: Mutex<Slot>,
    /// Signalled when `waiting` or `stop` is set.
    work: Condvar,
    /// Signalled when the thread has nothing left to write.
    idle: Condvar,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, Slot> {
        self.slot.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

pub(super) struct BackgroundSaver {
    shared: Arc<Shared>,
    thread: Option<JoinHandle<()>>,
}

impl std::fmt::Debug for BackgroundSaver {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("BackgroundSaver").finish_non_exhaustive()
    }
}

impl BackgroundSaver {
    /// `None` when the thread could not be started: the store then keeps writing in `flush`.
    pub(super) fn start(path: PathBuf) -> Option<Self> {
        Self::start_with(move |bytes| write_private_file(&path, bytes))
    }

    /// `write` stands in for the file in tests.
    pub(super) fn start_with(write: impl Fn(&[u8]) -> std::io::Result<()> + Send + 'static) -> Option<Self> {
        let shared = Arc::new(Shared::default());
        let for_thread = Arc::clone(&shared);
        match std::thread::Builder::new().name("feishu-topics-save".into()).spawn(move || run(&for_thread, write)) {
            Ok(thread) => Some(Self { shared, thread: Some(thread) }),
            Err(err) => {
                warn!(error = %err, "could not start the thread that saves the Feishu topics; saving in place");
                None
            }
        }
    }

    /// Hands over the store's newest bytes.
    pub(super) fn submit(&self, bytes: Vec<u8>) {
        let mut slot = self.shared.lock();
        slot.waiting = Some(bytes);
        self.shared.work.notify_one();
    }

    pub(super) fn last_save_failed(&self) -> bool {
        self.shared.lock().failed
    }

    /// Returns once nothing waits and nothing is being written.
    pub(super) fn wait_idle(&self) {
        let mut slot = self.shared.lock();
        while slot.waiting.is_some() || slot.writing {
            slot = self.shared.idle.wait(slot).unwrap_or_else(|poisoned| poisoned.into_inner());
        }
    }
}

impl Drop for BackgroundSaver {
    fn drop(&mut self) {
        self.shared.lock().stop = true;
        self.shared.work.notify_one();
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

fn run(shared: &Shared, write: impl Fn(&[u8]) -> std::io::Result<()>) {
    loop {
        let bytes = {
            let mut slot = shared.lock();
            loop {
                if let Some(bytes) = slot.waiting.take() {
                    slot.writing = true;
                    break bytes;
                }
                if slot.stop {
                    return;
                }
                slot = shared.work.wait(slot).unwrap_or_else(|poisoned| poisoned.into_inner());
            }
        };
        let result = write(&bytes);
        if let Err(err) = &result {
            warn!(error = %err, "could not save the Feishu topics");
        }
        let mut slot = shared.lock();
        slot.writing = false;
        slot.failed = result.is_err();
        if slot.waiting.is_none() {
            shared.idle.notify_all();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;
    use std::time::Duration;

    #[test]
    fn a_save_handed_over_while_another_is_written_replaces_the_one_that_waits() {
        let (entered_tx, entered_rx) = mpsc::channel::<()>();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let written = Arc::new(Mutex::new(Vec::<Vec<u8>>::new()));
        let log = Arc::clone(&written);
        let saver = BackgroundSaver::start_with(move |bytes| {
            let first = log.lock().unwrap().is_empty();
            log.lock().unwrap().push(bytes.to_vec());
            if first {
                entered_tx.send(()).unwrap();
                release_rx.recv().unwrap();
            }
            Ok(())
        })
        .unwrap();
        saver.submit(b"one".to_vec());
        entered_rx.recv_timeout(Duration::from_secs(5)).expect("the first write started");
        // Handing over never waits for the write that is under way.
        saver.submit(b"two".to_vec());
        saver.submit(b"three".to_vec());
        release_tx.send(()).unwrap();
        saver.wait_idle();
        assert_eq!(*written.lock().unwrap(), vec![b"one".to_vec(), b"three".to_vec()]);
    }

    #[test]
    fn a_failed_save_is_reported_until_a_later_one_succeeds() {
        let fail = Arc::new(Mutex::new(true));
        let failing = Arc::clone(&fail);
        let saver = BackgroundSaver::start_with(move |_| {
            if *failing.lock().unwrap() {
                Err(std::io::Error::other("disk full"))
            } else {
                Ok(())
            }
        })
        .unwrap();
        saver.submit(b"one".to_vec());
        saver.wait_idle();
        assert!(saver.last_save_failed());
        *fail.lock().unwrap() = false;
        saver.submit(b"two".to_vec());
        saver.wait_idle();
        assert!(!saver.last_save_failed());
    }

    #[test]
    fn dropping_the_saver_writes_what_still_waits() {
        let written = Arc::new(Mutex::new(Vec::<Vec<u8>>::new()));
        let log = Arc::clone(&written);
        let saver = BackgroundSaver::start_with(move |bytes| {
            std::thread::sleep(Duration::from_millis(20));
            log.lock().unwrap().push(bytes.to_vec());
            Ok(())
        })
        .unwrap();
        saver.submit(b"one".to_vec());
        saver.submit(b"last".to_vec());
        drop(saver);
        assert_eq!(written.lock().unwrap().last().map(Vec::as_slice), Some(&b"last"[..]));
    }
}
