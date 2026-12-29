//! Direct Kitty PNG transfers need a decoder in the headless emulator too.
//! Keep the allocation and dimension limits aligned with the Windows renderer.
use std::{ffi::c_void, io::Cursor, sync::Once};

const MAX: usize = 16 * 1024 * 1024;
type Decode =
    unsafe extern "C" fn(*mut c_void, *const c_void, *const u8, usize, *mut c_void) -> bool;

extern "C" {
    fn fugue_vt_install_png(callback: Decode);
    fn fugue_vt_png_pixels(
        allocator: *const c_void,
        out: *mut c_void,
        rgba: *const u8,
        width: u32,
        height: u32,
    ) -> bool;
}

pub(super) fn install() {
    static INSTALL: Once = Once::new();
    INSTALL.call_once(|| unsafe { fugue_vt_install_png(callback) });
}

unsafe extern "C" fn callback(
    _: *mut c_void,
    allocator: *const c_void,
    data: *const u8,
    len: usize,
    out: *mut c_void,
) -> bool {
    if data.is_null() || len == 0 || len > MAX {
        return false;
    }
    // The input is borrowed from libghostty until the callback returns.
    let bytes = unsafe { std::slice::from_raw_parts(data, len) };
    let Ok(Some((pixels, w, h))) = std::panic::catch_unwind(|| decode(bytes)) else {
        return false;
    };
    unsafe { fugue_vt_png_pixels(allocator, out, pixels.as_ptr(), w, h) }
}

fn decode(bytes: &[u8]) -> Option<(Vec<u8>, u32, u32)> {
    let mut decoder = png::Decoder::new(Cursor::new(bytes));
    decoder.set_limits(png::Limits { bytes: MAX * 2 });
    decoder.set_ignore_text_chunk(true);
    decoder.set_ignore_iccp_chunk(true);
    decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
    let mut reader = decoder.read_info().ok()?;
    let (w, h) = reader.info().size();
    if !(1..=4096).contains(&w) || !(1..=4096).contains(&h) {
        return None;
    }
    let size = w as usize * h as usize * 4;
    let raw = reader.output_buffer_size()?;
    if size > MAX || raw > size {
        return None;
    }
    let mut buf = vec![0; raw];
    let frame = reader.next_frame(&mut buf).ok()?;
    if frame.width != w || frame.height != h || frame.bit_depth != png::BitDepth::Eight {
        return None;
    }
    let channels = frame.color_type.samples();
    if channels * size / 4 != frame.buffer_size() {
        return None;
    }
    if frame.color_type == png::ColorType::Rgba {
        return Some((buf, w, h));
    }
    let mut rgba = Vec::with_capacity(size);
    for pixel in buf[..frame.buffer_size()].chunks_exact(channels) {
        let color = match pixel {
            [r, g, b] => [*r, *g, *b, 255],
            [v, a] => [*v, *v, *v, *a],
            [v] => [*v, *v, *v, 255],
            _ => return None,
        };
        rgba.extend_from_slice(&color);
    }
    Some((rgba, w, h))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_only_png_and_preserves_straight_alpha() {
        assert!(decode(b"not an image").is_none());
        let mut data = Vec::new();
        {
            let mut encoder = png::Encoder::new(&mut data, 1, 1);
            encoder.set_color(png::ColorType::GrayscaleAlpha);
            encoder.set_depth(png::BitDepth::Eight);
            encoder
                .write_header()
                .unwrap()
                .write_image_data(&[210, 77])
                .unwrap();
        }
        assert_eq!(decode(&data), Some((vec![210, 210, 210, 77], 1, 1)));
    }
}
