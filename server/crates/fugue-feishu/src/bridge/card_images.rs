//! Feishu refuses a card whose markdown shows an image that is not one of its own image keys
//! ("Failed to create card content … ErrCode: 200570; ErrMsg: card contains invalid image keys;
//! ErrorValue: image key /tmp/…/ssologin.png"), and a topic whose card it refused was sent again
//! every minute and never moved on (2026-12-17: a Codex reply with `![…](/tmp/…/ssologin.png)`,
//! once cards were made from the agent's record, where the reply's markdown is whole).
//!
//! A card going out shows such an image as text: a link for a web address, the path in code for
//! a file. An image under a Feishu key (`img_…`) stays. Should Feishu still refuse the card for
//! its images (a key it does not know), it is sent once more with every image as text.

use anyhow::Result;
use serde_json::Value;
use std::borrow::Cow;
use std::future::Future;

/// Which markdown images a card going out shows as text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AsText {
    /// Those that are not under a Feishu image key.
    Unkeyed,
    All,
}

/// `card` with the markdown images `which` names shown as text, in all its markdown elements.
/// Borrowed when nothing changes.
pub fn with_images_as_text(card: &Value, which: AsText) -> Cow<'_, Value> {
    if !any_markdown(card, &|content| rewrite(content, which).is_some()) {
        return Cow::Borrowed(card);
    }
    let mut owned = card.clone();
    rewrite_in_place(&mut owned, which);
    Cow::Owned(owned)
}

/// Whether Feishu refused a card for an image in it.
pub fn is_image_key_error(error: &anyhow::Error) -> bool {
    let text = format!("{error:#}").to_lowercase();
    text.contains("invalid image key") || text.contains("errcode: 200570")
}

/// Sends `card` with its images Feishu cannot show as text; if Feishu still refuses it for its
/// images, once more with every image as text.
pub async fn send_with_sendable_images<T, F, Fut>(card: &Value, send: F) -> Result<T>
where
    F: Fn(Value) -> Fut,
    Fut: Future<Output = Result<T>>,
{
    match send(with_images_as_text(card, AsText::Unkeyed).into_owned()).await {
        // An image element is not text here; whoever put it in the card sends it again without.
        Err(error) if is_image_key_error(&error) && with_images_as_text(card, AsText::All) != with_images_as_text(card, AsText::Unkeyed) => {
            tracing::warn!(error = %error, "Feishu refused the card for an image; sending its images as text");
            send(with_images_as_text(card, AsText::All).into_owned()).await
        }
        other => other,
    }
}

fn markdown_content(value: &Value) -> Option<&str> {
    (value.get("tag").and_then(Value::as_str) == Some("markdown")).then(|| value.get("content").and_then(Value::as_str)).flatten()
}

fn any_markdown(value: &Value, test: &dyn Fn(&str) -> bool) -> bool {
    if markdown_content(value).is_some_and(test) {
        return true;
    }
    match value {
        Value::Array(items) => items.iter().any(|item| any_markdown(item, test)),
        Value::Object(map) => map.values().any(|item| any_markdown(item, test)),
        _ => false,
    }
}

fn rewrite_in_place(value: &mut Value, which: AsText) {
    if let Some(rewritten) = markdown_content(value).and_then(|content| rewrite(content, which)) {
        if let Some(slot) = value.get_mut("content") {
            *slot = Value::String(rewritten);
        }
    }
    match value {
        Value::Array(items) => items.iter_mut().for_each(|item| rewrite_in_place(item, which)),
        Value::Object(map) => map.values_mut().for_each(|item| rewrite_in_place(item, which)),
        _ => {}
    }
}

/// `text` with its images that `which` names as text; None when it has none. Nothing inside a
/// code block or a code span, where `![…](…)` is the text itself.
fn rewrite(text: &str, which: AsText) -> Option<String> {
    if !text.contains("![") {
        return None;
    }
    let mut changed = false;
    let mut fence: Option<&str> = None;
    let lines: Vec<String> = text
        .split('\n')
        .map(|line| {
            let trimmed = line.trim_start();
            if let Some(open) = fence {
                if trimmed.starts_with(open) {
                    fence = None;
                }
                return line.to_string();
            }
            if let Some(open) = ["```", "~~~"].into_iter().find(|f| trimmed.starts_with(f)) {
                fence = Some(open);
                return line.to_string();
            }
            match rewrite_line(line, which) {
                Some(rewritten) => {
                    changed = true;
                    rewritten
                }
                None => line.to_string(),
            }
        })
        .collect();
    changed.then(|| lines.join("\n"))
}

fn rewrite_line(line: &str, which: AsText) -> Option<String> {
    let mut out = String::with_capacity(line.len());
    let mut changed = false;
    let mut in_code = false;
    let mut rest = line;
    while let Some(c) = rest.chars().next() {
        if c == '`' {
            in_code = !in_code;
        } else if !in_code && rest.starts_with("![") {
            if let Some((alt, target, len)) = image_at(rest) {
                if which == AsText::All || !target.starts_with("img_") {
                    out.push_str(&as_text(alt, target));
                    changed = true;
                    rest = &rest[len..];
                    continue;
                }
            }
        }
        out.push(c);
        rest = &rest[c.len_utf8()..];
    }
    changed.then_some(out)
}

/// The image `rest` starts with (`![alt](target)` or `![alt](target "title")`): its alt text,
/// its target and its length in bytes.
fn image_at(rest: &str) -> Option<(&str, &str, usize)> {
    let alt_end = rest.find("](")?;
    let alt = &rest[2..alt_end];
    if alt.contains('[') || alt.contains(']') {
        return None;
    }
    let after = &rest[alt_end + 2..];
    let close = after.find(')')?;
    let inside = after[..close].trim();
    let target = inside.split_whitespace().next().unwrap_or("").trim_matches(|c| c == '<' || c == '>');
    if target.is_empty() {
        return None;
    }
    Some((alt, target, alt_end + 2 + close + 1))
}

