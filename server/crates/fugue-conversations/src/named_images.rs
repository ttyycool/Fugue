//! The image files a text names, and what a file is by its content. One set of rules for every
//! place the server shows a reply's images: its Feishu card (fugue-feishu's `bridge::local_images`) and the Web
//! Shell's Agents mode (fugue-web's `web_terminal::deck_images`).
//!
//! A path is found by the rules Deck finds it by (`DeckInlineImages`): the target of a Markdown
//! image or link, a code span, or a path written out, and none in a code block. Absolute paths and
//! `~/…` count everywhere; paths relative to the conversation's folder, and the `@path` of a prompt's
//! attachment, only where the caller knows that folder (`relative`).
//!
//! Where the server runs on Windows, `C:\…` and `C:/…` are absolute paths too, and `\` parts folders
//! as `/` does (`windows` below: the rules are plain text, so every platform's tests cover them). A
//! path on another computer (`\\server\…`) names nothing: to look at one would sign the user in there.

use regex::Regex;
use std::ops::Range;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use crate::turn_images::{image_dimensions, sniff_media_type};

// MARK: - Paths in a text

/// A path to an image file in a text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Named {
    /// As written.
    pub path: String,
    pub line: usize,
    /// The last line of its paragraph.
    pub paragraph_end: usize,
    /// For a Markdown image: where it is in the line, and its description.
    pub image: Option<(Range<usize>, String)>,
}

fn link_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r#"(!?)\[([^\]\n]*)\]\(\s*(<[^>\n]+>|[^)\s]+)(?:\s+"[^"\n]*")?\s*\)"#).expect("static regex"))
}

fn code_span_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"`([^`\n]+)`").expect("static regex"))
}

/// `@path` and `@"path with spaces"`, as the composer sends files.
fn mention_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r#"@(?:"([^"\n]+)"|([^\s"]+))"#).expect("static regex"))
}

/// A path up to the character that ends it; `image_end` finds where its file name does.
fn path_regex(windows: bool) -> &'static Regex {
    static RE: [OnceLock<Regex>; 2] = [OnceLock::new(), OnceLock::new()];
    RE[usize::from(windows)].get_or_init(|| {
        let start = if windows { r"~[/\\]|/|(?-u:\b)[A-Za-z]:[/\\]" } else { "~/|/" };
        Regex::new(&format!(r#"(?:{start})[^\s`'"()<>\[\]，。；：！？（）、]+"#)).expect("static regex")
    })
}

fn extension_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?i)\.(?:png|jpe?g|gif|webp|heic|heif|bmp|tiff?)").expect("static regex"))
}

fn is_word(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_'
}

/// Whether `c` parts the folders of a path.
fn is_separator(c: char, windows: bool) -> bool {
    c == '/' || windows && c == '\\'
}

/// Whether `path` starts with a drive (`C:\`, `C:/`).
fn has_drive(path: &str, windows: bool) -> bool {
    let mut start = path.chars();
    windows && start.next().is_some_and(|c| c.is_ascii_alphabetic()) && start.next() == Some(':') && start.next().is_some_and(|c| is_separator(c, true))
}

/// What follows `~/`.
fn under_home(path: &str, windows: bool) -> Option<&str> {
    path.strip_prefix('~')?.strip_prefix(|c| is_separator(c, windows))
}

/// Whether `path` starts with two separators: a URL without its scheme, or on Windows a path on
/// another computer.
fn is_elsewhere(path: &str, windows: bool) -> bool {
    let mut start = path.chars();
    (0..2).all(|_| start.next().is_some_and(|c| is_separator(c, windows)))
}

/// The end of the first image file name in `path`.
fn image_end(path: &str, windows: bool) -> Option<usize> {
    let separator = |c| is_separator(c, windows);
    let goes_on = |rest: &str| rest.starts_with(|c| is_word(c) || separator(c)) || rest.strip_prefix('.').is_some_and(|rest| rest.starts_with(is_word));
    extension_regex().find_iter(path).filter(|m| !path[..m.start()].ends_with(separator)).map(|m| m.end()).find(|end| !goes_on(&path[*end..]))
}

/// `raw` when it is the path of an image file, by its name.
fn image_path(raw: &str, relative: bool, windows: bool) -> Option<&str> {
    let raw = raw.trim();
    let path = without_file_scheme(raw, windows);
    let rooted = path.starts_with('/') || under_home(path, windows).is_some() || has_drive(path, windows);
    let taken = rooted || relative && !path.contains("://") && !path.starts_with('~');
    (taken && !is_elsewhere(path, windows) && raw.len() <= 1024 && image_end(path, windows) == Some(path.len())).then_some(raw)
}

