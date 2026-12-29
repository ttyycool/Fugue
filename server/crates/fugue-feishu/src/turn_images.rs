//! Images a user's prompt carried, as the transcript reports them: their content hash, type and
//! size, never their bytes. A client fetches one image's bytes by hash (`block.turn_image`) when
//! it shows it; only images a transcript of this server reported can be fetched.

use base64::Engine;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

/// As Fugue Agents' `DeckTurnImage`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnImage {
    /// The first 16 hex digits of the SHA-256 of the image's bytes.
    pub hash: String,
    pub media_type: String,
    /// Pixels; 0 when the header could not be read.
    pub width: u32,
    pub height: u32,
    pub bytes: usize,
}

/// Where an image's base64 (or data URL) is in a log file.
#[derive(Debug, Clone)]
enum LineLocator {
    /// Exact byte offset of the JSONL line start (O(1) seek on fetch).
    ByteOffset(u64),
    /// 0-based line index from file start (legacy fallback).
    LineNumber(usize),
}

#[derive(Debug, Clone)]
struct Location {
    path: PathBuf,
    locator: LineLocator,
    pointer: String,
}

/// Where an image is that no log holds: a file of its own (a Codex prompt's `localImage`), or
/// bytes kept in memory (a data URL an app-server thread carried).
#[derive(Debug, Clone)]
enum Held {
    File(PathBuf),
    Bytes(std::sync::Arc<Vec<u8>>),
}

/// Bytes kept in memory at most (`Held::Bytes`); past it the oldest go.
const HELD_BYTES_LIMIT: usize = 96 * 1024 * 1024;

#[derive(Default)]
struct Registry {
    /// By where the image was found (`path|line|pointer|len`): a log read again costs a lookup.
    found: HashMap<String, TurnImage>,
    locations: HashMap<String, Location>,
    /// Images outside logs, by hash, oldest first.
    held: Vec<(String, Held)>,
    decodes: usize,
}

/// Lookups remembered before they are all dropped (they are found again from the log).
const LOOKUP_LIMIT: usize = 4000;
/// Larger images are not read.
const MAX_IMAGE_BYTES: usize = 64 * 1024 * 1024;

fn registry() -> &'static Mutex<Registry> {
    static REGISTRY: OnceLock<Mutex<Registry>> = OnceLock::new();
    REGISTRY.get_or_init(|| Mutex::new(Registry::default()))
}

pub fn hash_of(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    digest[..8].iter().map(|b| format!("{b:02x}")).collect()
}

/// How many images were decoded to learn their hash and size (tests).
pub fn decode_count() -> usize {
    registry().lock().decodes
}

/// The base64 payload of `value`: plain base64, or a `data:<type>;base64,` URL (with its type).
fn split_payload(value: &str) -> (Option<String>, &str) {
    if let Some(rest) = value.strip_prefix("data:") {
        if let Some((header, payload)) = rest.split_once(',') {
            let media = header.strip_suffix(";base64").map(String::from);
            return (media.filter(|m| !m.is_empty()), payload);
        }
    }
    (None, value)
}

/// The image whose base64 (or data URL) `value` is the string at `pointer` in line `line` of
/// the log at `path`. Remembered: the same image read again is not decoded again.
pub fn image_in_log(
    path: &Path,
    line: usize,
    pointer: &str,
    value: &str,
    media_type: Option<&str>,
) -> Option<TurnImage> {
    register_image_in_log(
        path,
        LineLocator::LineNumber(line),
        format!("{}|L{line}|{pointer}|{}", path.display(), value.len()),
        pointer,
        value,
        media_type,
    )
}

/// Same as `image_in_log`, keyed by exact file byte offset of the JSONL line so subsequent
/// `fetch` seeks directly to the line in O(1) instead of scanning from line 0.
pub fn image_in_log_at_offset(
    path: &Path,
    byte_offset: u64,
    pointer: &str,
    value: &str,
    media_type: Option<&str>,
) -> Option<TurnImage> {
    register_image_in_log(
        path,
        LineLocator::ByteOffset(byte_offset),
        format!("{}|@{byte_offset}|{pointer}|{}", path.display(), value.len()),
        pointer,
        value,
        media_type,
    )
}

