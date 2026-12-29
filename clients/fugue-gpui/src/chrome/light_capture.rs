//! A single Windows UI thread has at most one captured window. GPUI releases
//! capture on *any* button-up, even if the primary button is still held.
//! Preserve a light, tab or pane press through a chord, but cancel it on capture
//! transfer, system menus, or an interrupted pointer sequence.
use super::tiles::Menu;
use std::{
    cell::{Cell, RefCell},
    rc::{Rc, Weak},
};
use tokio::sync::oneshot;
use windows_sys::Win32::{Foundation::HWND, UI::Input::KeyboardAndMouse::GetCapture};

type Press = Cell<Option<&'static str>>;

struct Tracking {
    hwnd: isize,
    pressed: Weak<Press>,
    // Shared by a drag from green and a direct press on a layout item.
    // The native callback must invalidate the press before GPUI redraws.
    live: Weak<Cell<bool>>,
    redraw: oneshot::Sender<()>,
}

impl Tracking {
    fn cancel(self) {
        let button = self.pressed.upgrade().and_then(|p| p.take());
        let menu = self.live.upgrade().is_some_and(|token| token.replace(false));
        if button.is_some() || menu {
            let _ = self.redraw.send(());
        }
    }
}

struct DragCapture {
    hwnd: isize,
    live: Weak<Cell<bool>>,
    cancelled: oneshot::Sender<()>,
}

impl DragCapture {
    fn cancel(self) {
        if let Some(live) = self.live.upgrade() {
            live.set(false);
            let _ = self.cancelled.send(());
        }
    }
}

// A drag that started outside the lights can suppress rollover and pin the
// fullscreen bar. Observe capture loss without claiming the underlying drag.
type RolloverButton = Cell<Option<gpui::MouseButton>>;

struct Rollover {
    hwnd: isize,
    button: Weak<RolloverButton>,
    refresh: oneshot::Sender<()>,
}

thread_local! {
    static ROLLOVER: RefCell<Option<Rollover>> = const { RefCell::new(None) };
    static CURRENT: RefCell<Option<Tracking>> = const { RefCell::new(None) };
    static DRAG: RefCell<Option<DragCapture>> = const { RefCell::new(None) };
    // A hover menu has no mouse capture. Track it separately so an ordinary
    // button-up or crossing the gap to the menu does not dismiss it.
    static GREEN: RefCell<Option<DragCapture>> = const { RefCell::new(None) };
}

fn observe_rollover(hwnd: isize, button: &Rc<RolloverButton>) -> oneshot::Receiver<()> {
    let (refresh, rx) = oneshot::channel();
    ROLLOVER.with_borrow_mut(|slot| {
        *slot = Some(Rollover { hwnd, button: Rc::downgrade(button), refresh });
    });
    rx
}

pub(super) fn watch_rollover(button: &Rc<RolloverButton>, w: &gpui::Window, cx: &mut gpui::App) {
    let Some(hwnd) = crate::app_icon::native::hwnd(w) else { return };
    let rx = observe_rollover(hwnd, button);
    let handle = w.window_handle();
    cx.spawn(async move |cx| {
        if rx.await.is_ok() {
            let _ = handle.update(cx, |_, w, _| w.refresh());
        }
    }).detach();
}

pub(super) fn cancel_rollover(hwnd: HWND) {
    let watch = ROLLOVER.with_borrow_mut(|s| s.take_if(|r| r.hwnd == hwnd as isize));
    if let Some(watch) = watch {
        // Clear synchronously so a deferred repaint cannot cancel a new press.
        if watch.button.upgrade().is_some_and(|button| button.take().is_some()) {
            let _ = watch.refresh.send(());
        }
    }
}

pub(super) fn watch_green(hwnd: isize, live: &Rc<Cell<bool>>) -> oneshot::Receiver<()> {
    let (cancelled, rx) = oneshot::channel();
    let previous = GREEN.with_borrow_mut(|slot| {
        slot.replace(DragCapture { hwnd, live: Rc::downgrade(live), cancelled })
    });
    if let Some(previous) = previous {
        previous.cancel();
    }
    rx
}

pub(super) fn cancel_green(hwnd: HWND) {
    if let Some(dwell) = GREEN.with_borrow_mut(|slot| slot.take_if(|d| d.hwnd == hwnd as isize)) {
        dwell.cancel();
    }
}

