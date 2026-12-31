//! The images of this computer a reply names, shown in its card under the paragraph that names
//! them: which of a card's texts are the reply, what Feishu takes of a file, how large the images
//! show and where they go. Finding the files, uploading them and sending the card is `sync::images`.
//!
//! Which paths a text names and what a file is are `named_images`' rules, here for absolute paths
//! and `~/…` only. The path's text stays; a Markdown image makes way for the image.
//!
//! Feishu gets the image as it is, and only its size in the card is set: `size` with a crop mode
//! holds however wide the card is, and a tap opens the whole image.

use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::ops::Range;
use std::path::Path;

use crate::card20::{MarkdownElement, MAX_ENCODED_CARD_BYTES};
use fugue_conversations::named_images::{image_kind, Named};

/// The largest an image shows in a card, in the card's pixels. The width is the one Feishu gives
/// its own compact images, which a phone's card has room for; a computer's is far wider.
pub const MAX_SHOWN_WIDTH: u32 = 278;
pub const MAX_SHOWN_HEIGHT: u32 = 320;
/// An image that would show narrower or lower than this at full length is cropped instead.
const MIN_SHOWN_SIDE: u32 = 80;
/// The images one card shows; Deck shows as many under a paragraph.
pub const MAX_CARD_IMAGES: usize = 6;

/// An image Feishu has: its key, and its size as it is looked at.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CardImage {
    pub key: String,
    pub width: u32,
    pub height: u32,
}

/// A line the card shows that is not the agent's reply: the prompt, and the grey lines (a tool's
/// result, thinking, timings) but for the bar of a boxed note.
fn is_not_reply(line: &str) -> bool {
    let line = line.trim_start();
    line.starts_with("**› ") || (line.starts_with("<font color='grey'>") && !line.starts_with("<font color='grey'>▎"))
}

/// The image paths `text`, an element's, names outside code blocks, in order.
fn named_in_text(text: &str) -> Vec<Named> {
    fugue_conversations::named_images::named_in_text(text, false, |line| !is_not_reply(line))
}

/// The text of a card's element when it may be the agent's reply: markdown on the card itself,
/// not its header line, its footer or a tool panel's content.
fn reply_text(at: usize, element: &Value) -> Option<&str> {
    let is_reply = at > 0 && element["tag"] == "markdown" && element.get("element_id").is_none();
    is_reply.then(|| element["content"].as_str()).flatten()
}

fn elements_of(card: &Value) -> &[Value] {
    card.pointer("/body/elements").and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default()
}

/// The image paths the reply in `card` names, as written, each once.
pub fn named_in(card: &Value) -> Vec<String> {
    let mut seen = HashSet::new();
    let texts = elements_of(card).iter().enumerate().filter_map(|(at, element)| reply_text(at, element));
    texts.flat_map(named_in_text).map(|named| named.path).filter(|path| seen.insert(path.clone())).collect()
}

// MARK: - Image files

/// What a file is, by its content.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImageFile {
    /// An image Feishu takes as it is.
    Fits { extension: &'static str, width: u32, height: u32 },
    /// An image to redraw for Feishu: too large, or of a kind whose size is not read here. The
    /// longer side to scale to, if it is to be scaled.
    Redraw { longest: Option<u32> },
    NotAnImage,
}

/// Feishu's limits for an image (`im/v1/images`), and for a GIF.
const MAX_SIDE: u32 = 12_000;
const MAX_GIF_SIDE: u32 = 2_000;
/// The longer side an image too large for Feishu is redrawn with.
const REDRAWN_SIDE: u32 = 8_000;

pub fn image_file(bytes: &[u8]) -> ImageFile {
    let Some(kind) = image_kind(bytes) else { return ImageFile::NotAnImage };
    let (extension, (width, height)) = match (kind.media_type, kind.size) {
        ("image/png", Some(size)) => ("png", size),
        ("image/jpeg", Some(size)) => ("jpg", size),
        ("image/gif", Some(size)) => ("gif", size),
        ("image/webp", Some(size)) => ("webp", size),
        // HEIC, TIFF and BMP.
        _ => return ImageFile::Redraw { longest: None },
    };
    let longest = width.max(height);
    let too_long = longest > if extension == "gif" { MAX_GIF_SIDE } else { MAX_SIDE };
    if too_long || bytes.len() > crate::im::MAX_UPLOAD_IMAGE_BYTES {
        return ImageFile::Redraw { longest: (longest > REDRAWN_SIDE).then_some(REDRAWN_SIDE) };
    }
    ImageFile::Fits { extension, width, height }
}

// MARK: - Images in the card

/// The size an image shows at and how it is cropped to it: scaled down to fit the box, never up.
/// A long page would be a line then, so its start is shown as wide as the box; a long strip shows
/// its middle (Feishu crops from the top or around the centre only).
fn shown_size(image: &CardImage) -> (u32, u32, &'static str) {
    let (width, height) = (f64::from(image.width.max(1)), f64::from(image.height.max(1)));
    let scale = (f64::from(MAX_SHOWN_WIDTH) / width).min(f64::from(MAX_SHOWN_HEIGHT) / height).min(1.0);
    let fitted = |side: f64| ((side * scale).round() as u32).max(1);
    let (fitted_width, fitted_height) = (fitted(width), fitted(height));
    if fitted_width < MIN_SHOWN_SIDE.min(image.width) {
        (image.width.min(MAX_SHOWN_WIDTH), fitted_height, "crop_top")
    } else if fitted_height < MIN_SHOWN_SIDE.min(image.height) {
        (fitted_width, image.height.min(MIN_SHOWN_SIDE), "crop_center")
    } else {
        (fitted_width, fitted_height, "crop_center")
    }
}

