//! Freeze the source workspace once per drag, at the first tear-off.
//! Keep the GPUI drag view and its image independent of terminal lifetimes.
use super::{Rect, TabStyle};
use gpui::{canvas, px, Corners, IntoElement, RenderImage, Styled};
use std::sync::Arc;

pub(super) fn bounds(
    width: f32,
    height: f32,
    style: TabStyle,
    sidebar: f32,
    compact: bool,
) -> Rect {
    // PaneStyleGeometry.layoutBounds intersected with the actual client.
    // Compact panes extend a point under each edge and the adjacent divider.
    let side = if style.is_sidebar() { sidebar } else { 0. };
    let outer: f32 = if compact { -1. } else { 8. };
    let near = if side > 0.5 {
        side + outer.min(0.)
    } else {
        outer
    };
    let (left, right) = if style == TabStyle::Right {
        (outer, near)
    } else {
        (near, outer)
    };
    let top = if style.is_sidebar() {
        outer
    } else if compact {
        39.
    } else {
        46.
    };
    let x = left.max(0.);
    let y = top.max(0.);
    Rect::new(
        x,
        y,
        (width - x - right.max(0.)).max(1.),
        (height - y - outer.max(0.)).max(1.),
    )
}

#[derive(Default, Clone)]
pub(super) enum Snapshot {
    #[default]
    Empty,
    Pending,
    Frozen(Arc<RenderImage>),
    Unavailable,
    #[cfg(all(windows, feature = "visual-tests"))]
    FailNext,
}

impl Snapshot {
    // Avoid retrying a failed PrintWindow every animation frame. Crossing
    // back into the strip allows one new attempt, never a second live image.
    pub(super) fn rearm(&mut self) {
        if matches!(self, Self::Unavailable) {
            *self = Self::Empty;
        }
    }

    pub fn image(&self) -> Option<Arc<RenderImage>> {
        match self {
            Self::Frozen(image) => Some(image.clone()),
            _ => None,
        }
    }

    #[cfg(windows)]
    pub fn request(
        &mut self,
        region: Rect,
        window: &gpui::Window,
        cx: &gpui::Context<super::TabDrag>,
    ) {
        #[cfg(feature = "visual-tests")]
        if matches!(self, Self::FailNext) {
            *self = Self::Unavailable;
            return;
        }
        if !matches!(self, Self::Empty) {
            return;
        }
        let Some(hwnd) = crate::app_icon::native::hwnd(window) else {
            *self = Self::Unavailable;
            return;
        };
        let scale = window.scale_factor();
        *self = Self::Pending;
        // PrintWindow sends WM_PRINT to the owner. The UI thread must keep
        // pumping messages. A closed drag drops the result via the weak entity.
        let job = cx
            .background_executor()
            .spawn(async move { capture(hwnd, region, scale) });
        cx.spawn(async move |drag, cx| {
            let result = job.await;
            let _ = drag.update(cx, |drag, cx| {
                drag.snapshot = match result {
                    Some(image) => {
                        Self::Frozen(Arc::new(RenderImage::new([image::Frame::new(image)])))
                    }
                    None => Self::Unavailable,
                };
                cx.notify();
            });
        })
        .detach();
    }
}

pub(super) fn surface(image: Arc<RenderImage>, radius: f32) -> impl IntoElement {
    canvas(
        |_, _, _| (),
        move |bounds, _, window, _| {
            if bounds.size.width > px(0.) && bounds.size.height > px(0.) {
                let _ = window.paint_image(bounds, Corners::all(px(radius)), image, 0, false);
            }
        },
    )
    .size_full()
}

#[cfg(any(test, windows))]
fn crop(rect: Rect, scale: f32, width: i32, height: i32) -> Option<[i32; 6]> {
    if width <= 0 || height <= 0 || !scale.is_finite() || scale <= 0. {
        return None;
    }
    let edge = |n: f32, end| ((n * scale).round() as i32).clamp(0, end);
    let x = edge(rect.x, width);
    let y = edge(rect.y, height);
    let w = edge(rect.x + rect.w, width) - x;
    let h = edge(rect.y + rect.h, height) - y;
    let target = |n: f32| (((n / 4.).floor() * scale).round() as i32).max(1);
    let (tw, th) = (target(rect.w), target(rect.h));
    (w > 0 && h > 0 && tw <= w && th <= h).then_some([x, y, w, h, tw, th])
}

