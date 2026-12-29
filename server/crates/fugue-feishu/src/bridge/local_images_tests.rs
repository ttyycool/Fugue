use super::*;

fn card(texts: &[&str]) -> Value {
    let mut elements = vec![json!(MarkdownElement::new("**Codex** /tmp/header.png", "14px 16px 2px 16px"))];
    elements.extend(texts.iter().map(|text| json!(MarkdownElement::new(*text, "2px 16px 0px 16px"))));
    elements.push(json!({ "tag": "collapsible_panel", "elements": [{ "tag": "markdown", "content": "▸ `open /tmp/panel.png`" }] }));
    let mut footer = MarkdownElement::new("Sent to /tmp/footer.png", "0px");
    footer.element_id = Some("mention_footer".into());
    elements.push(json!(footer));
    json!({ "schema": "2.0", "body": { "elements": elements } })
}

fn image(key: &str, width: u32, height: u32) -> CardImage {
    CardImage { key: key.into(), width, height }
}

fn names(text: &str) -> Vec<String> {
    named_in(&card(&[text]))
}

/// The card's own elements: `text`, or `[key size crop]` for an image.
fn shown(card: &Value) -> Vec<String> {
    let elements = card["body"]["elements"].as_array().unwrap();
    elements[1..elements.len() - 2]
        .iter()
        .map(|e| match e["tag"].as_str() {
            Some("img") => format!("[{} {} {}]", e["img_key"].as_str().unwrap(), e["size"].as_str().unwrap(), e["scale_type"].as_str().unwrap()),
            _ => e["content"].as_str().unwrap().to_string(),
        })
        .collect()
}

fn images(list: &[(&str, usize)]) -> HashMap<String, (usize, CardImage)> {
    list.iter().map(|(path, file)| (path.to_string(), (*file, image(&format!("img_{file}"), 100, 100)))).collect()
}

#[test]
fn the_ways_a_reply_names_an_image() {
    for (text, expected) in [
        ("![Login page](/tmp/login.png)", &["/tmp/login.png"][..]),
        ("![](</tmp/my shot.png> \"title\")", &["/tmp/my shot.png"]),
        ("See [the page](/tmp/a.JPG) and [file](file:///tmp/a%20b.webp).", &["/tmp/a.JPG", "file:///tmp/a%20b.webp"]),
        ("Saved to `/tmp/a.png`, `~/shots/b.jpeg` and `/tmp/my shot.png`", &["/tmp/a.png", "~/shots/b.jpeg", "/tmp/my shot.png"]),
        ("Run `open /tmp/a.png /tmp/b.gif`", &["/tmp/a.png", "/tmp/b.gif"]),
        ("Saved to /tmp/a.png. Also ~/b.heic, and @/tmp/c.bmp", &["/tmp/a.png", "~/b.heic", "/tmp/c.bmp"]),
        ("截图在/tmp/登录页.png里，对比图是/tmp/b.png和/tmp/c.tiff。", &["/tmp/登录页.png", "/tmp/b.png", "/tmp/c.tiff"]),
        ("/tmp/a.png.webp, then /tmp/a.png and /tmp/a.png", &["/tmp/a.png.webp", "/tmp/a.png"]),
        ("| before | /tmp/a.png |\n| after | `/tmp/b.png` |", &["/tmp/a.png", "/tmp/b.png"]),
        ("[`/tmp/a.png`](/tmp/a.png)", &["/tmp/a.png"]),
        ("<font color='grey'>▎</font> see /tmp/a.png", &["/tmp/a.png"]),
    ] {
        assert_eq!(names(text), expected, "{text}");
    }
}

#[test]
fn what_names_no_image_of_this_computer() {
    for text in [
        "no path at all",
        "docs/shot.png, ./shot.png, ../a.png and `shot.png`",
        "https://example.com/a.png and ![web](https://example.com/b.png) and [web](https://example.com/c.png)",
        "/tmp/report.pdf, /tmp/a.pngx, /tmp/shots.png/readme and /tmp/.png",
        "```\n/tmp/a.png\n```",
        "before\n\n```md\n![a](/tmp/a.png)\n\n![b](/tmp/b.png)\n```\nafter",
        "~~~~\n```\n/tmp/a.png\n~~~~",
        "Write `![alt](/tmp/a.png)` for an image",
        "**› look at /tmp/prompt.png**",
        "<font color='grey'>↳ Read /tmp/result.png</font>",
        "<font color='grey'>💭 /tmp/thought.png</font>",
    ] {
        assert_eq!(names(text), Vec::<String>::new(), "{text}");
    }
}