fn image_element(image: &CardImage, description: &str) -> Value {
    let (width, height, crop) = shown_size(image);
    json!({
        "tag": "img",
        "img_key": image.key,
        "alt": { "tag": "plain_text", "content": description.chars().take(300).collect::<String>() },
        "scale_type": crop,
        "size": format!("{width}px {height}px"),
        "preview": true,
        "margin": "2px 16px 0px 16px",
    })
}

/// `card` with the images of `images` (by the path as written: a number for its file, and the
/// image) under the paragraphs that name them, each file once and as many as Feishu's limit for
/// a card leaves room for. None when it shows none.
pub fn with_images(card: &Value, images: &HashMap<String, (usize, CardImage)>) -> Option<Value> {
    (1..=MAX_CARD_IMAGES.min(images.len())).rev().find_map(|most| {
        let shown = with_at_most(card, images, most)?;
        (serde_json::to_string(&shown).ok()?.len() <= MAX_ENCODED_CARD_BYTES).then_some(shown)
    })
}

fn with_at_most(card: &Value, images: &HashMap<String, (usize, CardImage)>, most: usize) -> Option<Value> {
    let mut used: HashSet<usize> = HashSet::new();
    let mut elements: Vec<Value> = Vec::new();
    for (at, element) in elements_of(card).iter().enumerate() {
        let shown: Vec<(Named, &CardImage)> = reply_text(at, element)
            .map(named_in_text)
            .unwrap_or_default()
            .into_iter()
            .filter_map(|named| {
                let (file, image) = images.get(&named.path)?;
                (used.len() < most && used.insert(*file)).then_some((named, image))
            })
            .collect();
        if shown.is_empty() {
            elements.push(element.clone());
        } else {
            elements.extend(split_at_images(element, &shown));
        }
    }
    if used.is_empty() {
        return None;
    }
    let mut out = card.clone();
    *out.pointer_mut("/body/elements")? = Value::Array(elements);
    Some(out)
}

/// The elements a markdown element becomes with `shown` in it.
fn split_at_images(element: &Value, shown: &[(Named, &CardImage)]) -> Vec<Value> {
    let mut out: Vec<Value> = Vec::new();
    let mut text: Vec<String> = Vec::new();
    let flush = |text: &mut Vec<String>, out: &mut Vec<Value>| {
        let joined = std::mem::take(text).join("\n");
        if !joined.trim().is_empty() {
            let mut part = element.clone();
            part["content"] = json!(joined.trim_matches('\n'));
            out.push(part);
        }
    };
    let mut captions: HashSet<usize> = HashSet::new();
    for (at, line) in element["content"].as_str().unwrap_or_default().split('\n').enumerate() {
        match without_images(line, shown.iter().map(|(named, _)| named).filter(|named| named.line == at)) {
            Some(line) => text.push(line),
            None => {
                captions.insert(at);
            }
        }
        let mut here = shown.iter().filter(|(named, _)| named.paragraph_end == at).peekable();
        if here.peek().is_some() {
            flush(&mut text, &mut out);
        }
        for (named, image) in here {
            let about = named.image.as_ref().map(|(_, about)| about.as_str()).filter(|about| !about.is_empty());
            let description = about.map_or_else(|| named.path.clone(), |about| format!("{about} ({})", named.path));
            out.push(image_element(image, &description));
            if let Some(about) = about.filter(|_| captions.contains(&named.line)) {
                let mut caption = MarkdownElement::new(format!("<font color='grey'>{about}</font>"), "0px 16px 0px 16px");
                caption.text_size = "notation".into();
                out.push(json!(caption));
            }
        }
    }
    flush(&mut text, &mut out);
    out
}

/// `line` without the Markdown images shown below it: their description in the middle of a
/// sentence, and nothing for a line that held nothing else.
fn without_images<'a>(line: &str, shown: impl Iterator<Item = &'a Named>) -> Option<String> {
    let images: Vec<(&Range<usize>, &str, &str)> =
        shown.filter_map(|named| named.image.as_ref().map(|(at, about)| (at, about.as_str(), named.path.as_str()))).collect();
    if images.is_empty() {
        return Some(line.to_string());
    }
    let (mut left, mut described) = (String::new(), String::new());
    let mut from = 0;
    for (at, about, path) in images {
        let before = &line[from..at.start];
        left.push_str(before);
        let name = if about.is_empty() { Path::new(path).file_name().and_then(|name| name.to_str()).unwrap_or(path) } else { about };
        described.push_str(&format!("{before}🖼 {name}"));
        from = at.end;
    }
    left.push_str(&line[from..]);
    described.push_str(&line[from..]);
    let bare = left.chars().all(|c| c.is_whitespace() || c.is_ascii_digit() || "-*+•.)".contains(c));
    (!bare).then_some(described)
}

#[cfg(test)]
#[path = "local_images_tests.rs"]
mod tests;