// No desktop DC or screen copy. Windows renders only our client, including
// occluded content. HALFTONE filters the pane rectangle down to the exact
// backing-pixel size of the expanded preview before handing it to GPUI.
#[cfg(windows)]
fn capture(handle: isize, region: Rect, scale: f32) -> Option<image::RgbaImage> {
    use windows_sys::Win32::{
        Foundation::{HWND, RECT},
        Graphics::Gdi::*,
        Storage::Xps::PrintWindow,
        UI::WindowsAndMessaging::{GetClientRect, GetWindowThreadProcessId},
    };

    struct Surface(HDC, HBITMAP);
    impl Drop for Surface {
        fn drop(&mut self) {
            unsafe {
                // Destroy the memory DC first so the bitmap is deselected.
                if !self.0.is_null() {
                    DeleteDC(self.0);
                }
                if !self.1.is_null() {
                    DeleteObject(self.1);
                }
            }
        }
    }
    unsafe {
        let hwnd = handle as HWND;
        let mut pid = 0;
        let mut client: RECT = std::mem::zeroed();
        if GetWindowThreadProcessId(hwnd, &mut pid) == 0
            || pid != std::process::id()
            || GetClientRect(hwnd, &mut client) == 0
            || i64::from(client.right) * i64::from(client.bottom) > 40_000_000
        {
            return None;
        }
        let [x, y, w, h, tw, th] = crop(region, scale, client.right, client.bottom)?;
        let dc = GetDC(hwnd);
        if dc.is_null() {
            return None;
        }
        let source = Surface(
            CreateCompatibleDC(dc),
            CreateCompatibleBitmap(dc, client.right, client.bottom),
        );
        let mut info: BITMAPINFO = std::mem::zeroed();
        info.bmiHeader.biSize = std::mem::size_of::<BITMAPINFOHEADER>() as u32;
        info.bmiHeader.biWidth = tw;
        info.bmiHeader.biHeight = -th;
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        let mut data = std::ptr::null_mut();
        let target = Surface(
            CreateCompatibleDC(dc),
            CreateDIBSection(
                dc,
                &info,
                DIB_RGB_COLORS,
                &mut data,
                std::ptr::null_mut(),
                0,
            ),
        );
        ReleaseDC(hwnd, dc);
        if source.0.is_null()
            || source.1.is_null()
            || target.0.is_null()
            || target.1.is_null()
            || data.is_null()
            || SelectObject(source.0, source.1).is_null()
            || SelectObject(target.0, target.1).is_null()
            || PrintWindow(hwnd, source.0, 3) == 0
            || SetStretchBltMode(target.0, HALFTONE) == 0
            || SetBrushOrgEx(target.0, 0, 0, std::ptr::null_mut()) == 0
            || StretchBlt(target.0, 0, 0, tw, th, source.0, x, y, w, h, SRCCOPY) == 0
            || GdiFlush() == 0
        {
            return None;
        }
        // DIB rows are top-down, 32 bits per pixel with no padding. Copy
        // before dropping the GDI surface. GPUI wants straight BGRA.
        let mut pixels =
            std::slice::from_raw_parts(data.cast::<u8>(), tw as usize * th as usize * 4).to_vec();
        for p in pixels.chunks_exact_mut(4) {
            p[3] = 255;
        }
        image::RgbaImage::from_raw(tw as u32, th as u32, pixels)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reentry_retries_only_a_failed_capture() {
        let mut failed = Snapshot::Unavailable;
        failed.rearm();
        assert!(matches!(failed, Snapshot::Empty));
        let mut pending = Snapshot::Pending;
        pending.rearm();
        assert!(matches!(pending, Snapshot::Pending));
        let image = Arc::new(RenderImage::new([image::Frame::new(image::RgbaImage::new(1, 1))]));
        let mut frozen = Snapshot::Frozen(image.clone());
        frozen.rearm();
        assert!(Arc::ptr_eq(&image, &frozen.image().unwrap()));
    }

    #[test]
    fn preview_excludes_toolbar_and_visible_sidebar_on_either_edge() {
        let area = |s, compact| bounds(1280., 800., s, 240., compact);
        assert_eq!(
            area(TabStyle::Above, false),
            Rect::new(8., 46., 1264., 746.)
        );
        assert_eq!(
            area(TabStyle::Left, false),
            Rect::new(240., 8., 1032., 784.)
        );
        assert_eq!(area(TabStyle::Right, false), Rect::new(8., 8., 1032., 784.));
        assert_eq!(area(TabStyle::Left, true), Rect::new(239., 0., 1041., 800.));
        assert_eq!(area(TabStyle::Right, true), Rect::new(0., 0., 1041., 800.));
        assert_eq!(area(TabStyle::Above, true), Rect::new(0., 39., 1280., 761.));
        assert_eq!(
            bounds(1280., 800., TabStyle::Left, 0., false),
            Rect::new(8., 8., 1264., 784.)
        );
    }

    #[test]
    fn preview_rounds_both_edges_at_fractional_dpi_and_clips_after_resize() {
        let rect = Rect::new(8., 46., 1264., 746.);
        assert_eq!(
            crop(rect, 1.25, 1600, 1000),
            Some([10, 58, 1580, 932, 395, 233])
        );
        assert_eq!(
            crop(rect, 1.5, 1800, 1200),
            Some([12, 69, 1788, 1119, 474, 279])
        );
        assert_eq!(crop(rect, 1., 8, 800), None);
        assert_eq!(crop(rect, f32::NAN, 1280, 800), None);
    }
}
