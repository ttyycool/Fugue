use super::*;

fn names(text: &str, relative: bool) -> Vec<String> {
    named_in_text(text, relative, |_| true).into_iter().map(|named| named.path).collect()
}

/// The ways of naming a file are tested with the cards (`local_images_tests`); here what the
/// conversation's folder adds.
#[test]
fn paths_relative_to_the_folder_count_where_the_caller_knows_it() {
    for (text, expected) in [
        ("![Login](shots/login.png) and [b](./b.JPG)", &["shots/login.png", "./b.JPG"][..]),
        ("See `docs/shot.png`, `shot.png` and `../a.gif`", &["docs/shot.png", "shot.png", "../a.gif"]),
        ("@shots/a.png, look at @\"my shots/b.png\" and @/tmp/c.png", &["shots/a.png", "my shots/b.png", "/tmp/c.png"]),
        ("看看@shots/a.png。还有 @截图.png", &["shots/a.png", "截图.png"]),
    ] {
        assert_eq!(names(text, true), expected, "{text}");
    }
    for text in [
        "docs/shot.png written out is no path, nor is shot.png",
        "https://example.com/a.png, ![web](https://example.com/b.png) and `https://example.com/c.png`",
        "Run `open docs/shot.png`",
        "me@example.png and data:image/png;base64,AAAA.png",
        "```\ndocs/shot.png\n![a](a.png)\n```",
    ] {
        assert_eq!(names(text, true), Vec::<String>::new(), "{text}");
    }
    assert_eq!(names("![a](shots/a.png) `b.png` @c.png", false), Vec::<String>::new());
}

/// The rules of a server on Windows, on every platform.
#[test]
fn on_windows_a_path_has_a_drive_or_backslashes() {
    let names = |text: &str, relative: bool| named_in(text, relative, true, |_| true).into_iter().map(|named| named.path).collect::<Vec<_>>();
    for (text, expected) in [
        (r"Saved to C:\Users\RUNNER~1\Temp\shot.png.", &[r"C:\Users\RUNNER~1\Temp\shot.png"][..]),
        (r"C:/a.png, d:\b.JPG和E:\c.png", &["C:/a.png", r"d:\b.JPG", r"E:\c.png"]),
        (r"截图在C:\a.png。还有 ~\shots\b.png 和 ~/c.png", &[r"C:\a.png", r"~\shots\b.png", "~/c.png"]),
        (r"![Login](C:\a.png) and [b](<C:\my shots\b.png>), [c](file:///C:/a%20c.webp)", &[r"C:\a.png", r"C:\my shots\b.png", "file:///C:/a%20c.webp"]),
        (r"Run `start C:\a.png` or see `C:\Program Files\b.png`", &[r"C:\a.png", r"C:\Program Files\b.png"]),
    ] {
        assert_eq!(names(text, false), expected, "{text}");
    }
    assert_eq!(names(r"`docs\shot.png`, @shots\a.png and @C:\b.png", true), [r"docs\shot.png", r"shots\a.png", r"C:\b.png"]);
    for text in [
        r"docs\shot.png written out is no path, nor is shot.png",
        r"C:\a.png.bak, C:\shots.png\readme and C:\.png",
        "https://example.com/a.png",
        // On another computer.
        r"\\server\share\a.png `\\server\a.png` ![a](\\server\a.png) @\\server\a.png //server/a.png",
    ] {
        assert_eq!(names(text, true), Vec::<String>::new(), "{text}");
    }
}

#[test]
fn a_line_that_does_not_count_names_nothing() {
    let named = named_in_text("> /tmp/a.png\n/tmp/b.png\nend", false, |line| !line.starts_with('>'));
    assert_eq!(named, [Named { path: "/tmp/b.png".into(), line: 1, paragraph_end: 2, image: None }]);
}

