//! The page's own styles and scripts as files of their own.
//!
//! The page is one document in its source and in the Mac app, 430 KB, and it is never kept by the
//! browser (`no-store`: it holds the session and the tree). Most of it is the same at every load:
//! its style sheet and three of its scripts, which nothing of the request goes into. This server
//! takes those out and names each by its hash, so the browser keeps them, compiled scripts
//! included, and a load asks only for what changed: about a quarter of the page, in one or two
//! round trips on a new connection where the whole took four. An upgrade that changes a part gives
//! it another address.
//!
//! A page read from `FUGUE_DEBUG_WEB_SHELL_PAGE` stays in one piece.

use super::{asset_version, HashedAsset, PLACEHOLDERS};
use std::io::Write;

/// A smaller part is not worth a request of its own.
const PART_FROM_BYTES: usize = 4096;

pub(super) struct PagePart {
    pub name: String,
    pub content_type: &'static str,
    pub asset: HashedAsset,
    pub gz: Vec<u8>,
}

/// The page template without its parts, each named in its place, and the parts. A block stays in
/// the page when its tag has attributes, when it is small, or when a placeholder is in it.
pub(super) fn take(raw: &str) -> (String, Vec<PagePart>) {
    let mut page = String::with_capacity(raw.len());
    let mut parts = Vec::new();
    let mut rest = raw;
    while let Some((at, open, close)) = [("<style>", "</style>"), ("<script>", "</script>")]
        .into_iter()
        .filter_map(|(open, close)| rest.find(open).map(|at| (at, open, close)))
        .min()
    {
        let body_at = at + open.len();
        let Some(len) = rest[body_at..].find(close) else { break };
        let (body, end) = (&rest[body_at..body_at + len], body_at + len + close.len());
        let css = open == "<style>";
        // An address in a style sheet is relative to the sheet, which is beside the other assets.
        let body = if css { body.replace("__ASSET_BASE__/", "") } else { body.to_string() };
        page.push_str(&rest[..at]);
        if body.len() < PART_FROM_BYTES || PLACEHOLDERS.iter().any(|p| body.contains(p)) {
            page.push_str(&rest[at..end]);
        } else {
            let part = PagePart::new(parts.len() + 1, css, body);
            let (name, sri) = (&part.name, &part.asset.integrity);
            let address = format!("__ASSET_BASE__/{name}?v={}", asset_version(sri));
            let rest_of_tag = format!("integrity=\"{sri}\" crossorigin=\"anonymous\"");
            page.push_str(&if css {
                format!("<link rel=\"stylesheet\" href=\"{address}\" {rest_of_tag}>")
            } else {
                format!("<script src=\"{address}\" {rest_of_tag}></script>")
            });
            parts.push(part);
        }
        rest = &rest[end..];
    }
    page.push_str(rest);
    (page, parts)
}

impl PagePart {
    fn new(number: usize, css: bool, body: String) -> Self {
        let mut packer = flate2::write::GzEncoder::new(Vec::with_capacity(body.len() / 3), flate2::Compression::best());
        let gz = packer.write_all(body.as_bytes()).and_then(|()| packer.finish()).unwrap_or_default();
        Self {
            name: format!("page-{number}.{}", if css { "css" } else { "js" }),
            content_type: if css { "text/css; charset=utf-8" } else { "application/javascript; charset=utf-8" },
            asset: HashedAsset::new(body.into_bytes()),
            gz,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The parts put back where they are named give the page as it was, and what the request goes
    /// into stays in the page.
    #[test]
    fn the_parts_and_the_page_are_the_whole_page() {
        let raw = String::from_utf8(super::super::gunzip(super::super::TEMPLATE_GZ).unwrap()).unwrap();
        let (page, parts) = take(&raw);
        assert_eq!(parts.iter().map(|p| p.name.as_str()).collect::<Vec<_>>(), ["page-1.css", "page-2.js", "page-3.js", "page-4.js"]);
        assert!(page.len() * 3 < raw.len(), "{} of {} bytes left in the page", page.len(), raw.len());
        let mut whole = page.clone();
        for part in &parts {
            let body = std::str::from_utf8(&part.asset.plain).unwrap();
            assert!(!PLACEHOLDERS.iter().any(|p| body.contains(p)), "{}", part.name);
            assert_eq!(super::super::gunzip(&part.gz).unwrap(), part.asset.plain, "{}", part.name);
            let at = whole.find(&part.name).unwrap();
            let from = whole[..at].rfind('<').unwrap();
            let css = part.name.ends_with(".css");
            let end = if css { ">" } else { "</script>" };
            let to = at + whole[at..].find(end).unwrap() + end.len();
            assert!(whole[from..to].contains(&part.asset.integrity), "{}", &whole[from..to]);
            let block = if css {
                format!("<style>{}</style>", body.replace("url(", "url(__ASSET_BASE__/"))
            } else {
                format!("<script>{body}</script>")
            };
            whole.replace_range(from..to, &block);
        }
        assert!(whole == raw, "the page put together again differs from its source");
        for kept in ["var NAV=__NAV_TOKEN__", "__TREE_JSON__", "__PREFS_JSON__", "<script type=\"text/css\" id=\"dk-css\">"] {
            assert!(page.contains(kept), "{kept}");
        }
    }

    #[test]
    fn a_block_with_a_placeholder_or_a_small_one_stays_in_the_page() {
        let long = "x".repeat(PART_FROM_BYTES);
        let raw = format!("<style>a{{}}</style><script>var a=__NAV_TOKEN__;{long}</script><script>{long}</script><script src=\"a.js\"></script><p>");
        let (page, parts) = take(&raw);
        assert_eq!(parts.len(), 1);
        assert_eq!(parts[0].asset.plain, long.as_bytes());
        assert!(page.starts_with(&format!("<style>a{{}}</style><script>var a=__NAV_TOKEN__;{long}</script><script src=\"__ASSET_BASE__/page-1.js?v=sha384")));
        assert!(page.ends_with("crossorigin=\"anonymous\"></script><script src=\"a.js\"></script><p>"), "{page}");
    }
}