/// An image as text: a link for a web address, else its path in code after the alt text.
fn as_text(alt: &str, target: &str) -> String {
    let alt = alt.trim();
    if target.starts_with("http://") || target.starts_with("https://") {
        return format!("[🖼 {}]({target})", if alt.is_empty() { target } else { alt });
    }
    let path = target.strip_prefix("file://").unwrap_or(target).replace('`', "'");
    if alt.is_empty() {
        format!("🖼 `{path}`")
    } else {
        format!("🖼 {alt} (`{path}`)")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn card(reply: &str) -> Value {
        json!({
            "schema": "2.0",
            "body": { "elements": [
                { "tag": "markdown", "content": "**Codex**  <text_tag color='blue'>Working</text_tag>" },
                { "tag": "markdown", "content": reply },
                { "tag": "collapsible_panel", "elements": [ { "tag": "markdown", "content": "![shot](/tmp/panel.png)" } ] },
            ]}
        })
    }

    fn reply_of(card: &Value) -> &str {
        card["body"]["elements"][1]["content"].as_str().unwrap()
    }

    /// The reply Feishu refused on 2026-12-17, sent every minute after that.
    #[test]
    fn an_image_that_is_not_a_feishu_key_goes_out_as_text() {
        let refused = card("请扫码：\n\n![用飞书扫码登录本机后台浏览器](/tmp/lokidy-browser.crlBLhl1/ssologin.png)\n\n扫完告诉我。");
        let sent = with_images_as_text(&refused, AsText::Unkeyed).into_owned();
        assert_eq!(reply_of(&sent), "请扫码：\n\n🖼 用飞书扫码登录本机后台浏览器 (`/tmp/lokidy-browser.crlBLhl1/ssologin.png`)\n\n扫完告诉我。");
        assert_eq!(sent["body"]["elements"][2]["elements"][0]["content"], "🖼 shot (`/tmp/panel.png`)", "in every markdown element");

        let mixed = card("a ![](file:///tmp/a%20b.png) b ![web](https://example.com/x.png \"title\") c ![kept](img_v3_02ab_5d1e) d");
        let sent = with_images_as_text(&mixed, AsText::Unkeyed).into_owned();
        assert_eq!(reply_of(&sent), "a 🖼 `/tmp/a%20b.png` b [🖼 web](https://example.com/x.png) c ![kept](img_v3_02ab_5d1e) d");
        assert_eq!(
            reply_of(&with_images_as_text(&mixed, AsText::All)),
            "a 🖼 `/tmp/a%20b.png` b [🖼 web](https://example.com/x.png) c 🖼 kept (`img_v3_02ab_5d1e`) d"
        );
    }

    #[test]
    fn code_and_cards_without_such_images_are_left_alone() {
        let code = "Use `![alt](path.png)` for an image:\n\n```md\n![alt](path.png)\n```\n\n~~~\n![alt](other.png)\n~~~\ndone [link](https://example.com) and a lone ![ bracket";
        let mut plain = card(code);
        plain["body"]["elements"][2]["elements"][0]["content"] = json!("![ok](img_v3_key)");
        assert!(matches!(with_images_as_text(&plain, AsText::Unkeyed), Cow::Borrowed(_)), "untouched: {}", reply_of(&plain));
    }

    #[tokio::test]
    async fn a_card_feishu_still_refuses_for_an_image_goes_out_with_every_image_as_text() {
        let refusal = || anyhow::anyhow!("Feishu API error (http=400, code=230099): Failed to create card content, ext=ErrCode: 200570; ErrMsg: card contains invalid image keys; ErrorValue: image key img_unknown; ");
        assert!(is_image_key_error(&refusal()));
        assert!(!is_image_key_error(&anyhow::anyhow!("Feishu API error (http=400, code=230099): Failed to create card content, ext=ErrCode: 11310; ErrMsg: card table number over limit")));

        // A key Feishu does not know: the first send is refused, the second has no image.
        let mut unknown = card("see ![shot](img_unknown)");
        unknown["body"]["elements"][2]["elements"][0]["content"] = json!("no image");
        let calls = AtomicUsize::new(0);
        let sent = send_with_sendable_images(&unknown, |card| {
            calls.fetch_add(1, Ordering::SeqCst);
            let reply = reply_of(&card).to_string();
            async move { if reply.contains("![") { Err(refusal()) } else { Ok(reply) } }
        })
        .await
        .unwrap();
        assert_eq!((sent.as_str(), calls.load(Ordering::SeqCst)), ("see 🖼 shot (`img_unknown`)", 2));

        // Nothing of it can be shown as text: the same card is not sent twice.
        let mut element = card("no image");
        element["body"]["elements"][1] = json!({ "tag": "img", "img_key": "img_unknown" });
        element["body"]["elements"][2]["elements"][0]["content"] = json!("no image");
        let calls = AtomicUsize::new(0);
        let failed: Result<()> = send_with_sendable_images(&element, |_| {
            calls.fetch_add(1, Ordering::SeqCst);
            async move { Err(refusal()) }
        })
        .await;
        assert!(failed.is_err());
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        // Another error is not retried.
        let calls = AtomicUsize::new(0);
        let failed: Result<()> = send_with_sendable_images(&unknown, |_| {
            calls.fetch_add(1, Ordering::SeqCst);
            async { Err(anyhow::anyhow!("network down")) }
        })
        .await;
        assert!(failed.is_err());
        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }
}
