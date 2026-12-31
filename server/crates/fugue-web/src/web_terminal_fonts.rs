//! The Mac app's Symbols Nerd Font for the Web Shell page, so the page draws a prompt's icons
//! (Nerd Font private-use glyphs: folders, branches, powerline marks) as the app does.
//!
//! The app draws a private-use glyph from the user's font, else the user's fallback fonts, else
//! the font it bundles (`shared/resources/SymbolFonts/SymbolsNerdFont-Regular.ttf.lzfse`,
//! `TerminalCustomGlyphs.resolve` and `bundledSymbolsFont`). The server runs
//! without the app (on Linux too), so it embeds the same font: `assets/symbols-nerd-font.ttf.gz` is
//! that TTF, decompressed and gzipped (WebShellServerAssetsTests checks it is the app's, and
//! writes it again with FUGUE_WRITE_SERVER_WEB_ASSETS=1). The page names it in an `@font-face`
//! limited to private-use code points (the ones the app draws from it, `TerminalCustomGlyphs`),
//! after the user's font, so a browser fetches it only when a terminal shows one of them.
//!
//! Symbols Nerd Font: Copyright (c) 2014 Ryan L McIntyre, MIT License; the license is served
//! beside the font (`/_assets/symbols-nerd-font-LICENSE`).

use axum::body::Body;
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use std::sync::OnceLock;

pub(super) const FONT_NAME: &str = "symbols-nerd-font.ttf";
pub(super) const LICENSE_NAME: &str = "symbols-nerd-font-LICENSE";
static FONT_GZ: &[u8] = include_bytes!("../assets/symbols-nerd-font.ttf.gz");
static LICENSE: &str = include_str!("../assets/symbols-nerd-font-LICENSE");

/// The font's ETag: its hash, so an app update that changes the font changes it.
fn etag() -> &'static str {
    static ETAG: OnceLock<String> = OnceLock::new();
    ETAG.get_or_init(|| {
        use sha2::{Digest, Sha256};
        format!("\"symbols-nf-{}\"", &crate::web_shell::hex(&Sha256::digest(FONT_GZ))[..16])
    })
}

/// `GET /_assets/<name>` for the font and its license; None for any other name.
pub(super) fn serve(name: &str, headers: &HeaderMap) -> Option<Response> {
    // Cached like the page's other bundled assets.
    let cache = "public, max-age=31536000, immutable";
    if name == LICENSE_NAME {
        let mut resp = ([(header::CONTENT_TYPE, "text/plain; charset=utf-8")], LICENSE).into_response();
        super::security_headers(&mut resp, false, cache);
        return Some(resp);
    }
    if name != FONT_NAME {
        return None;
    }
    let etag = etag();
    let not_modified = headers
        .get(header::IF_NONE_MATCH)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.split(',').any(|t| t.trim() == etag));
    let mut resp = if not_modified {
        StatusCode::NOT_MODIFIED.into_response()
    } else if super::accepts_gzip(headers) {
        let mut resp = Response::new(Body::from(FONT_GZ));
        resp.headers_mut().insert(header::CONTENT_ENCODING, HeaderValue::from_static("gzip"));
        resp
    } else {
        match super::gunzip(FONT_GZ) {
            Some(plain) => Response::new(Body::from(plain)),
            None => return Some(super::plain_status(StatusCode::INTERNAL_SERVER_ERROR)),
        }
    };
    let h = resp.headers_mut();
    h.insert(header::CONTENT_TYPE, HeaderValue::from_static("font/ttf"));
    if let Ok(value) = HeaderValue::from_str(etag) {
        h.insert(header::ETAG, value);
    }
    h.insert(header::VARY, HeaderValue::from_static("Accept-Encoding"));
    super::security_headers(&mut resp, false, cache);
    Some(resp)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_font_is_a_truetype_font_with_the_nerd_font_glyphs() {
        let ttf = super::super::gunzip(FONT_GZ).expect("the font decompresses");
        assert_eq!(&ttf[..4], &[0, 1, 0, 0], "a TrueType font");
        assert!(ttf.len() > 1_000_000, "{} bytes", ttf.len());
        assert!(LICENSE.contains("MIT License") && LICENSE.contains("Ryan L McIntyre"));
    }

    #[tokio::test]
    async fn the_font_and_its_license_are_served_cached() {
        let mut gzip = HeaderMap::new();
        gzip.insert(header::ACCEPT_ENCODING, HeaderValue::from_static("gzip, br"));
        let resp = serve(FONT_NAME, &gzip).unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        assert_eq!(resp.headers()[header::CONTENT_TYPE], "font/ttf");
        assert_eq!(resp.headers()[header::CONTENT_ENCODING], "gzip");
        assert_eq!(resp.headers()[header::CACHE_CONTROL], "public, max-age=31536000, immutable");
        let etag = resp.headers()[header::ETAG].to_str().unwrap().to_string();
        assert!(etag.starts_with("\"symbols-nf-"), "{etag}");
        let body = axum::body::to_bytes(resp.into_body(), usize::MAX).await.unwrap();
        assert_eq!(&body[..], FONT_GZ);

        let plain = serve(FONT_NAME, &HeaderMap::new()).unwrap();
        assert!(plain.headers().get(header::CONTENT_ENCODING).is_none());
        let body = axum::body::to_bytes(plain.into_body(), usize::MAX).await.unwrap();
        assert_eq!(&body[..4], &[0, 1, 0, 0]);

        let mut again = HeaderMap::new();
        again.insert(header::IF_NONE_MATCH, HeaderValue::from_str(&etag).unwrap());
        assert_eq!(serve(FONT_NAME, &again).unwrap().status(), StatusCode::NOT_MODIFIED);

        let license = serve(LICENSE_NAME, &HeaderMap::new()).unwrap();
        assert_eq!(license.status(), StatusCode::OK);
        assert_eq!(license.headers()[header::CONTENT_TYPE], "text/plain; charset=utf-8");
        let body = axum::body::to_bytes(license.into_body(), usize::MAX).await.unwrap();
        assert_eq!(std::str::from_utf8(&body).unwrap(), LICENSE);
        assert!(serve("other.ttf", &HeaderMap::new()).is_none());
    }
}