fn without_file_scheme(raw: &str, windows: bool) -> &str {
    match raw.get(..7) {
        Some(scheme) if scheme.eq_ignore_ascii_case("file://") => path_of_url(raw[7..].strip_prefix("localhost").unwrap_or(&raw[7..]), windows),
        _ => raw,
    }
}

/// The path a `file://` URL's path means: `/C:/…` is `C:/…` on Windows.
pub(crate) fn path_of_url(path: &str, windows: bool) -> &str {
    path.strip_prefix('/').filter(|rest| has_drive(rest, windows)).unwrap_or(path)
}

/// The paths a line names, in the order it does.
fn paths_in_line(line: &str, relative: bool, windows: bool) -> Vec<(usize, String, Option<(Range<usize>, String)>)> {
    let mut found = Vec::new();
    let spans: Vec<_> = code_span_regex().captures_iter(line).filter_map(|c| Some((c.get(0)?.range(), c.get(1)?.as_str()))).collect();
    let mut taken: Vec<Range<usize>> = Vec::new();
    for link in link_regex().captures_iter(line) {
        let (Some(whole), Some(target)) = (link.get(0), link.get(3)) else { continue };
        if spans.iter().any(|(span, _)| span.contains(&whole.start())) {
            continue;
        }
        taken.push(whole.range());
        if let Some(path) = image_path(target.as_str().trim_matches(['<', '>']), relative, windows) {
            let image = (&link[1] == "!").then(|| (whole.range(), link[2].trim().to_string()));
            found.push((whole.start(), path.to_string(), image));
        }
    }
    let overlaps = |taken: &[Range<usize>], range: &Range<usize>| taken.iter().any(|t| t.start < range.end && range.start < t.end);
    for (span, code) in spans {
        if overlaps(&taken, &span) {
            continue;
        }
        // With a space in it, only a rooted one is a path as a whole.
        match image_path(code, relative && !code.trim().contains(char::is_whitespace), windows) {
            Some(path) => found.push((span.start, path.to_string(), None)),
            // A command (`open /tmp/a.png`): its paths.
            None => found.extend(code.split_whitespace().filter_map(|word| image_path(word, false, windows)).map(|path| (span.start, path.to_string(), None))),
        }
        taken.push(span);
    }
    for mention in mention_regex().captures_iter(line).filter(|_| relative) {
        let (Some(whole), Some(path)) = (mention.get(0), mention.get(1).or(mention.get(2))) else { continue };
        if overlaps(&taken, &whole.range()) || line[..whole.start()].ends_with(is_word) {
            continue;
        }
        let path = match mention.get(1) {
            Some(_) => Some(path.as_str()),
            // What follows it without a space is not its own ("@shot.png, …").
            None => image_end(path.as_str(), windows).map(|end| &path.as_str()[..end]),
        };
        if let Some(path) = path.and_then(|path| image_path(path, true, windows)) {
            found.push((whole.start(), path.to_string(), None));
            taken.push(whole.range());
        }
    }
    for path in path_regex(windows).find_iter(line) {
        let after_word = line[..path.start()].ends_with(|c| is_word(c) || is_separator(c, windows) || matches!(c, '.' | '~'));
        if after_word || overlaps(&taken, &path.range()) {
            continue;
        }
        // One run of text may hold several ("/tmp/a.png和/tmp/b.png").
        let run = &line[..path.end()];
        let mut at = path.start();
        while let Some(end) = image_end(&run[at..], windows).map(|end| at + end) {
            if let Some(path) = image_path(&run[at..end], false, windows) {
                found.push((at, path.to_string(), None));
            }
            let Some(next) = path_regex(windows).find_at(run, end) else { break };
            at = next.start();
        }
    }
    found.sort_by_key(|(at, ..)| *at);
    found
}

/// The image paths `text` names outside code blocks, in order; none in a line `counts` refuses.
pub fn named_in_text(text: &str, relative: bool, counts: impl Fn(&str) -> bool) -> Vec<Named> {
    named_in(text, relative, cfg!(windows), counts)
}

