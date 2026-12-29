//! The lifted tab must travel across the desktop without ever taking the
//! pointer capture from its source. Only allocate a native surface when a
//! card crosses the client edge. Reuse it until this gesture is released.
use super::*;
use gpui::{App, WindowHandle, WindowOptions};
use windows_sys::Win32::{
    Foundation::HWND,
    UI::{
        Shell::{DefSubclassProc, SetWindowSubclass},
        WindowsAndMessaging::*,
    },
};

const PAD: f32 = 20.;

#[derive(Clone, Copy)]
struct Frame {
    center: (i32, i32),
    scale: f32,
    card: Card,
    alpha: f32,
}

impl Frame {
    fn bounds(self) -> (i32, i32, i32, i32) {
        let extent = |n: f32| ((n + 2. * PAD) * self.scale).round() as i32;
        let w = extent(self.card.w);
        let h = extent(self.card.card_height);
        (self.center.0 - w / 2, self.center.1 - h / 2, w, h)
    }
}

fn outside(center: (f32, f32), card: (f32, f32), viewport: (f32, f32)) -> bool {
    center.0 - card.0 * 0.5 < 0.
        || center.0 + card.0 * 0.5 > viewport.0
        || center.1 - card.1 * 0.5 < 0.
        || center.1 + card.1 * 0.5 > viewport.1
}

#[derive(Default, Clone)]
pub(super) struct Bridge {
    panel: Option<WindowHandle<Panel>>,
    pending: Option<(isize, Frame)>,
    showing: bool,
    failed: bool,
}

impl Bridge {
    #[cfg(feature = "visual-tests")]
    pub(in crate::workspace_view) fn hwnd(&self, cx: &App) -> Option<isize> {
        Some(self.panel?.read(cx).ok()?.hwnd)
    }

    pub(super) fn visible(&self) -> bool {
        self.showing
    }

    pub(super) fn close(&mut self, cx: &mut App) {
        self.pending = None;
        self.showing = false;
        if let Some(handle) = self.panel.take() {
            cx.defer(move |cx| dismiss(handle, cx));
        }
    }

    // Several paints can precede the next native update. Keep just the
    // newest frame, or discard it when the card comes back inside.
    fn stage(&mut self, frame: Option<(isize, Frame)>) -> bool {
        let schedule = self.pending.is_none() && frame.is_some();
        self.pending = frame;
        schedule
    }

    pub(super) fn follow(
        &mut self,
        window: &Window,
        cx: &mut Context<TabDrag>,
        center: gpui::Point<Pixels>,
        card: Card,
        alpha: f32,
    ) -> bool {
        if self.failed {
            return false;
        }
        let size = window.viewport_size();
        let logical = (f32::from(center.x), f32::from(center.y));
        let over = outside(
            logical,
            (card.w, card.card_height),
            (size.width.into(), size.height.into()),
        );
        let next = if over {
            crate::app_icon::native::hwnd(window).and_then(|owner| {
                let (center, scale) = tearoff::native::screen_point(
                    owner, logical.0, logical.1, window.scale_factor(),
                )?;
                Some((owner, Frame { center, scale, card, alpha }))
            })
        } else {
            None
        };
        let schedule = self.stage(next);
        if next.is_none() {
            if self.showing {
                self.showing = false;
                if let Some(panel) = self.panel {
                    App::spawn(cx, async move |cx| {
                        if let Ok(Some(hwnd)) = panel.update(cx, |p, _, cx| {
                            let drag = p.drag.upgrade()?;
                            (!drag.read(cx).panel.showing).then_some(p.hwnd)
                        }) {
                            unsafe {
                                SetWindowPos(
                                    hwnd as _,
                                    HWND_TOP,
                                    0,
                                    0,
                                    0,
                                    0,
                                    SWP_HIDEWINDOW
                                        | SWP_NOACTIVATE
                                        | SWP_NOZORDER
                                        | SWP_NOSIZE
                                        | SWP_NOMOVE
                                        | SWP_NOOWNERZORDER,
                                );
                            }
                        }
                    })
                    .detach();
                }
            }
            return false;
        }
        if !schedule {
            return self.showing;
        }
        let entity = cx.weak_entity();
        // Opening a GPUI window draws the global drag synchronously. Wait
        // until the source has finished rendering and returned its entity.
        // Win32 synchronously sends move and size notifications while
        // positioning. Run outside App::update so GPUI can service them.
        App::spawn(cx, async move |cx| {
            let Ok(Some((drag, existing, panel, frame))) = cx.update(|cx| {
                let drag = entity.upgrade()?;
                let (owner, frame) = drag.update(cx, |d, _| d.panel.pending.take())?;
                let source = drag.read(cx).owner.upgrade()?;
                let view = source.read(cx);
                if view.tab_drag.preview.as_ref() != Some(&drag)
                    && !view.retiring_tab.as_ref().is_some_and(|card| card.preview == drag)
                {
                    return None;
                }
                let existing = drag.read(cx).panel.panel;
                let panel = existing.or_else(|| open(owner, entity, frame, cx));
                Some((drag, existing, panel, frame))
            }) else {
                return;
            };
            let shown = panel.is_some_and(|h| {
                h.update(cx, |p, _, cx| {
                    p.frame = frame;
                    cx.notify();
                    p.hwnd
                })
                .is_ok_and(|hwnd| unsafe { position(hwnd, frame) })
            });
            if existing.is_none() || !shown {
                let _ = drag.update(cx, |d, cx| {
                    d.panel.panel = if shown { panel } else { None };
                    d.panel.failed = !shown;
                    d.panel.showing = shown;
                    cx.notify();
                });
                if !shown {
                    if let Some(handle) = panel {
                        let _ = handle.update(cx, |_, w, _| w.remove_window());
                    }
                }
            }
        })
        .detach();
        self.showing = self.panel.is_some();
        self.showing
    }
}

