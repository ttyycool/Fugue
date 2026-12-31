//! Service work belongs to the helper, never to a menu's nested message loop.
//! Only the window thread owns UiState, confirmation dialogs and notifications.
use super::*;
use std::sync::mpsc::{self, Receiver, Sender, TryRecvError};

enum Event {
    Confirm {
        restart: bool,
        survives: bool,
        busy: serde_json::Value,
        answer: Sender<bool>,
    },
    Done(Result<bool, String>),
}

pub(super) struct Job {
    events: Receiver<Event>,
    success: Option<&'static str>,
    quit: bool,
}

impl Job {
    fn next_event(&self) -> Option<Event> {
        match self.events.try_recv() {
            Ok(event) => Some(event),
            Err(TryRecvError::Empty) => None,
            Err(TryRecvError::Disconnected) => Some(Event::Done(Err(if tray_menu::chinese() {
                "服务操作意外中断。"
            } else {
                "The server operation was interrupted."
            }.into()))),
        }
    }

    fn defer_exit(&mut self, upgrading: bool) {
        if !upgrading {
            self.quit = true;
        }
    }
}

pub(super) fn working() -> bool {
    UI.with(|cell| cell.borrow().as_ref().is_some_and(|s| s.service_job.is_some()))
}

pub(super) fn defer_exit(upgrading: bool) -> bool {
    UI.with(|cell| {
        let mut state = cell.borrow_mut();
        let Some(job) = state.as_mut().and_then(|s| s.service_job.as_mut()) else {
            return false;
        };
        job.defer_exit(upgrading);
        true
    })
}

fn perform(
    id: u32,
    pid: Option<u32>,
    stop: impl FnOnce(u32, bool) -> Result<bool, String>,
    start: impl FnOnce() -> Result<(), String>,
) -> Result<bool, String> {
    match (id, pid) {
        (IDM_START, None) => {}
        (IDM_STOP, Some(pid)) => return stop(pid, false),
        (IDM_RESTART, Some(pid)) => {
            if !stop(pid, true)? { return Ok(false); }
        }
        _ => return Ok(false),
    }
    start()?;
    Ok(true)
}

unsafe fn report(hwnd: HWND, error: String, form: bool) {
    if form && IsWindowVisible(hwnd) != 0 {
        show_toast(hwnd, error, true);
    } else {
        MessageBoxW(hwnd, to_wide(&error).as_ptr(), to_wide("Fugue Server").as_ptr(), MB_ICONWARNING);
    }
}

pub(super) unsafe fn begin(hwnd: HWND, id: u32, success: Option<&'static str>) {
    let pid = UI.with(|cell| cell.borrow().as_ref().and_then(|s| s.runtime.pid));
    begin_for(hwnd, id, pid, success);
}

// The tray must keep the exact target shown when its menu opened. A new
// server at the same path is a different target, even if it is already live.
pub(super) unsafe fn begin_for(hwnd: HWND, id: u32, pid: Option<u32>, success: Option<&'static str>) {
    if !matches!(id, IDM_START | IDM_STOP | IDM_RESTART) { return; }
    let Some(dir) = UI.with(|cell| {
        cell.borrow().as_ref().filter(|s| s.service_job.is_none()).map(|s| s.state_dir.clone())
    }) else { return };
    let (tx, events) = mpsc::channel();
    let owner = hwnd as usize;
    let worker = std::thread::Builder::new().name("fugue-service".into()).spawn(move || {
        let notify = |event| {
            if tx.send(event).is_err() { return false; }
            // The message carries no pointers. A timer also drains the
            // channel if the queue is full or the helper is in a modal loop.
            unsafe { PostMessageW(owner as HWND, WM_SERVICE_EVENT, 0, 0); }
            true
        };
        let result = perform(
            id,
            pid,
            |pid, restart| stop_service(&dir, pid, restart, |survives, busy| {
                let (answer, response) = mpsc::channel();
                // Losing the owner or declining a warning cancels both phases.
                notify(Event::Confirm { restart, survives, busy, answer })
                    && response.recv().unwrap_or(false)
            }),
            || start_service(&dir),
        );
        notify(Event::Done(result));
    });
    if let Err(error) = worker {
        report(hwnd, error.to_string(), success.is_some());
        return;
    }
    UI.with(|cell| {
        if let Some(state) = cell.borrow_mut().as_mut() {
            state.service_job = Some(Job { events, success, quit: false });
            state.pressed = None;
            state.hovered = None;
        }
    });
    InvalidateRect(hwnd, null(), 0);
}

