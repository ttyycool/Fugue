//! Decode on the preview worker. Clipboard PNGs and the rendered texture
//! must share the same orientation and unpremultiplied colour channels.
use super::bounded;
use image::{ImageDecoder, RgbaImage};
use std::sync::{Arc, OnceLock};

pub(super) fn svg_options() -> resvg::usvg::Options<'static> {
    use resvg::usvg::{fontdb, Options};
    static FONTS: OnceLock<Arc<fontdb::Database>> = OnceLock::new();
    let mut options = Options {
        fontdb: FONTS
            .get_or_init(|| {
                let mut db = fontdb::Database::new();
                db.load_system_fonts();
                #[cfg(windows)]
                {
                    db.set_sans_serif_family("Segoe UI");
                    db.set_serif_family("Times New Roman");
                    db.set_monospace_family("Consolas");
                }
                Arc::new(db)
            })
            .clone(),
        ..Options::default()
    };
    // No local or network resources referenced by a document.
    options.image_href_resolver.resolve_string = Box::new(|_, _| None);
    options
}

pub(in crate::workspace_view::deck) fn raster(data: &[u8]) -> Option<RgbaImage> {
    #[cfg(windows)]
    if data.get(4..8) == Some(b"ftyp")
        && matches!(data.get(8..12), Some(b"heic" | b"heix" | b"mif1"))
    {
        return heif(data);
    }
    let mut reader = image::ImageReader::new(std::io::Cursor::new(data))
        .with_guessed_format()
        .ok()?;
    let mut limits = image::Limits::default();
    limits.max_alloc = Some(256 * 1024 * 1024);
    limits.max_image_width = Some(16384);
    limits.max_image_height = Some(16384);
    reader.limits(limits.clone());
    let mut decoder = reader.into_decoder().ok()?;
    let (w, h) = decoder.dimensions();
    if !bounded(w, h) {
        return None;
    }
    limits.reserve(decoder.total_bytes()).ok()?;
    decoder.set_limits(limits).ok()?;
    let orientation = decoder
        .orientation()
        .unwrap_or(image::metadata::Orientation::NoTransforms);
    let mut pixels = image::DynamicImage::from_decoder(decoder).ok()?;
    pixels.apply_orientation(orientation);
    Some(pixels.into_rgba8())
}

#[cfg(windows)]
fn heif(data: &[u8]) -> Option<RgbaImage> {
    use windows::Win32::{
        Foundation::RPC_E_CHANGED_MODE,
        Graphics::Imaging::{
            CLSID_WICImagingFactory, GUID_ContainerFormatHeif, GUID_WICPixelFormat32bppRGBA,
            IWICImagingFactory, WICConvertBitmapSource, WICDecodeMetadataCacheOnDemand,
        },
        System::Com::{
            CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER,
            COINIT_MULTITHREADED,
        },
    };
    struct Apartment;
    impl Drop for Apartment {
        fn drop(&mut self) {
            unsafe { CoUninitialize() }
        }
    }
    // The borrowed input outlives the WIC stream and decoder. Keep COM
    // initialized until all interfaces have been released on this thread.
    unsafe {
        let init = CoInitializeEx(None, COINIT_MULTITHREADED);
        if init.is_err() && init != RPC_E_CHANGED_MODE {
            return None;
        }
        let _apartment = init.is_ok().then(|| Apartment);
        let factory: IWICImagingFactory =
            CoCreateInstance(&CLSID_WICImagingFactory, None, CLSCTX_INPROC_SERVER).ok()?;
        let stream = factory.CreateStream().ok()?;
        stream.InitializeFromMemory(data).ok()?;
        // Windows supplies this decoder through its optional HEIF codec.
        let decoder = factory
            .CreateDecoder(&GUID_ContainerFormatHeif, std::ptr::null())
            .ok()?;
        decoder
            .Initialize(&stream, WICDecodeMetadataCacheOnDemand)
            .ok()?;
        let frame = decoder.GetFrame(0).ok()?;
        let (mut w, mut h) = (0, 0);
        frame.GetSize(&mut w, &mut h).ok()?;
        if !bounded(w, h) {
            return None;
        }
        let rgba = WICConvertBitmapSource(&GUID_WICPixelFormat32bppRGBA, &frame).ok()?;
        let mut pixels = RgbaImage::new(w, h);
        rgba.CopyPixels(std::ptr::null(), w * 4, pixels.as_mut())
            .ok()?;
        Some(pixels)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::ImageEncoder;
    #[test]
    fn exif_rotation_and_mirroring_are_applied_once() {
        for (direction, size, left) in [
            (1, (48, 24), true),
            (2, (48, 24), false),
            (6, (24, 48), true),
            (8, (24, 48), false),
        ] {
            let mut jpeg = Vec::new();
            let mut encoder = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpeg, 95);
            let mut exif =
                b"II\x2a\0\x08\0\0\0\x01\0\x12\x01\x03\0\x01\0\0\0\x01\0\0\0\0\0\0\0".to_vec();
            exif[18] = direction;
            encoder.set_exif_metadata(exif).unwrap();
            let image = image::RgbImage::from_fn(48, 24, |x, _| {
                if x < 24 {
                    image::Rgb([255, 0, 0])
                } else {
                    image::Rgb([0, 0, 255])
                }
            });
            encoder.encode_image(&image).unwrap();
            let pixels = raster(&jpeg).unwrap();
            assert_eq!(pixels.dimensions(), size);
            assert_eq!(pixels.get_pixel(2, 2)[0] > 200, left);
            assert_eq!(pixels.get_pixel(size.0 - 3, size.1 - 3)[2] > 200, left);
        }
    }
    #[test]
    fn malformed_or_oversized_images_cannot_be_copied() {
        for data in [b"\0\0\0\x18ftypheic".as_slice(), b"junk"] {
            assert!(raster(data).is_none());
        }
        let path = std::path::Path::new("icon.svg");
        let svg = br#"<svg xmlns="http://www.w3.org/2000/svg" width="20000" height="8"/>"#;
        assert!(super::super::Picture::decode(path, svg.to_vec()).is_none());
    }
    #[test]
    #[cfg(windows)]
    fn vector_text_and_transparent_pixels_reach_the_clipboard_png() {
        let svg=br#"<svg xmlns="http://www.w3.org/2000/svg" width="220" height="48"><text x="4" y="34" fill="blue" font-size="30" font-family="sans-serif">Meridian</text></svg>"#;
        let (picture, _) =
            super::super::Picture::decode(std::path::Path::new("text.svg"), svg.to_vec()).unwrap();
        let png = image::load_from_memory(&picture.png).unwrap().into_rgba8();
        assert!(png.pixels().filter(|p| p[2] > 210 && p[3] > 80).count() > 150);
        assert_eq!(png.get_pixel(219, 47)[3], 0);
    }
}