fn register_image_in_log(
    path: &Path,
    locator: LineLocator,
    key: String,
    pointer: &str,
    value: &str,
    media_type: Option<&str>,
) -> Option<TurnImage> {
    if let Some(found) = registry().lock().found.get(&key) {
        return Some(found.clone());
    }
    let (url_type, payload) = split_payload(value);
    if payload.len() > MAX_IMAGE_BYTES / 3 * 4 + 4 {
        return None;
    }
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(payload)
        .ok()?;
    let (width, height) = image_dimensions(&bytes)?;
    let image = TurnImage {
        hash: hash_of(&bytes),
        media_type: sniff_media_type(&bytes)
            .map(String::from)
            .or(url_type)
            .or_else(|| media_type.map(String::from))
            .unwrap_or_else(|| "image/png".to_string()),
        width,
        height,
        bytes: bytes.len(),
    };
    let mut reg = registry().lock();
    reg.decodes += 1;
    if reg.found.len() >= LOOKUP_LIMIT {
        reg.found.clear();
    }
    reg.found.insert(key, image.clone());
    reg.locations.insert(
        image.hash.clone(),
        Location {
            path: path.to_path_buf(),
            locator,
            pointer: pointer.to_string(),
        },
    );
    Some(image)
}

fn describe(bytes: &[u8], url_type: Option<String>) -> Option<TurnImage> {
    let (width, height) = image_dimensions(bytes)?;
    Some(TurnImage {
        hash: hash_of(bytes),
        media_type: sniff_media_type(bytes).map(String::from).or(url_type).unwrap_or_else(|| "image/png".to_string()),
        width,
        height,
        bytes: bytes.len(),
    })
}

fn hold(image: &TurnImage, held: Held) {
    let mut reg = registry().lock();
    if reg.held.iter().any(|(h, _)| *h == image.hash) {
        return;
    }
    reg.held.push((image.hash.clone(), held));
    let size = |h: &Held| if let Held::Bytes(b) = h { b.len() } else { 0 };
    while reg.held.iter().map(|(_, h)| size(h)).sum::<usize>() > HELD_BYTES_LIMIT && reg.held.len() > 1 {
        reg.held.remove(0);
    }
}

/// An image file a prompt named (Codex's `localImage`): reported by hash, fetched from the file.
pub fn image_in_file(path: &Path) -> Option<TurnImage> {
    let meta = std::fs::metadata(path).ok()?;
    if !meta.is_file() || meta.len() as usize > MAX_IMAGE_BYTES {
        return None;
    }
    let bytes = std::fs::read(path).ok()?;
    let image = describe(&bytes, None)?;
    hold(&image, Held::File(path.to_path_buf()));
    Some(image)
}

/// An image given as a data URL (or bare base64) no log holds: reported by hash, its bytes kept.
pub fn image_in_memory(value: &str) -> Option<TurnImage> {
    let (url_type, payload) = split_payload(value);
    if payload.len() > MAX_IMAGE_BYTES / 3 * 4 + 4 {
        return None;
    }
    let bytes = base64::engine::general_purpose::STANDARD.decode(payload).ok()?;
    let image = describe(&bytes, url_type)?;
    hold(&image, Held::Bytes(std::sync::Arc::new(bytes)));
    Some(image)
}

/// The bytes and type of an image a transcript reported, read again from its log. None when it
/// was never reported, or the log no longer holds it.
pub fn fetch(hash: &str) -> Option<(String, Vec<u8>)> {
    use std::io::{Seek, SeekFrom};

    let held = registry().lock().held.iter().find(|(h, _)| h == hash).map(|(_, held)| held.clone());
    if let Some(held) = held {
        let bytes = match held {
            Held::File(path) => std::fs::read(path).ok()?,
            Held::Bytes(bytes) => bytes.as_ref().clone(),
        };
        if hash_of(&bytes) != hash {
            return None;
        }
        return Some((sniff_media_type(&bytes).unwrap_or("image/png").to_string(), bytes));
    }
    // An image a Cursor chat's store holds (`deck_log::cursor`).
    let Some(location) = registry().lock().locations.get(hash).cloned() else {
        return crate::deck_log::cursor::fetch_image(hash);
    };
    let mut file = std::fs::File::open(&location.path).ok()?;
    let line = match location.locator {
        LineLocator::ByteOffset(offset) => {
            file.seek(SeekFrom::Start(offset)).ok()?;
            let mut buf = String::new();
            let n = BufReader::new(file).read_line(&mut buf).ok()?;
            if n == 0 {
                return None;
            }
            buf
        }
        LineLocator::LineNumber(n) => BufReader::new(file).lines().nth(n)?.ok()?,
    };
    let value: serde_json::Value = serde_json::from_str(&line).ok()?;
    let text = value.pointer(&location.pointer)?.as_str()?;
    let (url_type, payload) = split_payload(text);
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(payload)
        .ok()?;
    if hash_of(&bytes) != hash {
        return None;
    }
    let media = sniff_media_type(&bytes)
        .map(String::from)
        .or(url_type)
        .unwrap_or_else(|| "image/png".to_string());
    Some((media, bytes))
}

