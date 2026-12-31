//! Window silhouettes and native resize handles for custom frames.
use std::{cell::RefCell, collections::HashMap};
use windows_sys::Win32::{
    Foundation::{HWND, POINT, RECT},
    Graphics::Gdi::*,
    UI::{HiDpi::GetDpiForWindow, WindowsAndMessaging::*},
};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum Profile {
    Workspace,
    Settings,
}

impl Profile {
    // The 50% alpha boundary in logical points, from the top tangent to
    // the diagonal. Reflecting this short polyline gives the left half too.
    // Use the same curve for the window region and its resize handles.
    fn inset(self, row: i32, dpi: u32) -> i32 {
        let arc: &[(f64, f64)] = match self {
            Self::Workspace => &[
                (0.00, 20.50),
                (0.25, 15.56),
                (0.50, 13.28),
                (0.75, 11.91),
                (1.25, 10.11),
                (1.50, 9.40),
                (2.25, 7.87),
                (2.50, 7.42),
                (3.25, 6.34),
                (3.75, 5.71),
                (4.69, 4.69),
            ],
            Self::Settings => &[
                (0.00, 40.00),
                (0.25, 31.53),
                (0.50, 24.72),
                (1.00, 20.98),
                (1.50, 18.65),
                (2.50, 15.40),
                (4.00, 12.39),
                (5.00, 10.93),
                (6.75, 8.68),
                (7.71, 7.71),
            ],
        };
        let scale = f64::from(dpi) / 96.;
        let y = (f64::from(row) + 0.5) / scale;
        let reflect = y > arc[arc.len() - 1].0;
        for pair in arc.windows(2) {
            let [(a, b), (c, d)] = [pair[0], pair[1]];
            let (y0, x0, y1, x1) = if reflect { (d, c, b, a) } else { (a, b, c, d) };
            if y >= y0 && y <= y1 {
                let x = x0 + (x1 - x0) * ((y - y0) / (y1 - y0));
                return (x * scale).round() as i32;
            }
        }
        0
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
struct Shape {
    profile: Profile,
    dpi: u32,
    outer: (i32, i32),
    client: (i32, i32, i32, i32),
}

impl Shape {
    unsafe fn read(hwnd: HWND, profile: Profile) -> Option<Self> {
        let mut outer: RECT = std::mem::zeroed();
        let mut client: RECT = std::mem::zeroed();
        let mut origin = POINT { x: 0, y: 0 };
        if GetWindowRect(hwnd, &mut outer) == 0
            || GetClientRect(hwnd, &mut client) == 0
            || ClientToScreen(hwnd, &mut origin) == 0
        {
            return None;
        }
        let dpi = GetDpiForWindow(hwnd);
        let left = origin.x - outer.left;
        let top = origin.y - outer.top;
        let right = left + client.right;
        let bottom = top + client.bottom;
        let outer = (outer.right - outer.left, outer.bottom - outer.top);
        (dpi > 0
            && left >= 0
            && top >= 0
            && right <= outer.0
            && bottom <= outer.1
            && client.right > 0
            && client.bottom > 0)
            .then_some(Self {
                profile,
                dpi,
                outer,
                client: (left, top, right, bottom),
            })
    }

    unsafe fn region(self) -> HRGN {
        // Trace a single, closed silhouette in window coordinates. Cutting
        // holes out of the client leaves the non-client sizing strips joined
        // to the outer rectangle. DWM can expose those strips while moving.
        let (l, t, r, b) = self.client;
        let mut edge = Vec::new();
        for row in 0..(b - t) / 2 {
            let inset = self.profile.inset(row, self.dpi).min((r - l) / 2);
            if inset == 0 {
                break;
            }
            edge.push(inset);
        }
        let mut points = Vec::with_capacity(8 * edge.len() + 4);
        for (x, y, sx, sy, reverse) in [
            (l, t, 1, 1, false),
            (l, b, 1, -1, true),
            (r, b, -1, -1, false),
            (r, t, -1, 1, true),
        ] {
            let start = points.len();
            for (row, inset) in edge.iter().enumerate() {
                let x = x + sx * inset;
                let y = y + sy * row as i32;
                points.push(POINT { x, y });
                points.push(POINT { x, y: y + sy });
            }
            points.push(POINT {
                x,
                y: y + sy * edge.len() as i32,
            });
            if reverse {
                points[start..].reverse();
            }
        }
        CreatePolygonRgn(points.as_ptr(), points.len() as i32, WINDING)
    }

    fn resize_edge(self, x: i32, y: i32) -> Option<isize> {
        let (l, t, r, b) = self.client;
        let (right, bottom) = (r - l - 1 - x, b - t - 1 - y);
        let (dx, dy) = (x.min(right), y.min(bottom));
        if dx < 0 || dy < 0 {
            return None;
        }
        let px = |logical: i32| (logical * self.dpi as i32 + 48) / 96;
        let grip = px(5).max(1);
        if dx < px(18) && dy < px(18) {
            // Follow the curve rather than trying to grab the missing
            // square corner. The lights' nearest edge is 16 pt away.
            let outer = self.profile.inset(dy, self.dpi);
            if dx < outer {
                return None;
            }
            if dx < grip || dy < grip || dx < self.profile.inset(dy - grip, self.dpi) + grip {
                return Some(match (x <= right, y <= bottom) {
                    (true, true) => HTTOPLEFT,
                    (true, false) => HTBOTTOMLEFT,
                    (false, true) => HTTOPRIGHT,
                    (false, false) => HTBOTTOMRIGHT,
                } as isize);
            }
        }
        if dx < grip {
            return Some(if x <= right { HTLEFT } else { HTRIGHT } as isize);
        }
        if dy < grip {
            return Some(if y <= bottom { HTTOP } else { HTBOTTOM } as isize);
        }
        None
    }
}

// Keep the requested profile through native minimize/zoom transitions,
// including a rapid maximize and restore between two GPUI paint events.
#[derive(Clone, Copy)]
struct Mask {
    profile: Profile,
    applied: Option<Shape>,
    edge_to_edge: bool,
}

thread_local! {
    static MASKS: RefCell<HashMap<HWND, Mask>> = RefCell::new(HashMap::new());
}

pub(super) fn forget(hwnd: HWND) {
    unsafe {
        KillTimer(hwnd, SHADOW_TIMER);
    }
    MASKS.with_borrow_mut(|m| m.remove(&hwnd));
}

pub(super) fn resize(hwnd: HWND) {
    if let Some(mask) = MASKS.with_borrow(|m| m.get(&hwnd).copied()) {
        update(hwnd, Some(mask.profile));
    }
}

fn windowed(hwnd: HWND) -> bool {
    unsafe {
        IsIconic(hwnd) == 0
            && IsZoomed(hwnd) == 0
            && GetWindowLongW(hwnd, GWL_STYLE) as u32 & WS_THICKFRAME != 0
    }
}

pub(super) fn edge_to_edge(hwnd: HWND) -> bool {
    MASKS.with_borrow(|m| m.get(&hwnd).is_some_and(|mask| mask.edge_to_edge)) && windowed(hwnd)
}

pub(super) fn update(hwnd: HWND, profile: Option<Profile>) {
    unsafe {
        let mask = MASKS.with_borrow(|m| m.get(&hwnd).copied());
        let previous = mask.and_then(|mask| mask.applied);
        let next = profile
            .filter(|_| windowed(hwnd))
            .and_then(|profile| Shape::read(hwnd, profile));
        if previous == next && next.is_some() {
            return;
        }
        let region = next.map_or(std::ptr::null_mut(), |shape| shape.region());
        // SetWindowRgn can synchronously deliver another WM_SIZE. Publish the
        // geometry first, and never hold the map borrow across a Win32 call.
        if let Some(profile) = profile {
            let applied = next.filter(|_| !region.is_null());
            let mask = Mask {
                profile,
                applied,
                edge_to_edge: mask.is_some_and(|mask| mask.edge_to_edge),
            };
            MASKS.with_borrow_mut(|m| m.insert(hwnd, mask));
        } else {
            forget(hwnd);
        }
        if previous.is_none() && region.is_null() {
            return;
        }
        // Windows assumes ownership only on success. A failed resize must
        // not leave a smaller, stale region covering the newly exposed area.
        if SetWindowRgn(hwnd, region, 1) == 0 {
            forget(hwnd);
            if !region.is_null() {
                DeleteObject(region);
                SetWindowRgn(hwnd, std::ptr::null_mut(), 1);
            }
        }
        if region.is_null() {
            sync_shadow(hwnd);
        } else {
            request_shadow(hwnd);
        }
    }
}

// Keep the resize handles inside the visible contour. The system still
// performs the native tracking, constraints, and snap gestures.
pub(super) fn resize_edge(hwnd: HWND, x: i32, y: i32) -> Option<isize> {
    MASKS.with_borrow(|m| m.get(&hwnd)?.applied?.resize_edge(x, y))
}

pub(super) fn visible_frame(hwnd: HWND, outer: RECT) -> Option<RECT> {
    let shape = MASKS.with_borrow(|m| m.get(&hwnd).and_then(|mask| mask.applied))?;
    let (left, top, right, bottom) = shape.client;
    Some(RECT {
        left: outer.left + left,
        top: outer.top + top,
        right: outer.left + right,
        bottom: outer.top + bottom,
    })
}

pub(super) const SHADOW_TIMER: usize = 0x4655_4752;

pub(super) fn request_shadow(hwnd: HWND) {
    // Windows reevaluates non-client rendering as it shows and resizes a
    // shaped HWND. Coalesce requests until DWM has presented the new frame.
    if MASKS.with_borrow(|m| m.get(&hwnd).is_some_and(|mask| mask.applied.is_some())) {
        unsafe {
            SetTimer(hwnd, SHADOW_TIMER, 16, None);
        }
    }
}

// A region clips the pixels but DWM can still composite a translucent rim
// around the original HWND. Once GPUI has placed the window, fit the HWND
// to the existing client in screen coordinates. Do this outside paint:
// SetWindowPos can synchronously deliver WM_NCCALCSIZE and WM_SIZE.
unsafe fn fit_client(hwnd: HWND) {
    let Some(mask) = MASKS.with_borrow(|m| m.get(&hwnd).copied()) else {
        return;
    };
    if mask.edge_to_edge || mask.applied.is_none() || !windowed(hwnd) {
        return;
    }
    let mut origin = POINT { x: 0, y: 0 };
    let mut client: RECT = std::mem::zeroed();
    if ClientToScreen(hwnd, &mut origin) == 0
        || GetClientRect(hwnd, &mut client) == 0
        || client.right <= 0
        || client.bottom <= 0
    {
        return;
    }
    let enable = |value| {
        MASKS.with_borrow_mut(|m| {
            if let Some(mask) = m.get_mut(&hwnd) {
                mask.edge_to_edge = value;
            }
        });
    };
    enable(true);
    if SetWindowPos(
        hwnd,
        std::ptr::null_mut(),
        origin.x,
        origin.y,
        client.right,
        client.bottom,
        SWP_FRAMECHANGED | SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOOWNERZORDER,
    ) == 0
    {
        enable(false);
    }
}

pub(super) fn sync_shadow(hwnd: HWND) {
    unsafe {
        KillTimer(hwnd, SHADOW_TIMER);
        fit_client(hwnd);
    }
    use windows_sys::Win32::Graphics::Dwm::*;
    let shaped = MASKS.with_borrow(|m| m.get(&hwnd).is_some_and(|mask| mask.applied.is_some()));
    let set = |policy: i32| unsafe {
        DwmSetWindowAttribute(
            hwnd,
            DWMWA_NCRENDERING_POLICY as u32,
            std::ptr::from_ref(&policy).cast(),
            std::mem::size_of_val(&policy) as u32,
        )
    };
    // DWM caches the *requested* policy across a region replacement even
    // though it has stopped rendering the non-client edge. Repeating ENABLED
    // alone is a no-op. Reset first and restore before the next composition.
    set(DWMNCRP_USEWINDOWSTYLE);
    if shaped {
        set(DWMNCRP_ENABLED);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn silhouettes_follow_the_mac_alpha_contours() {
        for (profile, file) in [
            (Profile::Workspace, "main-light.png"),
            (Profile::Workspace, "main-dark.png"),
            (Profile::Settings, "settings-interface.png"),
        ] {
            let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("../macos/Tests/Regression/baselines")
                .join(file);
            let image = image::open(path).unwrap().into_rgba8();
            for dpi in [96, 192] {
                let block = 192 / dpi;
                for y in 0..(44 * dpi / 96) {
                    let inset = profile.inset(y as i32, dpi);
                    for x in 0..(44 * dpi / 96) {
                        for right in [false, true] {
                            for bottom in [false, true] {
                                let mut sum = 0;
                                for j in 0..block {
                                    for i in 0..block {
                                        let (u, v) = (x * block + i, y * block + j);
                                        let u = if right { image.width() - 1 - u } else { u };
                                        let v = if bottom { image.height() - 1 - v } else { v };
                                        sum += u32::from(image.get_pixel(u, v)[3]);
                                    }
                                }
                                assert_eq!(
                                    sum >= 128 * block * block,
                                    x as i32 >= inset,
                                    "{file} {dpi}dpi ({x},{y}) right={right} bottom={bottom}"
                                );
                            }
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn fractional_scales_preserve_the_diagonal_and_have_no_detached_pixels() {
        for profile in [Profile::Workspace, Profile::Settings] {
            for dpi in (96..=384).step_by(12) {
                let rows: Vec<_> = (0..(44 * dpi / 96))
                    .map(|i| profile.inset(i as i32, dpi))
                    .collect();
                assert!(rows.windows(2).all(|pair| pair[0] >= pair[1]));
                assert_eq!(rows.last(), Some(&0));
                for (i, &width) in rows.iter().enumerate() {
                    assert_eq!(
                        width as usize,
                        rows.partition_point(|&x| x > i as i32),
                        "{profile:?} at {dpi} dpi, row {i}"
                    );
                }
            }
        }
    }

    #[test]
    fn edge_to_edge_contours_keep_the_client_size_and_grips() {
        for profile in [Profile::Workspace, Profile::Settings] {
            for dpi in [96, 120, 144, 192] {
                let shape = Shape {
                    profile,
                    dpi,
                    outer: (1280, 800),
                    client: (0, 0, 1280, 800),
                };
                unsafe {
                    let region = shape.region();
                    assert!(!region.is_null());
                    for (x, y, hit) in [
                        (0, 400, HTLEFT),
                        (1279, 400, HTRIGHT),
                        (640, 0, HTTOP),
                        (640, 799, HTBOTTOM),
                    ] {
                        assert_ne!(PtInRegion(region, x, y), 0);
                        assert_eq!(shape.resize_edge(x, y), Some(hit as isize));
                    }
                    assert_eq!(PtInRegion(region, 0, 0), 0);
                    assert_ne!(DeleteObject(region), 0);
                }
            }
        }
    }

    #[test]
    fn four_corners_exclude_nonclient_strips_and_preserve_resize_handles() {
        for profile in [Profile::Workspace, Profile::Settings] {
            for dpi in [96, 120, 144, 168, 192, 288] {
                let px = |n: i32| (n * dpi as i32 + 48) / 96;
                let (w, h, left, top) = (px(741), px(573), px(8), px(1));
                let shape = Shape {
                    profile,
                    dpi,
                    outer: (w + left * 2, h + top + left),
                    client: (left, top, left + w, top + h),
                };
                unsafe {
                    let mask = shape.region();
                    assert!(!mask.is_null());
                    let inside = |x, y| PtInRegion(mask, x, y) != 0;
                    for (x, sx) in [(left, 1), (left + w - 1, -1)] {
                        for (y, sy) in [(top, 1), (top + h - 1, -1)] {
                            for i in 0..px(44) {
                                let dx = profile.inset(i, dpi);
                                assert!(inside(x + sx * dx, y + sy * i));
                                if dx > 0 {
                                    assert!(!inside(x + sx * (dx - 1), y + sy * i));
                                }
                            }
                        }
                    }
                    for (x, y) in [
                        (0, h / 2),
                        (shape.outer.0 - 1, h / 2),
                        (w / 2, 0),
                        (w / 2, shape.outer.1 - 1),
                    ] {
                        assert!(!inside(x, y));
                    }
                    let mut bounds: RECT = std::mem::zeroed();
                    assert_ne!(GetRgnBox(mask, &mut bounds), 0);
                    assert_eq!(
                        (bounds.left, bounds.top, bounds.right, bounds.bottom),
                        shape.client
                    );
                    let near = px(2);
                    let corner = px(if profile == Profile::Workspace { 6 } else { 9 });
                    for (x, y, hit) in [
                        (near, h / 2, HTLEFT),
                        (w - 1 - near, h / 2, HTRIGHT),
                        (w / 2, near, HTTOP),
                        (w / 2, h - 1 - near, HTBOTTOM),
                        (corner, corner, HTTOPLEFT),
                        (w - 1 - corner, corner, HTTOPRIGHT),
                        (corner, h - 1 - corner, HTBOTTOMLEFT),
                        (w - 1 - corner, h - 1 - corner, HTBOTTOMRIGHT),
                    ] {
                        assert!(inside(left + x, top + y), "{profile:?} {dpi} {x} {y}");
                        assert_eq!(shape.resize_edge(x, y), Some(hit as isize));
                    }
                    assert_eq!(shape.resize_edge(w / 2, px(23)), None);
                    for n in [23, 46, 69] {
                        assert_eq!(shape.resize_edge(px(n), px(23)), None);
                        assert!(inside(left + px(n), top + px(23)));
                    }
                    assert_ne!(DeleteObject(mask), 0);
                }
            }
        }
    }
}