fn named_in(text: &str, relative: bool, windows: bool, counts: impl Fn(&str) -> bool) -> Vec<Named> {
    if !(relative || text.contains(|c| is_separator(c, windows))) || !extension_regex().is_match(text) {
        return Vec::new();
    }
    let lines: Vec<&str> = text.split('\n').collect();
    let mut found: Vec<Named> = Vec::new();
    // The paths of the paragraph being read start here.
    let mut paragraph = 0;
    let mut fence: Option<String> = None;
    for (at, line) in lines.iter().enumerate() {
        let trimmed = line.trim();
        if let Some(open) = &fence {
            if trimmed.starts_with(open.as_str()) {
                fence = None;
            }
            continue;
        }
        let mark = ['`', '~'].into_iter().find(|mark| trimmed.chars().take_while(|c| c == mark).count() >= 3);
        if mark.is_some() || trimmed.is_empty() {
            paragraph = found.len();
            fence = mark.map(|mark| trimmed.chars().take_while(|c| *c == mark).collect());
            continue;
        }
        if counts(line) {
            found.extend(paths_in_line(line, relative, windows).into_iter().map(|(_, path, image)| Named { path, line: at, paragraph_end: at, image }));
        }
        found[paragraph..].iter_mut().for_each(|named| named.paragraph_end = at);
    }
    found
}

/// The home folder of the user the server runs as (what `~` means), empty when it is not known.
pub fn home_dir() -> String {
    std::env::var("HOME")
        .or_else(|_| std::env::var("USERPROFILE"))
        .unwrap_or_default()
}

/// The files `path` may mean, as it is written and with `%20` and the like read. A relative one
/// stays relative.
pub fn files_meant(path: &str, home: &str) -> Vec<PathBuf> {
    files_of(path, home, cfg!(windows))
}

fn files_of(path: &str, home: &str, windows: bool) -> Vec<PathBuf> {
    let path = without_file_scheme(path, windows);
    let decoded = percent_decoded(path).filter(|decoded| decoded != path);
    [Some(path.to_string()), decoded]
        .into_iter()
        .flatten()
        // Read, too, it is on this computer.
        .filter(|path| !windows || !is_elsewhere(under_home(path, windows).unwrap_or(path), windows))
        .filter_map(|path| match under_home(&path, windows) {
            Some(rest) => (!home.is_empty()).then(|| Path::new(home).join(rest)),
            None => Some(PathBuf::from(path)),
        })
        .collect()
}

fn percent_decoded(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut at = 0;
    while at < bytes.len() {
        let hex = (bytes[at] == b'%').then(|| text.get(at + 1..at + 3)).flatten().and_then(|hex| u8::from_str_radix(hex, 16).ok());
        out.push(hex.unwrap_or(bytes[at]));
        at += if hex.is_some() { 3 } else { 1 };
    }
    String::from_utf8(out).ok()
}

// MARK: - Image files

/// What an image file is, by its content.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ImageKind {
    pub media_type: &'static str,
    /// Its size as it is looked at. None for a HEIC or TIFF, which may be turned.
    pub size: Option<(u32, u32)>,
    /// How many pixels it has. None when the bytes do not say (the start of a HEIC or TIFF may not).
    pub pixels: Option<u64>,
}

/// The image `bytes`, a file or its start, are; None for anything else, an SVG included: that is a
/// document, with scripts, and not an image whose content can be told from its first bytes.
pub fn image_kind(bytes: &[u8]) -> Option<ImageKind> {
    let sized = |media_type, (width, height)| ImageKind { media_type, size: Some((width, height)), pixels: Some(u64::from(width) * u64::from(height)) };
    let unsized_kind = |media_type, pixels| Some(ImageKind { media_type, size: None, pixels });
    let media_type = match sniff_media_type(bytes) {
        Some("image/png") if bytes.get(12..16) != Some(b"IHDR") => return None,
        Some("image/gif") if !bytes.starts_with(b"GIF87a") && !bytes.starts_with(b"GIF89a") => return None,
        Some(media_type) => media_type,
        None if bytes.get(4..8) == Some(b"ftyp") && bytes.get(8..12).is_some_and(|b| [b"heic", b"heix", b"mif1"].iter().any(|k| *k == b)) => {
            return unsized_kind("image/heic", heic_pixels(bytes));
        }
        None if bytes.starts_with(b"II*\0") || bytes.starts_with(b"MM\0*") => {
            return unsized_kind("image/tiff", tiff_value(bytes, 0x0100).zip(tiff_value(bytes, 0x0101)).map(|(w, h)| u64::from(w) * u64::from(h)));
        }
        None => return bitmap_size(bytes).map(|size| sized("image/bmp", size)),
    };
    let (width, height) = image_dimensions(bytes).filter(|(w, h)| *w > 0 && *h > 0)?;
    let turned = media_type == "image/jpeg" && is_turned(bytes);
    Some(sized(media_type, if turned { (height, width) } else { (width, height) }))
}

