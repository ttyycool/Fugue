//! Owned, non-activating windows for tips, tab cards and pane drag images.
//! Only interactive tab preview rows participate in native pointer tracking.
use super::*;
use gpui::{App, WindowHandle, WindowOptions};
use windows_sys::Win32::{
    Foundation::{HWND, POINT, RECT},
    Graphics::Gdi::{
        ClientToScreen, GetMonitorInfoW, MonitorFromWindow, ScreenToClient, MONITORINFO,
        MONITOR_DEFAULTTONEAREST,
    },
    UI::{
        Shell::{DefSubclassProc, RemoveWindowSubclass, SetWindowSubclass},
        WindowsAndMessaging::*,
    },
};

const PAD: f32 = 8.;

pub(in crate::workspace_view) struct Screen {
    hwnd: isize,
    origin: (i32, i32),
    scale: f32,
    display: Option<gpui::DisplayId>,
    pub(in crate::workspace_view) work: [f32; 4],
}

impl Screen {
    pub(in crate::workspace_view) fn read(window: &Window, cx: &App) -> Option<Self> {
        let hwnd = crate::app_icon::native::hwnd(window)?;
        let scale = window.scale_factor();
        let mut origin = POINT { x: 0, y: 0 };
        let mut info: MONITORINFO = unsafe { std::mem::zeroed() };
        info.cbSize = std::mem::size_of_val(&info) as u32;
        unsafe {
            if ClientToScreen(hwnd as _, &mut origin) == 0
                || GetMonitorInfoW(MonitorFromWindow(hwnd as _, MONITOR_DEFAULTTONEAREST), &mut info) == 0
                || IsIconic(hwnd as _) != 0
            {
                return None;
            }
        }
        let work = info.rcWork;
        Some(Self {
            hwnd,
            origin: (origin.x, origin.y),
            scale,
            display: window.display(cx).map(|display| display.id()),
            work: [
                (work.left - origin.x) as f32 / scale,
                (work.top - origin.y) as f32 / scale,
                (work.right - origin.x) as f32 / scale,
                (work.bottom - origin.y) as f32 / scale,
            ],
        })
    }

    pub(super) fn physical_bounds(&self, placement: Placement) -> [i32; 4] {
        let to_pixels = |p: f32| (p * self.scale).round() as i32;
        [
            self.origin.0 + to_pixels(placement.x - PAD),
            self.origin.1 + to_pixels(placement.y - PAD),
            to_pixels(placement.width + 2. * PAD),
            to_pixels(placement.height + 2. * PAD),
        ]
    }

    pub(super) fn frame(
        self,
        tip: Tip,
        theme: ThemeColors,
        placement: Placement,
        alpha: f32,
    ) -> Frame {
        Frame {
            owner: self.hwnd,
            display: self.display,
            rect: self.physical_bounds(placement),
            body: Body::Tip(tip, Placement { x: PAD, y: PAD, ..placement }, theme),
            alpha: (alpha * 255.).round() as u8,
        }
    }
}

impl Screen {
    pub(in crate::workspace_view) fn card(
        self,
        bounds: gpui::Bounds<Pixels>,
        card: tab_preview::DesktopCard,
        alpha: f32,
    ) -> Frame {
        let pad = tab_preview::SHADOW;
        let device = |n: f32| (n * self.scale).round() as i32;
        Frame {
            owner: self.hwnd,
            display: self.display,
            rect: [
                self.origin.0 + device(f32::from(bounds.left()) - pad),
                self.origin.1 + device(f32::from(bounds.top()) - pad),
                device(f32::from(bounds.size.width) + 2. * pad),
                device(f32::from(bounds.size.height) + 2. * pad),
            ],
            body: Body::Preview(card, device(pad)),
            alpha: (alpha * 255.).round() as u8,
        }
    }
}

#[derive(Clone, PartialEq)]
enum Body {
    Tip(Tip, Placement, ThemeColors),
    Preview(tab_preview::DesktopCard, i32),
    Pane(pane_drag::Chip),
}

impl Body {
    fn hit_inset(&self) -> Option<i32> {
        match self {
            Self::Preview(card, pad) if card.accepts_pointer() => Some(*pad),
            _ => None,
        }
    }
}

#[derive(Clone, PartialEq)]
pub(in crate::workspace_view) struct Frame {
    owner: isize,
    display: Option<gpui::DisplayId>,
    rect: [i32; 4],
    body: Body,
    alpha: u8,
}