#[test]
fn a_file_is_what_its_content_is() {
    let kind = |bytes: &[u8]| image_kind(bytes).map(|kind| (kind.media_type, kind.size));
    let bitmap = |header: u32, height: i32, planes: u16| {
        [b"BM\0\0\0\0\0\0\0\0\x36\0\0\0".as_slice(), &header.to_le_bytes(), &300u32.to_le_bytes(), &height.to_le_bytes(), &planes.to_le_bytes(), &[24, 0]].concat()
    };
    assert_eq!(kind(&bitmap(40, 200, 1)), Some(("image/bmp", Some((300, 200)))));
    assert_eq!(kind(&bitmap(124, -200, 1)), Some(("image/bmp", Some((300, 200)))));
    assert_eq!(kind(b"BM\0\0\0\0\0\0\0\0\x1a\0\0\0\x0c\0\0\0\x2c\x01\xc8\0\x01\0"), Some(("image/bmp", Some((300, 200)))));
    assert_eq!(kind(b"GIF89a\x2c\x01\xc8\0"), Some(("image/gif", Some((300, 200)))));
    assert_eq!(kind(b"\0\0\0\x18ftypheic\0\0"), Some(("image/heic", None)));
    assert_eq!(kind(b"MM\0*\0\0\0\x08"), Some(("image/tiff", None)));
    // Texts that start as an image does, and documents.
    let texts = [b"GIF8 is how the header starts".as_slice(), b"BMW and other makers, a list of cars", b"RIFF and other riffs, WEBP", b"II*, MM*", b"%PDF-1.7", b"<?xml version='1.0'?><svg/>"];
    for other in texts.into_iter().chain([bitmap(40, 200, 3).as_slice(), bitmap(41, 200, 1).as_slice(), bitmap(40, 0, 1).as_slice()]) {
        assert_eq!(kind(other), None, "{}", String::from_utf8_lossy(other));
    }
}

/// How many pixels a HEIC or a TIFF has, where its start says so.
#[test]
fn the_pixels_of_a_kind_whose_size_is_not_used() {
    let pixels = |bytes: &[u8]| image_kind(bytes).map(|kind| (kind.size, kind.pixels));
    let part = |kind: &[u8; 4], body: &[u8]| [&(body.len() as u32 + 8).to_be_bytes(), kind.as_slice(), body].concat();
    let size = |w: u32, h: u32| part(b"ispe", &[&[0; 4], w.to_be_bytes().as_slice(), &h.to_be_bytes()].concat());
    let heic = |parts: &[u8]| [part(b"ftyp", b"heic\0\0\0\0mif1"), part(b"free", b"ispe"), part(b"meta", &[&[0; 4], parts].concat())].concat();
    assert_eq!(pixels(&heic(&[size(512, 512), size(4032, 3024)].concat())), Some((None, Some(4032 * 3024))), "of the whole, not a tile");
    assert_eq!(pixels(&heic(&size(60_000, 60_000))), Some((None, Some(3_600_000_000))));
    for unsaid in [heic(b""), b"\0\0\0\x18ftypheic".to_vec(), part(b"ftyp", b"heic"), [part(b"ftyp", b"heic"), vec![0, 0, 0, 3, 1, 2, 3, 4]].concat()] {
        assert_eq!(pixels(&unsaid), Some((None, None)));
    }

    let entry = |tag: u16, kind: u16, value: [u8; 4]| [tag.to_be_bytes().as_slice(), &kind.to_be_bytes(), &[0, 0, 0, 1], &value].concat();
    let tiff = |entries: &[Vec<u8>]| [b"MM\0*\0\0\0\x08".as_slice(), &(entries.len() as u16).to_be_bytes(), &entries.concat()].concat();
    assert_eq!(pixels(&tiff(&[entry(0x0100, 3, [1, 44, 0, 0]), entry(0x0101, 4, [0, 0, 0, 200])])), Some((None, Some(300 * 200))));
    assert_eq!(pixels(&tiff(&[entry(0x0100, 3, [1, 44, 0, 0])])), Some((None, None)));
    assert_eq!(pixels(b"II*\0\xff\xff\xff\xff"), Some((None, None)));
}

#[test]
fn a_path_as_written_and_as_a_file() {
    let files = |path| files_meant(path, "/home/me");
    assert_eq!(files("/tmp/a.png"), [PathBuf::from("/tmp/a.png")]);
    assert_eq!(files("~/shots/a.png"), [PathBuf::from("/home/me/shots/a.png")]);
    assert_eq!(files("file:///tmp/a%20b.png"), ["/tmp/a%20b.png", "/tmp/a b.png"].map(PathBuf::from));
    assert_eq!(files("/tmp/100%.png"), [PathBuf::from("/tmp/100%.png")]);
    assert_eq!(files_meant("~/a.png", ""), Vec::<PathBuf>::new());

    let home = r"C:\Users\me";
    let on_windows = |path| files_of(path, home, true);
    assert_eq!(on_windows(r"C:\a%20b.png"), [r"C:\a%20b.png", r"C:\a b.png"].map(PathBuf::from));
    assert_eq!(on_windows("file:///C:/a.png"), [PathBuf::from("C:/a.png")]);
    assert_eq!(on_windows(r"~\a.png"), [Path::new(home).join("a.png")]);
    // Read, it would be on another computer.
    assert_eq!(on_windows("%5C%5Cserver%5Ca.png"), [PathBuf::from("%5C%5Cserver%5Ca.png")]);
    assert_eq!(on_windows(r"~/\\server\a.png"), Vec::<PathBuf>::new());
}
