//! Log turns carry metadata only. Resolve their bytes on the originating host.
//! A prompt still awaiting delivery can share the composer's in-memory image.
use super::*;
use base64::{engine::general_purpose::STANDARD, Engine};
use fugue_conversations::turn_images;
use std::sync::LazyLock;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Photo {
    pub hash: String,
    pub width: u32,
    pub height: u32,
    pub inline: Option<Arc<gpui::Image>>,
    pub token: Option<String>,
}
const MAX_BYTES: usize = 64 * 1024 * 1024;
pub(super) fn metadata(turn: &Value) -> Vec<Photo> {
    turn["images"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|item| {
            let hash = item["hash"].as_str()?;
            if hash.len() != 16 || !hash.bytes().all(|b| b.is_ascii_hexdigit()) {
                return None;
            }
            let size = |k: &str| {
                item[k]
                    .as_u64()
                    .and_then(|n| u32::try_from(n).ok())
                    .unwrap_or(0)
            };
            Some(Photo {
                hash: hash.to_ascii_lowercase(),
                width: size("width"),
                height: size("height"),
                inline: None,
                token: None,
            })
        })
        .collect()
}
fn reply(hash: &str, data: &Value) -> Option<Vec<u8>> {
    if data["hash"].as_str()? != hash {
        return None;
    }
    let encoded = data["data"].as_str()?;
    if encoded.len() > MAX_BYTES.div_ceil(3) * 4 {
        return None;
    }
    let raw = STANDARD.decode(encoded).ok()?;
    (raw.len() <= MAX_BYTES && turn_images::hash_of(&raw) == hash).then_some(raw)
}
impl Photo {
    pub(crate) fn read(&self, target: Option<&Target>) -> Option<Vec<u8>> {
        if let Some(bytes) = &self.inline {
            return Some(bytes.bytes().to_vec());
        }
        match &target?.origin {
            Origin::Host(client, block) => {
                let data = client
                    .call_rpc(
                        "block.turn_image",
                        serde_json::json!({"block_id":block,"hash":self.hash}),
                    )
                    .ok()?;
                reply(&self.hash, &data)
            }
            Origin::Local(_) => turn_images::fetch(&self.hash).map(|(_, data)| data),
        }
    }
}
impl Message {
    pub(crate) fn bubble_text(&self) -> std::borrow::Cow<'_, str> {
        if self.images.is_empty() {
            return std::borrow::Cow::Borrowed(&self.text);
        }
        let mut text = self.text.clone();
        for photo in &self.images {
            if let Some(token) = &photo.token {
                text = text.replace(token, "");
            }
        }
        std::borrow::Cow::Owned(display_text(text.trim(), self.images.len()))
    }
}
// A session can start with image #37. Number distinct references from one
// within the bubble, retaining only references embedded in a sentence.
fn display_text(text: &str, count: usize) -> String {
    static TOKEN: LazyLock<regex::Regex> =
        LazyLock::new(|| regex::Regex::new(r"(?i)\[(?:Image #?\d+|图片)\]").unwrap());
    let mut names = std::collections::HashMap::new();
    let mut out = String::new();
    let mut cursor = 0;
    let mut before = false;
    let mut last_text = 0;
    for token in TOKEN.find_iter(text) {
        if !text[cursor..token.start()].trim().is_empty() {
            last_text = token.start()
        }
        cursor = token.end();
    }
    if !text[cursor..].trim().is_empty() {
        last_text = text.len()
    }
    cursor = 0;
    for token in TOKEN.find_iter(text) {
        let n = names.len() + 1;
        let ordinal = names.entry(token.as_str()).or_insert(n);
        let piece = &text[cursor..token.start()];
        before |= !piece.trim().is_empty();
        out.push_str(piece);
        cursor = token.end();
        if count > 1 && before && cursor < last_text {
            out.push_str(&format!("[图{ordinal}]"));
        } else if text[cursor..].starts_with(' ') {
            cursor += 1;
        } else if out.ends_with(' ') {
            out.pop();
        }
    }
    out.push_str(&text[cursor..]);
    out.trim().into()
}
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn numbers_are_per_turn_and_placeholders_never_leave_an_empty_label() {
        assert_eq!(display_text("[Image #11] hello [图片]", 2), "hello");
        assert_eq!(
            display_text(
                "比较 [Image #9] 和 [Image #10] 的色彩 [Image #9] 是否相同",
                2
            ),
            "比较 [图1] 和 [图2] 的色彩 [图1] 是否相同"
        );
        assert_eq!(display_text("[Image 1]", 1), "");
        assert_eq!(display_text("A [图片] B", 1), "A B");
    }
    #[test]
    fn image_only_messages_keep_metadata_out_of_find() {
        let data = json!({"source":"track_a_claude","turns":[{"kind":"user","id":"1","images":[{"hash":"aabbccddeeff0123","width":300,"height":225},{"hash":"bad"}]}]});
        let messages = deck_messages(&data).unwrap();
        assert_eq!(messages.len(), 1);
        assert_eq!(messages[0].images.len(), 1);
        assert_eq!(messages[0].images[0].width, 300);
        assert!(messages[0].bubble_text().is_empty());
        assert!(server_messages(&data).unwrap().is_empty());
    }
    #[test]
    fn a_mismatched_reply_is_not_cached_under_the_requested_image() {
        let hash = turn_images::hash_of(b"example");
        let mut data = json!({"hash":hash,"data":STANDARD.encode(b"example")});
        assert_eq!(reply(&hash, &data).unwrap(), b"example");
        data["data"] = json!(STANDARD.encode(b"different"));
        assert!(reply(&hash, &data).is_none());
        assert!(reply("aabbccddeeff0123", &data).is_none());
    }
}