impl Frame {
    pub(in crate::workspace_view) fn pane(
        window: &Window, pointer: gpui::Point<Pixels>, chip: &pane_drag::Chip, cx: &App,
    ) -> Option<Self> {
        let owner = crate::app_icon::native::hwnd(window)?;
        let (position, scale) = tearoff::native::screen_point(
            owner, pointer.x.into(), pointer.y.into(), window.scale_factor(),
        )?;
        Some(Self {
            owner,
            display: window.display(cx).map(|d| d.id()),
            rect: chip.desktop_rect(position, scale),
            body: Body::Pane(chip.clone()),
            alpha: 255,
        })
    }
}

struct Panel {
    hwnd: isize,
    frame: Frame,
}

impl Render for Panel {
    fn render(&mut self, w: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let root = div().size_full();
        match &self.frame.body {
            Body::Tip(tip, placement, theme) => root.child(draw(tip.clone(), 1., *placement, *theme)),
            Body::Preview(card, _) => root.p(px(tab_preview::SHADOW)).children(card.render(w, cx)),
            Body::Pane(chip) => root.relative().child(chip.desktop_image()),
        }
    }
}

// The surrounding shadow never steals clicks from the workspace. The
// passive subclass underneath still handles WM_MOUSEACTIVATE and sizing.
unsafe extern "system" fn card_hit_test(
    hwnd: HWND, msg: u32, w: usize, l: isize, _: usize, pad: usize,
) -> isize {
    if msg != WM_NCHITTEST {
        return DefSubclassProc(hwnd, msg, w, l);
    }
    let mut point = POINT { x: l as i16 as i32, y: (l >> 16) as i16 as i32 };
    let mut rect: RECT = std::mem::zeroed();
    let pad = pad as i32;
    if ScreenToClient(hwnd, &mut point) != 0 && GetClientRect(hwnd, &mut rect) != 0
        && (pad..rect.right - pad).contains(&point.x)
        && (pad..rect.bottom - pad).contains(&point.y)
    {
        HTCLIENT as isize
    } else {
        HTTRANSPARENT as isize
    }
}

unsafe fn pointer_mode(hwnd: HWND, inset: Option<i32>) -> bool {
    let old = GetWindowLongPtrW(hwnd, GWL_EXSTYLE) as u32;
    let next = if let Some(pad) = inset {
        if SetWindowSubclass(hwnd, Some(card_hit_test), 2, pad as usize) == 0 {
            return false;
        }
        old & !WS_EX_TRANSPARENT
    } else {
        RemoveWindowSubclass(hwnd, Some(card_hit_test), 2);
        old | WS_EX_TRANSPARENT
    };
    if next != old {
        SetWindowLongPtrW(hwnd, GWL_EXSTYLE, next as isize);
    }
    GetWindowLongPtrW(hwnd, GWL_EXSTYLE) as u32 == next
}

#[derive(Clone, Copy)]
struct Surface {
    window: WindowHandle<Panel>,
    hwnd: isize,
}

impl Surface {
    fn open(frame: Frame, cx: &mut App) -> Option<Self> {
        let owner = frame.owner;
        let options = WindowOptions {
            display_id: frame.display,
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
        let window = cx.open_window(options, move |w, cx| {
            let hwnd = crate::app_icon::native::hwnd(w).unwrap_or_default();
            cx.new(|_| Panel { hwnd, frame })
        }).ok()?;
        let hwnd = window.read(cx).ok()?.hwnd;
        if hwnd == 0 || !unsafe { mirrors::configure_passive_popup(hwnd as _, owner) } {
            let _ = window.update(cx, |_, w, _| w.remove_window());
            return None;
        }
        Some(Self { window, hwnd })
    }

    // SetWindowPos can synchronously reenter GPUI. Call outside App::update
    // and release all RefCell guards before publishing the native frame.
    fn position(self, frame: &Frame, moved: bool, changed_input: bool) -> bool {
        let [x, y, width, height] = frame.rect;
        let hwnd = self.hwnd as _;
        unsafe {
            if GetWindow(hwnd, GW_OWNER) as isize != frame.owner
                || IsIconic(frame.owner as _) != 0
                || IsWindowVisible(frame.owner as _) == 0
            {
                return false;
            }
            let first = IsWindowVisible(hwnd) == 0;
            if (first || changed_input) && !pointer_mode(hwnd, frame.body.hit_inset()) {
                return false;
            }
            let flags = SWP_NOACTIVATE | SWP_NOOWNERZORDER
                | if first {
                    SWP_SHOWWINDOW | SWP_FRAMECHANGED
                } else if changed_input {
                    SWP_NOZORDER | SWP_FRAMECHANGED
                } else if moved {
                    SWP_NOZORDER
                } else {
                    SWP_NOZORDER | SWP_NOMOVE | SWP_NOSIZE
                };
            SetLayeredWindowAttributes(hwnd, 0, frame.alpha, LWA_ALPHA) != 0
                && SetWindowPos(hwnd, HWND_TOP, x, y, width, height, flags) != 0
        }
    }

    fn close(self, cx: &mut App) {
        cx.defer(move |cx| {
            let _ = self.window.update(cx, |_, w, _| w.remove_window());
        });
    }
}

#[derive(Default)]
struct Slot {
    requested: Option<Frame>,
    surface: Option<Surface>,
    queued: bool,
    failed: bool,
    generation: u64,
}

#[derive(Clone, Default)]
pub(in crate::workspace_view) struct Bridge(Rc<RefCell<Slot>>);

impl Bridge {
    pub(in crate::workspace_view) fn tracking(&self) -> bool {
        self.0.borrow().requested.as_ref().is_some_and(|frame| frame.body.hit_inset().is_some())
    }