#[test]
fn an_image_goes_under_the_paragraph_that_names_it_and_the_text_stays() {
    let text = "First.\n\nThe page is at /tmp/a.png\nand looks right.\n\n```\ncode\n\n/tmp/a.png\n```\n\nLast.";
    let out = with_images(&card(&[text]), &images(&[("/tmp/a.png", 0)])).unwrap();
    assert_eq!(
        shown(&out),
        ["First.\n\nThe page is at /tmp/a.png\nand looks right.", "[img_0 100px 100px crop_center]", "```\ncode\n\n/tmp/a.png\n```\n\nLast."]
    );
    let element = &out["body"]["elements"][2];
    assert_eq!((element["preview"].as_bool(), element["alt"]["content"].as_str()), (Some(true), Some("/tmp/a.png")));
    assert_eq!(out["body"]["elements"][1]["margin"], "2px 16px 0px 16px", "each part of the text looks as the whole did");
    assert_eq!(out["body"]["elements"][0], card(&[])["body"]["elements"][0]);
}

#[test]
fn a_markdown_image_makes_way_for_the_image() {
    let found = images(&[("/tmp/a.png", 0), ("/tmp/b.png", 1)]);
    let out = with_images(&card(&["Before.\n\n![Login page](/tmp/a.png)\n\nAfter."]), &found).unwrap();
    assert_eq!(shown(&out), ["Before.", "[img_0 100px 100px crop_center]", "<font color='grey'>Login page</font>", "After."]);
    assert_eq!(out["body"]["elements"][2]["alt"]["content"], "Login page (/tmp/a.png)");

    let out = with_images(&card(&["- ![](/tmp/a.png)\n- ![old](/tmp/gone.png)"]), &found).unwrap();
    assert_eq!(shown(&out), ["- ![old](/tmp/gone.png)", "[img_0 100px 100px crop_center]"], "one that is not there is left for the text it goes out as");

    let out = with_images(&card(&["Now ![new](/tmp/a.png), was ![](/tmp/b.png)."]), &found).unwrap();
    assert_eq!(shown(&out), ["Now 🖼 new, was 🖼 b.png.", "[img_0 100px 100px crop_center]", "[img_1 100px 100px crop_center]"]);
}

#[test]
fn a_file_shows_once_and_a_card_shows_no_more_than_its_most() {
    let found = images(&[("/tmp/a.png", 0), ("/private/tmp/a.png", 0), ("/tmp/b.png", 1)]);
    let out = with_images(&card(&["/tmp/a.png\n\n/private/tmp/a.png", "/tmp/b.png and /tmp/a.png"]), &found).unwrap();
    assert_eq!(
        shown(&out),
        ["/tmp/a.png", "[img_0 100px 100px crop_center]", "/private/tmp/a.png", "/tmp/b.png and /tmp/a.png", "[img_1 100px 100px crop_center]"]
    );

    let paths: Vec<String> = (0..9).map(|n| format!("/tmp/{n}.png")).collect();
    let many: Vec<(&str, usize)> = paths.iter().enumerate().map(|(n, path)| (path.as_str(), n)).collect();
    let out = with_images(&card(&[&paths.join("\n")]), &images(&many)).unwrap();
    assert_eq!(shown(&out).iter().filter(|e| e.starts_with("[img_")).count(), MAX_CARD_IMAGES);
    assert!(shown(&out)[0].contains("/tmp/8.png"), "the others stay paths");
}

#[test]
fn a_card_with_no_room_or_no_image_is_left_as_it_is() {
    let one = images(&[("/tmp/a.png", 0), ("/tmp/b.png", 1)]);
    assert_eq!(with_images(&card(&["nothing here"]), &one), None);
    assert_eq!(with_images(&card(&["/tmp/a.png"]), &HashMap::new()), None);

    let bytes = |card: &Value| serde_json::to_string(card).unwrap().len();
    let filler = |left: usize| {
        let plain = card(&["/tmp/a.png /tmp/b.png"]);
        card(&[&format!("/tmp/a.png /tmp/b.png {}", "x".repeat(MAX_ENCODED_CARD_BYTES - bytes(&plain) - 1 - left))])
    };
    assert_eq!(with_images(&filler(10), &one), None);
    let tight = with_images(&filler(300), &one).unwrap();
    assert!(bytes(&tight) <= MAX_ENCODED_CARD_BYTES);
    assert_eq!(shown(&tight).iter().filter(|e| e.starts_with("[img_")).count(), 1, "as many as fit");
}