// Invalidate the source synchronously before a late WM_LBUTTONUP can
// commit a tab reorder or pane drop. Preview cleanup waits for GPUI.
pub(crate) fn capture_drag(hwnd: isize, live: &Rc<Cell<bool>>) -> oneshot::Receiver<()> {
    let (cancelled, rx) = oneshot::channel();
    let previous = DRAG.with_borrow_mut(|slot| {
        slot.replace(DragCapture { hwnd, live: Rc::downgrade(live), cancelled })
    });
    // A new press can be delivered in another window before the original
    // owner sees WM_CAPTURECHANGED. Never leave two live sources.
    if let Some(previous) = previous {
        previous.cancel();
    }
    rx
}

fn take_drag(hwnd: HWND) -> Option<DragCapture> {
    DRAG.with_borrow_mut(|slot| slot.take_if(|drag| drag.hwnd == hwnd as isize))
}

fn drag_armed(hwnd: HWND) -> bool {
    DRAG.with_borrow(|slot| slot.as_ref().is_some_and(|drag| {
        drag.hwnd == hwnd as isize && drag.live.upgrade().is_some_and(|live| live.get())
    }))
}

pub(super) fn track(pressed: Option<&Rc<Press>>, tiles: &Menu, w: &gpui::Window, cx: &mut gpui::App) {
    let Some(hwnd) = crate::app_icon::native::hwnd(w) else {
        return;
    };
    let (redraw, cancelled) = oneshot::channel();
    let live = tiles.begin_capture();
    let previous = CURRENT.with_borrow_mut(|slot| {
        slot.replace(Tracking {
            hwnd,
            pressed: pressed.map(Rc::downgrade).unwrap_or_default(),
            live: Rc::downgrade(&live),
            redraw,
        })
    });
    if let Some(previous) = previous.filter(|p| p.hwnd != hwnd) {
        previous.cancel();
    }
    // No GPUI or menu callbacks inside the native procedure. A normal
    // release drops the sender and needs no extra redraw.
    let handle = w.window_handle();
    let tiles = tiles.clone();
    let weak = Rc::downgrade(&live);
    cx.spawn(async move |cx| {
        if cancelled.await.is_ok() {
            let _ = handle.update(cx, |_, w, _| {
                // A new gesture or keyboard interaction may already own
                // the menu. A delayed reset belongs only to its own press.
                if weak.upgrade().is_some_and(|token| !token.get()) {
                    tiles.reset();
                }
                w.refresh();
            });
        }
    })
    .detach();
}

fn take(hwnd: HWND) -> Option<Tracking> {
    CURRENT.with_borrow_mut(|slot| slot.take_if(|tracking| tracking.hwnd == hwnd as isize))
}

pub(super) fn released(hwnd: HWND) {
    // GPUI still needs the source button to process the matched release.
    drop(take_drag(hwnd));
    drop(take(hwnd));
}

pub(super) fn cancel(hwnd: HWND) {
    if let Some(drag) = take_drag(hwnd) {
        drag.cancel();
    }
    cancel_light(hwnd);
}

pub(super) fn cancel_light(hwnd: HWND) {
    if let Some(tracking) = take(hwnd) {
        tracking.cancel();
    }
}

pub(super) fn owns_chord(hwnd: HWND, flags: usize) -> bool {
    flags & 1 != 0 && unsafe { GetCapture() } == hwnd && (armed(hwnd) || drag_armed(hwnd))
}