pub(super) unsafe fn poll(hwnd: HWND) {
    // Never hold the RefCell borrow across a message box. Its nested loop can
    // deliver paints, timer ticks and another menu invocation.
    let event = UI.with(|cell| {
        let state = cell.borrow();
        let job = state.as_ref()?.service_job.as_ref()?;
        Some((job.next_event()?, job.quit))
    });
    let Some((event, quit)) = event else { return };
    match event {
        Event::Confirm { restart, survives, busy, answer } => {
            let allowed = !quit && confirm_stop_service(hwnd, restart, survives, &busy);
            // Quit can arrive inside the dialog's nested message loop.
            let still_open = UI.with(|cell| {
                cell.borrow().as_ref().and_then(|s| s.service_job.as_ref()).is_some_and(|j| !j.quit)
            });
            let _ = answer.send(allowed && still_open);
        }
        Event::Done(result) => {
            let Some(job) = UI.with(|cell| cell.borrow_mut().as_mut()?.service_job.take()) else { return };
            refresh_runtime_state(hwnd);
            match result {
                Ok(true) => {
                    if let Some(text) = job.success { show_toast(hwnd, text, false); }
                }
                Ok(false) => {}
                Err(error) => report(hwnd, error, job.success.is_some()),
            }
            if job.quit { integrated::quit_menu(hwnd); }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn service_confirmation_stays_pending_until_the_window_answers() {
        let (tx, events) = mpsc::channel();
        let mut job = Job { events, success: None, quit: false };
        assert!(job.next_event().is_none());
        let (answer, response) = mpsc::channel();
        tx.send(Event::Confirm {
            restart: true, survives: false, busy: serde_json::Value::Null, answer,
        }).unwrap();
        let Some(Event::Confirm { answer, .. }) = job.next_event() else { panic!() };
        assert_eq!(response.try_recv(), Err(TryRecvError::Empty));
        assert!(job.next_event().is_none());
        job.defer_exit(true);
        assert!(!job.quit);
        job.defer_exit(false);
        assert!(job.quit);
        answer.send(false).unwrap();
        assert_eq!(response.recv(), Ok(false));
        tx.send(Event::Done(Ok(false))).unwrap();
        assert!(matches!(job.next_event(), Some(Event::Done(Ok(false)))));
        drop(tx);
        assert!(matches!(job.next_event(), Some(Event::Done(Err(_)))));
    }

    #[test]
    fn restart_requires_a_live_target_and_a_completed_stop() {
        for id in [IDM_RESTART, IDM_STOP] {
            assert_eq!(perform(id, None, |_, _| panic!(), || panic!()), Ok(false));
        }
        for outcome in [Ok(false), Err(String::from("timeout"))] {
            let result = perform(IDM_RESTART, Some(42), |pid, restart| {
                assert_eq!(pid, 42);
                assert!(restart);
                outcome.clone()
            }, || panic!("unexpected start"));
            assert_eq!(result, outcome);
        }
        let stopped = std::cell::Cell::new(false);
        assert_eq!(perform(IDM_RESTART, Some(42), |_, restart| {
            stopped.set(restart);
            Ok(true)
        }, || {
            assert!(stopped.get());
            Ok(())
        }), Ok(true));
        assert_eq!(perform(IDM_STOP, Some(42), |_, restart| Ok(!restart), || panic!()), Ok(true));
        assert_eq!(perform(IDM_START, None, |_, _| panic!(), || Ok(())), Ok(true));
    }
}
