//! Numeric activity badges for the taskbar and the notification area.
use super::Choice;
use image::{
    imageops::{self, FilterType},
    GrayImage, Rgba, RgbaImage,
};
use std::{ptr::null_mut, sync::LazyLock};
use windows_sys::Win32::Graphics::Gdi::*;

// Paint the number with the system UI font, then fit the actual ink bounds.
// Rendering once at high resolution keeps 1, 11 and 20 optically centred.
fn digits(count: usize) -> Option<GrayImage> {
    let text: Vec<u16> = count.to_string().encode_utf16().collect();
    let width = (text.len() + 1) * 80;
    let height = 112usize;
    let mut info: BITMAPINFO = unsafe { std::mem::zeroed() };
    info.bmiHeader.biSize = std::mem::size_of::<BITMAPINFOHEADER>() as _;
    info.bmiHeader.biWidth = width as i32;
    info.bmiHeader.biHeight = -(height as i32);
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    let mut bits = null_mut();
    let mut pixels = vec![0u8; width * height];
    unsafe {
        let dc = CreateCompatibleDC(null_mut());
        if dc.is_null() {
            return None;
        }
        let bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &mut bits, null_mut(), 0);
        let font = CreateFontW(
            -80,
            0,
            0,
            0,
            FW_BOLD as i32,
            0,
            0,
            0,
            DEFAULT_CHARSET as _,
            0,
            0,
            ANTIALIASED_QUALITY as _,
            0,
            windows_sys::w!("Segoe UI"),
        );
        if !font.is_null() && !bitmap.is_null() && !bits.is_null() {
            let old_bitmap = SelectObject(dc, bitmap);
            let old_font = SelectObject(dc, font);
            bits.cast::<u8>().write_bytes(0, width * height * 4);
            SetTextColor(dc, 0xffffff);
            SetBkColor(dc, 0);
            TextOutW(dc, 8, 0, text.as_ptr(), text.len() as _);
            GdiFlush();
            for (alpha, p) in pixels.iter_mut().zip(
                std::slice::from_raw_parts(bits.cast::<u8>(), width * height * 4).chunks_exact(4),
            ) {
                *alpha = p[0];
            }
            SelectObject(dc, old_font);
            SelectObject(dc, old_bitmap);
        }
        if !bitmap.is_null() {
            DeleteObject(bitmap);
        }
        if !font.is_null() {
            DeleteObject(font);
        }
        DeleteDC(dc);
    }
    let image = GrayImage::from_raw(width as _, height as _, pixels)?;
    let (mut l, mut t, mut r, mut b) = (image.width(), image.height(), 0, 0);
    for (x, y, _) in image.enumerate_pixels().filter(|(_, _, p)| p[0] > 0) {
        l = l.min(x);
        r = r.max(x + 1);
        t = t.min(y);
        b = b.max(y + 1);
    }
    (l < r && t < b).then(|| imageops::crop_imm(&image, l, t, r - l, b - t).to_image())
}

pub(crate) fn render(count: usize, edge: u32) -> RgbaImage {
    let mut image = RgbaImage::new(edge, edge);
    if count == 0 {
        return image;
    }
    let height = if count < 10 {
        edge
    } else {
        (edge * 4 / 5).max(1)
    };
    let radius = height as f32 * 0.5;
    let size = edge as f32;
    for (x, y, pixel) in image.enumerate_pixels_mut() {
        let px = x as f32 + 0.5;
        let dx = px - px.clamp(radius, size - radius);
        let dy = y as f32 + 0.5 - size / 2.;
        let alpha = (radius + 0.5 - dx.hypot(dy)).clamp(0., 1.);
        *pixel = Rgba([255, 59, 48, (alpha * 255.) as u8]);
    }
    if let Some(mask) = digits(count) {
        let scale =
            (height as f32 * 0.57 / mask.height() as f32).min(size * 0.78 / mask.width() as f32);
        let w = (mask.width() as f32 * scale).round().max(1.) as u32;
        let h = (mask.height() as f32 * scale).round().max(1.) as u32;
        let mask = imageops::resize(&mask, w, h, FilterType::Lanczos3);
        for (x, y, c) in mask.enumerate_pixels() {
            let a = c[0] as u16;
            let p = image.get_pixel_mut(x + (edge - w) / 2, y + (edge - h) / 2);
            for ch in &mut p.0[..3] {
                *ch = (*ch as u16 + (255 - *ch as u16) * a / 255) as u8;
            }
        }
    }
    image
}