/// The size of a BMP. `BM` alone starts many a text: its header has to be one, too.
fn bitmap_size(bytes: &[u8]) -> Option<(u32, u32)> {
    let u16_at = |at: usize| bytes.get(at..at + 2).map(|b| u16::from_le_bytes([b[0], b[1]]));
    let u32_at = |at: usize| bytes.get(at..at + 4).map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]));
    let (width, height, planes) = match u32_at(14).filter(|_| bytes.starts_with(b"BM"))? {
        12 => (u16_at(18)?.into(), u16_at(20)?.into(), u16_at(22)?),
        // A negative height: its rows go from the top.
        40 | 52 | 56 | 64 | 108 | 124 => (u32_at(18)?, (u32_at(22)? as i32).unsigned_abs(), u16_at(26)?),
        _ => return None,
    };
    (planes == 1 && width > 0 && height > 0).then_some((width, height))
}

/// The most pixels an image in a HEIC has, by the sizes (`ispe`) its `meta` box gives: that of the whole
/// and, where it is made of tiles, of each.
fn heic_pixels(bytes: &[u8]) -> Option<u64> {
    let u32_at = |at: usize| bytes.get(at..at + 4).map(|b| u32::from_be_bytes([b[0], b[1], b[2], b[3]]));
    let mut at = 0;
    loop {
        // A box: its length, its kind; a length of 1 is written after them, in 8 bytes, and 0 is the rest.
        let length = match u32_at(at)? {
            0 => bytes.len() - at,
            1 => usize::try_from(u64::from(u32_at(at + 8)?) << 32 | u64::from(u32_at(at + 12)?)).ok()?,
            length => length as usize,
        };
        let end = at.checked_add(length).filter(|_| length >= 8)?;
        if bytes.get(at + 4..at + 8)? == b"meta" {
            let meta = &bytes[at..end.min(bytes.len())];
            let sizes = meta.windows(4).enumerate().filter(|(_, kind)| kind == b"ispe").filter_map(|(k, _)| Some(u64::from(u32_at(at + k + 8)?) * u64::from(u32_at(at + k + 12)?)));
            return sizes.max().filter(|pixels| *pixels > 0);
        }
        at = end;
    }
}

/// A number the first directory of a TIFF has under `tag`.
fn tiff_value(tiff: &[u8], tag: u16) -> Option<u32> {
    let little = tiff.starts_with(b"II");
    let u16_at = |at: usize| tiff.get(at..at + 2).map(|b| if little { u16::from_le_bytes([b[0], b[1]]) } else { u16::from_be_bytes([b[0], b[1]]) });
    let u32_at = |at: usize| tiff.get(at..at + 4).map(|b| {
        let b = [b[0], b[1], b[2], b[3]];
        if little { u32::from_le_bytes(b) } else { u32::from_be_bytes(b) }
    });
    let entries = u32_at(4)? as usize;
    let entry = (0..u16_at(entries)? as usize).map(|n| entries + 2 + n * 12).find(|entry| u16_at(*entry) == Some(tag))?;
    // Two bytes or four, by its type.
    if u16_at(entry + 2)? == 4 { u32_at(entry + 8) } else { u16_at(entry + 8).map(u32::from) }
}

/// Whether a JPEG is to be looked at turned a quarter (its EXIF orientation is 5 to 8), as a
/// phone's portrait photos are.
fn is_turned(jpeg: &[u8]) -> bool {
    let orientation = || -> Option<u32> {
        let mut at = 2;
        loop {
            let segment = jpeg.get(at..at + 4)?;
            let length = u16::from_be_bytes([segment[2], segment[3]]) as usize;
            if segment[0] != 0xFF || segment[1] == 0xDA {
                return None;
            }
            let body = jpeg.get(at + 4..at + 2 + length)?;
            at += 2 + length;
            let Some(tiff) = body.strip_prefix(b"Exif\0\0").filter(|_| segment[1] == 0xE1) else { continue };
            return tiff_value(tiff, 0x0112);
        }
    };
    orientation().is_some_and(|o| (5..=8).contains(&o))
}

#[cfg(test)]
#[path = "named_images_tests.rs"]
mod tests;