#[test]
fn the_size_an_image_shows_at() {
    let size = |width, height| shown_size(&image("img_x", width, height));
    assert_eq!(size(2880, 1800), (278, 174, "crop_center"), "a computer's screenshot");
    assert_eq!(size(1179, 2556), (148, 320, "crop_center"), "a phone's");
    assert_eq!(size(4000, 4000), (278, 278, "crop_center"));
    assert_eq!(size(120, 90), (120, 90, "crop_center"), "a small one is not enlarged");
    assert_eq!(size(16, 16), (16, 16, "crop_center"));
    assert_eq!(size(200, 20), (200, 20, "crop_center"));
    assert_eq!(size(1200, 9000), (278, 320, "crop_top"), "a long page shows its start");
    assert_eq!(size(90, 1000), (90, 320, "crop_top"));
    assert_eq!(size(4000, 300), (278, 80, "crop_center"), "a long strip is no line");
    assert_eq!(size(4000, 50), (278, 50, "crop_center"));
    for (width, height) in [(1, 1), (1, 12_000), (12_000, 1), (12_000, 12_000), (279, 321)] {
        let (w, h, _) = size(width, height);
        assert!((1..=MAX_SHOWN_WIDTH).contains(&w) && (1..=MAX_SHOWN_HEIGHT).contains(&h) && w <= width && h <= height, "{width}x{height}: {w}x{h}");
    }
}

#[test]
fn a_file_is_an_image_by_its_content() {
    let png = |width: u32, height: u32| [b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR".as_slice(), &width.to_be_bytes(), &height.to_be_bytes(), &[8, 2, 0, 0, 0]].concat();
    assert_eq!(image_file(&png(300, 200)), ImageFile::Fits { extension: "png", width: 300, height: 200 });
    assert_eq!(image_file(&png(300, 12_001)), ImageFile::Redraw { longest: Some(8_000) });
    let heavy = [png(9_000, 200), vec![0; crate::im::MAX_UPLOAD_IMAGE_BYTES]].concat();
    assert_eq!(image_file(&heavy), ImageFile::Redraw { longest: Some(8_000) });
    let heavy = [png(5_000, 2_000), vec![0; crate::im::MAX_UPLOAD_IMAGE_BYTES]].concat();
    assert_eq!(image_file(&heavy), ImageFile::Redraw { longest: None });
    let gif = |side: u16| [b"GIF89a".as_slice(), &side.to_le_bytes(), &side.to_le_bytes()].concat();
    assert_eq!(image_file(&gif(2_000)), ImageFile::Fits { extension: "gif", width: 2_000, height: 2_000 });
    assert_eq!(image_file(&gif(2_001)), ImageFile::Redraw { longest: None });
    assert_eq!(image_file(b"\0\0\0\x18ftypheic\0\0"), ImageFile::Redraw { longest: None });
    for other in [b"-----BEGIN OPENSSH PRIVATE KEY-----".as_slice(), b"\x89PNG but not really an image", b"", b"PNG", &png(0, 10), b"<svg xmlns=''/>"] {
        assert_eq!(image_file(other), ImageFile::NotAnImage, "{other:?}");
    }
}

#[test]
fn a_photo_taken_upright_is_sized_as_it_is_looked_at() {
    // Start, EXIF with the orientation alone, a 400 x 300 frame.
    let jpeg = |orientation: u16, little: bool| {
        let (order, u16b, u32b): (&[u8], fn(u16) -> [u8; 2], fn(u32) -> [u8; 4]) =
            if little { (b"II", u16::to_le_bytes, u32::to_le_bytes) } else { (b"MM", u16::to_be_bytes, u32::to_be_bytes) };
        let tiff = [order, &u16b(42), &u32b(8), &u16b(1), &u16b(0x0112), &u16b(3), &u32b(1), &u16b(orientation), &[0, 0], &u32b(0)].concat();
        let exif = [b"Exif\0\0".as_slice(), &tiff].concat();
        let length = (exif.len() as u16 + 2).to_be_bytes();
        let frame = [0xFF, 0xC0, 0, 17, 8, 1, 44, 1, 144, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0];
        [&[0xFF, 0xD8, 0xFF, 0xE0, 0, 4, 1, 1, 0xFF, 0xE1], length.as_slice(), &exif, &frame].concat()
    };
    for (orientation, turned) in [(1, false), (3, false), (6, true), (8, true)] {
        for little in [true, false] {
            let (width, height) = if turned { (300, 400) } else { (400, 300) };
            assert_eq!(image_file(&jpeg(orientation, little)), ImageFile::Fits { extension: "jpg", width, height }, "{orientation} {little}");
        }
    }
}