/// `fetch`, with the bytes as base64 (what `block.turn_image` answers).
pub fn fetch_base64(hash: &str) -> Option<(String, String)> {
    fetch(hash).map(|(media, bytes)| {
        (
            media,
            base64::engine::general_purpose::STANDARD.encode(bytes),
        )
    })
}

pub(crate) fn sniff_media_type(bytes: &[u8]) -> Option<&'static str> {
    if bytes.starts_with(&[0x89, b'P', b'N', b'G']) {
        Some("image/png")
    } else if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
        Some("image/jpeg")
    } else if bytes.starts_with(b"GIF8") {
        Some("image/gif")
    } else if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        Some("image/webp")
    } else {
        None
    }
}

/// Width and height in pixels from the header of a PNG, JPEG, GIF or WebP file. None for
/// anything else (not an image the transcript reports).
pub fn image_dimensions(bytes: &[u8]) -> Option<(u32, u32)> {
    let be32 = |at: usize| -> Option<u32> {
        bytes
            .get(at..at + 4)
            .map(|b| u32::from_be_bytes([b[0], b[1], b[2], b[3]]))
    };
    let le16 = |at: usize| -> Option<u32> {
        bytes
            .get(at..at + 2)
            .map(|b| u16::from_le_bytes([b[0], b[1]]) as u32)
    };
    match sniff_media_type(bytes)? {
        "image/png" => Some((be32(16)?, be32(20)?)),
        "image/gif" => Some((le16(6)?, le16(8)?)),
        "image/webp" => {
            let chunk = bytes.get(12..16)?;
            match chunk {
                b"VP8X" => {
                    let w = bytes.get(24..27)?;
                    let h = bytes.get(27..30)?;
                    let w = u32::from_le_bytes([w[0], w[1], w[2], 0]) + 1;
                    let h = u32::from_le_bytes([h[0], h[1], h[2], 0]) + 1;
                    Some((w, h))
                }
                b"VP8L" => {
                    let b = bytes.get(21..25)?;
                    let bits = u32::from_le_bytes([b[0], b[1], b[2], b[3]]);
                    Some(((bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1))
                }
                b"VP8 " => Some((le16(26)? & 0x3FFF, le16(28)? & 0x3FFF)),
                _ => None,
            }
        }
        "image/jpeg" => {
            let mut at = 2;
            while at + 9 < bytes.len() {
                if bytes[at] != 0xFF {
                    return None;
                }
                let marker = bytes[at + 1];
                let length = u16::from_be_bytes([bytes[at + 2], bytes[at + 3]]) as usize;
                // Start of frame (baseline, progressive, …), not DHT/JPG/DAC.
                if (0xC0..=0xCF).contains(&marker) && ![0xC4, 0xC8, 0xCC].contains(&marker) {
                    let h = u16::from_be_bytes([bytes[at + 5], bytes[at + 6]]) as u32;
                    let w = u16::from_be_bytes([bytes[at + 7], bytes[at + 8]]) as u32;
                    return Some((w, h));
                }
                at += 2 + length;
            }
            None
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A 3 x 2 PNG.
    pub(crate) const PNG_3X2: &str = "iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAEElEQVR4nGP4z8AAQQxwFgBB0gX7h/C5SAAAAABJRU5ErkJggg==";

    #[test]
    fn png_header_gives_its_size() {
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(PNG_3X2)
            .unwrap();
        assert_eq!(image_dimensions(&bytes), Some((3, 2)));
        assert_eq!(sniff_media_type(&bytes), Some("image/png"));
        assert_eq!(image_dimensions(b"not an image at all"), None);
    }

    #[test]
    fn data_url_payload_and_type() {
        let (media, payload) = split_payload("data:image/jpeg;base64,AAAA");
        assert_eq!(media.as_deref(), Some("image/jpeg"));
        assert_eq!(payload, "AAAA");
        assert_eq!(split_payload("AAAA"), (None, "AAAA"));
    }
}