fn armed(hwnd: HWND) -> bool {
    CURRENT.with_borrow(|slot| {
        slot.as_ref().is_some_and(|tracking| {
            tracking.hwnd == hwnd as isize
                && (tracking.pressed.upgrade().is_some_and(|p| p.get().is_some())
                    || tracking.live.upgrade().is_some_and(|token| token.get()))
        })
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cancelling_rollover_releases_the_bar_but_never_owns_or_ends_the_drag() {
        use gpui::MouseButton;
        let hwnd = 1usize as HWND;
        let button = Rc::new(Cell::new(Some(MouseButton::Left)));
        let drag = Rc::new(Cell::new(true));
        let _drag_rx = capture_drag(1, &drag);
        let mut rx = observe_rollover(1, &button);
        cancel_rollover(2usize as HWND);
        assert_eq!(button.get(), Some(MouseButton::Left));
        cancel_rollover(hwnd);
        assert_eq!(button.get(), None);
        assert!(drag_armed(hwnd));
        button.set(Some(MouseButton::Right));
        assert!(rx.try_recv().is_ok());
        assert_eq!(button.get(), Some(MouseButton::Right));
        released(hwnd);
        assert!(!armed(hwnd) && !drag_armed(hwnd));
        let mut rx = observe_rollover(1, &button);
        button.set(None);
        cancel_rollover(hwnd);
        assert!(rx.try_recv().is_err());
    }

    #[test]
    fn pane_press_in_another_window_invalidates_the_previous_drag_only() {
        let tab = Rc::new(Cell::new(true));
        let mut cancelled = capture_drag(1, &tab);
        let pane = Rc::new(Cell::new(true));
        let mut second = capture_drag(2, &pane);
        assert!(!tab.get());
        assert!(cancelled.try_recv().is_ok());
        cancel(1usize as HWND);
        assert!(pane.get() && drag_armed(2usize as HWND));
        released(2usize as HWND);
        assert!(pane.get() && second.try_recv().is_err());
    }

    #[test]
    fn tab_capture_transfer_disarms_before_the_deferred_cleanup() {
        let hwnd = 1usize as HWND;
        let live = Rc::new(Cell::new(true));
        let mut rx = capture_drag(1, &live);
        cancel(2usize as HWND);
        assert!(drag_armed(hwnd));
        cancel(hwnd);
        assert!(!live.get() && !drag_armed(hwnd));
        assert!(rx.try_recv().is_ok());

        let next = Rc::new(Cell::new(true));
        let mut released_rx = capture_drag(1, &next);
        released(hwnd);
        cancel(hwnd);
        assert!(next.get() && !drag_armed(hwnd));
        assert!(released_rx.try_recv().is_err());
        let _cancelled = capture_drag(1, &next);
        drop(next);
        assert!(!drag_armed(hwnd));
        cancel(hwnd);
    }

    #[test]
    fn menu_capture_invalidates_the_target_before_the_ui_callback() {
        let hwnd = 1usize as HWND;
        for release in [true, false] {
            let menu = Menu::default();
            let live = menu.begin_capture();
            let (redraw, mut rx) = oneshot::channel();
            CURRENT.with_borrow_mut(|slot| {
                *slot = Some(Tracking {
                    hwnd: 1,
                    pressed: Weak::new(),
                    live: Rc::downgrade(&live),
                    redraw,
                })
            });
            assert!(armed(hwnd));
            cancel(2usize as HWND);
            assert!(live.get() && armed(hwnd));
            if release {
                released(hwnd);
            }
            cancel(hwnd);
            assert_eq!(live.get(), release);
            assert_eq!(rx.try_recv().is_ok(), !release);
            assert!(!armed(hwnd));
        }
    }

    #[test]
    fn frame_changes_disarm_lights_without_cancelling_tab_capture() {
        let hwnd = 1usize as HWND;
        let live = Rc::new(Cell::new(true));
        let mut drag = capture_drag(1, &live);
        let pressed = Rc::new(Cell::new(Some("zoom")));
        let (redraw, mut rx) = oneshot::channel();
        CURRENT.with_borrow_mut(|slot| {
            *slot = Some(Tracking {
                hwnd: 1,
                pressed: Rc::downgrade(&pressed),
                live: Weak::new(),
                redraw,
            });
        });
        cancel_light(2usize as HWND);
        assert!(armed(hwnd));
        cancel_light(hwnd);
        assert_eq!(pressed.get(), None);
        assert!(rx.try_recv().is_ok());
        assert!(drag_armed(hwnd) && drag.try_recv().is_err());
        released(hwnd);
    }

    #[test]
    fn only_an_actual_primary_release_preserves_the_click() {
        let hwnd = 1usize as HWND;
        for release in [false, true] {
            let pressed = Rc::new(Cell::new(Some("close")));
            let (redraw, mut rx) = oneshot::channel();
            CURRENT.with_borrow_mut(|slot| {
                *slot = Some(Tracking {
                    hwnd: 1,
                    pressed: Rc::downgrade(&pressed),
                    live: Weak::new(),
                    redraw,
                })
            });
            cancel(2usize as HWND);
            assert!(armed(hwnd));
            assert!(!armed(2usize as HWND));
            if release {
                released(hwnd);
            }
            // WM_CAPTURECHANGED follows a normal release but can also
            // arrive on its own when a different window takes capture.
            cancel(hwnd);
            assert!(!armed(hwnd));
            assert_eq!(pressed.get().is_some(), release);
            assert_eq!(rx.try_recv().is_ok(), !release);
        }
    }
}