pub(crate) fn tray_icon(choice: Choice, connected: bool, count: usize) -> RgbaImage {
    static ART: LazyLock<[RgbaImage; 2]> = LazyLock::new(|| {
        [Choice::Bright, Choice::Twilight].map(|c| {
            image::load_from_memory(c.source())
                .expect("embedded Fugue icon")
                .resize_exact(32, 32, FilterType::Lanczos3)
                .into_rgba8()
        })
    });
    let mut image = ART[usize::from(choice == Choice::Twilight)].clone();
    if connected {
        for (x, y, p) in image.enumerate_pixels_mut() {
            let d = (x as f32 - 26.).hypot(y as f32 - 26.);
            if d < 4. {
                *p = if d < 3. {
                    Rgba([52, 199, 89, 255])
                } else {
                    Rgba([255, 255, 255, 255])
                };
            }
        }
    }
    if count > 0 {
        let edge = match count {
            1..=9 => 17,
            10..=99 => 20,
            _ => 25,
        };
        imageops::overlay(
            &mut image,
            &render(count, edge),
            32 - edge as i64,
            if count < 10 { 0 } else { -2 },
        );
    }
    image
}

use windows::{
    core::{Result, HSTRING},
    Win32::{
        Foundation::HWND,
        System::Com::{CoCreateInstance, CLSCTX_INPROC_SERVER},
        UI::{
            Shell::{ITaskbarList3, TaskbarList},
            WindowsAndMessaging::HICON,
        },
    },
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CreateIconFromResourceEx, DestroyIcon, LR_DEFAULTCOLOR,
};

struct Icon(windows_sys::Win32::UI::WindowsAndMessaging::HICON);
impl Drop for Icon {
    fn drop(&mut self) {
        unsafe {
            DestroyIcon(self.0);
        }
    }
}
impl Icon {
    fn new(count: usize) -> Option<Self> {
        let mut png = std::io::Cursor::new(Vec::new());
        render(count, 32)
            .write_to(&mut png, image::ImageFormat::Png)
            .ok()?;
        let bytes = png.into_inner();
        let icon = unsafe {
            CreateIconFromResourceEx(
                bytes.as_ptr(),
                bytes.len() as _,
                1,
                0x30000,
                32,
                32,
                LR_DEFAULTCOLOR,
            )
        };
        if icon.is_null() {
            None
        } else {
            Some(Icon(icon))
        }
    }
}

#[derive(Default)]
pub(crate) struct Taskbar {
    shell: Option<ITaskbarList3>,
    icon: Option<(usize, Icon)>,
}
impl Taskbar {
    pub fn apply(&mut self, hwnd: isize, count: usize) -> Result<()> {
        if self.shell.is_none() {
            let shell: ITaskbarList3 =
                unsafe { CoCreateInstance(&TaskbarList, None, CLSCTX_INPROC_SERVER)? };
            unsafe {
                shell.HrInit()?;
            }
            self.shell = Some(shell);
        }
        let overlay = if count == 0 {
            self.icon = None;
            HICON::default()
        } else {
            if self.icon.as_ref().map(|(n, _)| *n) != Some(count) {
                self.icon = Some((
                    count,
                    Icon::new(count).ok_or_else(windows::core::Error::from_win32)?,
                ));
            }
            HICON(self.icon.as_ref().unwrap().1 .0)
        };
        let description = HSTRING::from(if count > 0 {
            format!("Fugue · {count}")
        } else {
            String::new()
        });
        let result = unsafe {
            self.shell
                .as_ref()
                .unwrap()
                .SetOverlayIcon(HWND(hwnd as _), overlay, &description)
        };
        if result.is_err() {
            self.shell = None;
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn transparent_zero_and_centered_counts() {
        for n in [0, 1, 8, 11, 28, 101, 256] {
            let img = render(n, 32);
            assert_eq!(img.get_pixel(0, 0)[3], 0);
            if n == 0 {
                assert!(img.pixels().all(|p| p[3] == 0));
                continue;
            }
            let points = img
                .enumerate_pixels()
                .filter(|(_, _, p)| p[1] > 180 && p[3] == 255)
                .map(|(x, y, _)| (x, y))
                .collect::<Vec<_>>();
            assert!(points.len() > 16, "{n}");
            for values in [
                points.iter().map(|v| v.0).collect::<Vec<_>>(),
                points.iter().map(|v| v.1).collect::<Vec<_>>(),
            ] {
                let sum = values.iter().min().unwrap() + values.iter().max().unwrap();
                assert!((28..=34).contains(&sum), "{n} {sum}");
            }
            assert!(Icon::new(n).is_some());
        }
    }
    #[test]
    fn artwork_and_server_state_survive_overlay_changes() {
        let plain = tray_icon(Choice::Bright, false, 0);
        let dark = tray_icon(Choice::Twilight, false, 0);
        assert_ne!(plain, dark);
        let live = tray_icon(Choice::Twilight, true, 12);
        assert_eq!(live.get_pixel(26, 26).0, [52, 199, 89, 255]);
        assert_eq!(live.get_pixel(6, 20), dark.get_pixel(6, 20));
        assert_ne!(live.get_pixel(25, 6), dark.get_pixel(25, 6));
        assert_eq!(tray_icon(Choice::Twilight, false, 0), dark);
    }
}
