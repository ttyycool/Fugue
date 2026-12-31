//! Terminal applications can receive several buttons at once. Unlike
//! window controls, they need both halves of each secondary click.
use gpui::MouseButton;
use std::{
    cell::{Cell, RefCell},
    rc::{Rc, Weak},
};
use tokio::sync::oneshot;
use windows_sys::Win32::{
    Foundation::HWND,
    UI::{
        Input::KeyboardAndMouse::{GetActiveWindow, GetCapture, SetCapture},
        WindowsAndMessaging::{WM_LBUTTONUP, WM_MBUTTONUP, WM_RBUTTONUP},
    },
};

// Button flags in the low word of a client mouse message.
const LEFT: usize = 1;
const RIGHT: usize = 2;
const MIDDLE: usize = 16;

struct Gesture {
    hwnd: isize,
    buttons: usize,
    releasing: bool,
    live: Weak<Cell<bool>>,
    cancelled: oneshot::Sender<()>,
}

impl Gesture {
    fn cancel(self) {
        if let Some(live) = self.live.upgrade() {
            live.set(false);
            let _ = self.cancelled.send(());
        }
    }
}

thread_local! {
    static CURRENT: RefCell<Option<Gesture>> = const { RefCell::new(None) };
}

pub(crate) fn watch(
    hwnd: isize,
    button: MouseButton,
    live: &mut Option<Rc<Cell<bool>>>,
) -> Option<oneshot::Receiver<()>> {
    let bit = match button {
        MouseButton::Left => LEFT,
        MouseButton::Right => RIGHT,
        MouseButton::Middle => MIDDLE,
        _ => return None,
    };
    CURRENT.with_borrow_mut(|slot| {
        if let Some(g) = slot.as_mut().filter(|g| g.hwnd == hwnd) {
            if live.as_ref().is_some_and(|token| g.live.ptr_eq(&Rc::downgrade(token))) {
                g.buttons |= bit;
                return None;
            }
        }
        let token = Rc::new(Cell::new(true));
        let (cancelled, rx) = oneshot::channel();
        if let Some(previous) = slot.replace(Gesture {
            hwnd, buttons: bit, releasing: false, live: Rc::downgrade(&token), cancelled,
        }) {
            previous.cancel();
        }
        *live = Some(token);
        Some(rx)
    })
}

pub(super) fn cancel(hwnd: HWND) {
    if let Some(g) = CURRENT.with_borrow_mut(|s| s.take_if(|g| g.hwnd == hwnd as isize)) {
        g.cancel();
    }
}

// False means another button is still tracking this terminal gesture.
pub(super) fn changed(hwnd: HWND, destination: isize) -> bool {
    // ReleaseCapture synchronously sends WM_CAPTURECHANGED with a null
    // destination. A transfer to another HWND always ends the gesture.
    if destination == 0 && CURRENT.with_borrow(|s| {
        s.as_ref().is_some_and(|g| g.hwnd == hwnd as isize && g.releasing)
    }) {
        return false;
    }
    cancel(hwnd);
    true
}

pub(super) fn release(hwnd: HWND, msg: u32, flags: usize, dispatch: impl FnOnce() -> isize) -> isize {
    let bit = match msg {
        WM_LBUTTONUP => LEFT,
        WM_RBUTTONUP => RIGHT,
        WM_MBUTTONUP => MIDDLE,
        _ => 0,
    };
    let remaining = CURRENT.with_borrow_mut(|slot| {
        let g = slot.as_mut().filter(|g| g.hwnd == hwnd as isize)?;
        g.buttons &= !bit;
        if g.buttons == 0 {
            // Final up belongs to GPUI. Leave the token valid so it can
            // finish a selection, follow a link or paste at the release.
            *slot = None;
            return None;
        }
        if flags & g.buttons == 0 || g.releasing {
            return None;
        }
        g.releasing = true;
        Some(g.live.clone())
    });
    let result = dispatch();
    if let Some(token) = remaining {
        let retained = CURRENT.with_borrow_mut(|slot| {
            let Some(g) = slot.as_mut().filter(|g| g.live.ptr_eq(&token)) else { return false };
            g.releasing = false;
            token.upgrade().is_some_and(|live| live.get())
        });
        // GPUI released capture even though another button is still down.
        // Never take it back from a menu or another window.
        if retained && unsafe { GetActiveWindow() == hwnd && GetCapture().is_null() } {
            unsafe { SetCapture(hwnd); }
        }
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn final_up_survives_synchronous_release_capture() {
        let mut live = None;
        let mut cancelled = watch(1, MouseButton::Left, &mut live).unwrap();
        let result = release(1 as HWND, WM_LBUTTONUP, 0, || {
            assert!(changed(1 as HWND, 0));
            17
        });
        assert_eq!(result, 17);
        assert!(live.unwrap().get());
        assert_eq!(cancelled.try_recv(), Err(oneshot::error::TryRecvError::Closed));
    }

    #[test]
    fn chord_survives_gpui_release_but_not_a_transfer_during_dispatch() {
        let mut live = None;
        let mut cancelled = watch(1, MouseButton::Left, &mut live).unwrap();
        assert!(watch(1, MouseButton::Right, &mut live).is_none());
        release(1 as HWND, WM_RBUTTONUP, LEFT, || {
            assert!(!changed(1 as HWND, 0));
            assert!(live.as_ref().unwrap().get());
            assert!(changed(1 as HWND, 2));
            assert!(!live.as_ref().unwrap().get());
            0
        });
        assert!(cancelled.try_recv().is_ok());
    }

    #[test]
    fn late_release_cannot_revive_cancelled_middle_paste_or_cancel_another_window() {
        let mut first = None;
        let mut second = None;
        let mut cancelled = watch(1, MouseButton::Middle, &mut first).unwrap();
        cancel(2 as HWND);
        assert!(first.as_ref().unwrap().get());
        cancel(1 as HWND);
        let _pending = watch(2, MouseButton::Middle, &mut second).unwrap();
        release(1 as HWND, WM_MBUTTONUP, 0, || {
            changed(1 as HWND, 0);
            0
        });
        assert!(!first.unwrap().get());
        assert!(cancelled.try_recv().is_ok());
        assert!(second.unwrap().get());
        cancel(2 as HWND);
    }
}