fn dismiss(panel: WindowHandle<Panel>, cx: &mut App) {
    let _ = panel.update(cx, |_, w, _| w.remove_window());
}

struct Panel {
    hwnd: isize,
    drag: gpui::WeakEntity<TabDrag>,
    frame: Frame,
}

impl Render for Panel {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let Some(entity) = self.drag.upgrade() else {
            return div();
        };
        let drag = entity.read(cx);
        let Some(view) = drag.owner.upgrade() else {
            return div();
        };
        let owner = view.read(cx);
        let retiring = owner.retiring_tab.as_ref().filter(|r| r.preview == entity);
        if retiring.is_none() && !owner.tab_drag.hidden(drag.tab) {
            return div();
        }
        let card = self.frame.card;
        let shift = gpui::point(
            px(PAD + (card.w - drag.width) * 0.5),
            px(PAD + (card.card_height - drag.height) * 0.5),
        );
        div()
            .size_full()
            .child(drag.card(owner, card, shift, retiring))
    }
}

fn open(
    owner: isize,
    drag: gpui::WeakEntity<TabDrag>,
    frame: Frame,
    cx: &mut App,
) -> Option<WindowHandle<Panel>> {
    let options = WindowOptions {
        kind: gpui::WindowKind::PopUp,
        window_background: gpui::WindowBackgroundAppearance::Transparent,
        titlebar: None,
        show: false,
        focus: false,
        is_movable: false,
        is_minimizable: false,
        is_resizable: false,
        ..Default::default()
    };
    let handle = cx
        .open_window(options, move |w, cx| {
            let hwnd = crate::app_icon::native::hwnd(w).unwrap_or_default();
            cx.new(|_| Panel { hwnd, drag, frame })
        })
        .ok()?;
    let hwnd = handle.read(cx).ok()?.hwnd;
    if hwnd != 0 && unsafe { configure(hwnd as _, owner) } {
        Some(handle)
    } else {
        dismiss(handle, cx);
        None
    }
}

// A borderless popup has no GPUI resize insets. Let its owner keep the
// capture, including while the card straddles two other desktop windows.
unsafe extern "system" fn borderless(
    hwnd: HWND,
    msg: u32,
    w: usize,
    l: isize,
    _: usize,
    _: usize,
) -> isize {
    match msg {
        WM_NCHITTEST => HTTRANSPARENT as isize,
        WM_MOUSEACTIVATE => MA_NOACTIVATE as isize,
        WM_NCCALCSIZE => 0,
        _ => DefSubclassProc(hwnd, msg, w, l),
    }
}

pub(in crate::workspace_view) unsafe fn configure(hwnd: HWND, owner: isize) -> bool {
    if SetWindowSubclass(hwnd, Some(borderless), 1, 0) == 0 {
        return false;
    }
    SetWindowLongPtrW(hwnd, GWL_STYLE, WS_POPUP as isize);
    SetWindowLongPtrW(hwnd, GWLP_HWNDPARENT, owner);
    let flags = WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_TRANSPARENT | WS_EX_LAYERED;
    SetWindowLongPtrW(
        hwnd,
        GWL_EXSTYLE,
        GetWindowLongPtrW(hwnd, GWL_EXSTYLE) | flags as isize,
    );
    GetWindow(hwnd, GW_OWNER) as isize == owner
        && GetWindowLongPtrW(hwnd, GWL_EXSTYLE) as u32 & flags == flags
}

unsafe fn position(handle: isize, frame: Frame) -> bool {
    let hwnd = handle as HWND;
    let (x, y, w, h) = frame.bounds();
    let alpha = (255. * frame.alpha).round() as u8;
    let flags = SWP_NOACTIVATE
        | SWP_NOOWNERZORDER
        | if IsWindowVisible(hwnd) == 0 {
            SWP_FRAMECHANGED | SWP_SHOWWINDOW
        } else {
            SWP_NOZORDER
        };
    SetLayeredWindowAttributes(hwnd, 0, alpha, LWA_ALPHA) != 0
        && SetWindowPos(hwnd, HWND_TOP, x, y, w, h, flags) != 0
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn use_panel_at_either_axis_only_if_pixels_would_be_lost() {
        let over = |x, y| outside((x, y), (310., 200.), (1280., 800.));
        assert!(!over(155., 100.) && !over(1125., 700.));
        assert!(over(154., 300.) && over(1126., 300.) && over(640., 99.) && over(640., 701.));
    }
    #[test]
    fn returning_before_native_paint_cancels_a_pending_panel() {
        let mut bridge = Bridge::default();
        let frame = Frame {
            center: (1510, 320), scale: 1., alpha: 1.,
            card: Card {
                compact: false, w: 310., card_height: 200., t: 1., motion: Motion::Snappy,
            },
        };
        assert!(bridge.stage(Some((1, frame))));
        let next = Frame { center: (-250, 180), scale: 1.5, ..frame };
        assert!(!bridge.stage(Some((1, next))));
        assert_eq!(bridge.pending.unwrap().1.bounds(), next.bounds());
        assert!(!bridge.stage(None));
        assert!(bridge.pending.is_none());
        assert!(bridge.stage(Some((1, frame))));
    }

    #[test]
    fn signed_monitor_center_and_shadow_padding_scale_together() {
        let f = Frame {
            center: (-520, 91),
            scale: 1.5,
            alpha: 1.,
            card: Card {
                compact: true,
                w: 310.,
                card_height: 200.,
                t: 1.,
                motion: Motion::Natural,
            },
        };
        assert_eq!(f.bounds(), (-782, -89, 525, 360));
    }
}