    #[cfg(feature = "visual-tests")]
    pub(in crate::workspace_view) fn hwnd(&self) -> Option<isize> {
        Some(self.0.borrow().surface?.hwnd)
    }

    pub(in crate::workspace_view) fn failed(&self) -> bool {
        self.0.borrow().failed
    }

    // Use the inline fallback for the rest of a failed hover, then retry
    // on the next entry (e.g. after a transient display change).
    pub(in crate::workspace_view) fn end_hover(&self) {
        self.0.borrow_mut().failed = false;
    }

    pub(in crate::workspace_view) fn close(&self, cx: &mut App) {
        let surface = {
            let mut slot = self.0.borrow_mut();
            if slot.surface.is_none() && !slot.queued && slot.requested.is_none() && !slot.failed {
                return;
            }
            slot.requested = None;
            slot.generation = slot.generation.wrapping_add(1);
            slot.queued = false;
            slot.failed = false;
            slot.surface.take()
        };
        if let Some(surface) = surface {
            surface.close(cx);
        }
    }

    pub(in crate::workspace_view) fn request(&self, next: Option<Frame>, cx: &mut Context<FugueWorkspace>) {
        let generation = {
            let mut slot = self.0.borrow_mut();
            if slot.requested == next {
                return;
            }
            slot.requested = next;
            if slot.queued {
                return;
            }
            slot.queued = true;
            slot.generation
        };
        let state = self.0.clone();
        let owner = cx.weak_entity();
        App::spawn(cx, async move |cx| {
            let (request, current) = {
                let mut slot = state.borrow_mut();
                if slot.generation != generation {
                    return;
                }
                slot.queued = false;
                (slot.requested.clone(), slot.surface)
            };
            let Some(frame) = request else {
                state.borrow_mut().surface = None;
                if let Some(surface) = current {
                    let _ = cx.update(|cx| surface.close(cx));
                }
                return;
            };
            let surface = current.or_else(|| {
                cx.update(|cx| Surface::open(frame.clone(), cx)).ok().flatten()
            });
            if state.borrow().generation != generation {
                if let Some(new) = surface.filter(|_| current.is_none()) {
                    let _ = cx.update(|cx| new.close(cx));
                }
                return;
            }
            let shown = surface.is_some_and(|panel| {
                panel.window.update(cx, |view, _, cx| {
                    let moved = view.frame.rect != frame.rect;
                    let input = view.frame.body.hit_inset() != frame.body.hit_inset();
                    if view.frame.body != frame.body || view.frame.display != frame.display {
                        cx.notify();
                    }
                    view.frame = frame.clone();
                    (moved, input)
                }).is_ok_and(|(moved, input)| panel.position(&frame, moved, input))
            });
            if state.borrow().generation != generation {
                if let Some(new) = surface.filter(|_| current.is_none()) {
                    let _ = cx.update(|cx| new.close(cx));
                }
                return;
            }
            if shown {
                state.borrow_mut().surface = surface;
            } else {
                // A platform refusing the popup must not make the tip disappear.
                {
                    let mut slot = state.borrow_mut();
                    slot.failed = true;
                    slot.surface = None;
                    slot.requested = None;
                }
                if let Some(surface) = surface {
                    let _ = cx.update(|cx| surface.close(cx));
                }
                let _ = owner.update(cx, |_, cx| cx.notify());
            }
        }).detach();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn negative_screen_origin_and_shadow_padding_use_owner_dpi() {
        let screen = Screen {
            hwnd: 1,
            origin: (-1740, -150),
            scale: 1.5,
            display: None,
            work: [-120., -40., 1160., 660.],
        };
        let placement = Placement { x: -32., y: 18., width: 114., height: 28., truncated: false };
        assert_eq!(screen.physical_bounds(placement), [-1800, -135, 195, 66]);
    }
}
