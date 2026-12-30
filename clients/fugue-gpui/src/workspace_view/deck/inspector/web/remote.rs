//! Per-preview WebView2 origin. No port, local file mapping, or shared host
//! registry: all file requests go back to the block which resolved the page.
use super::{native::Native, Action, Page};
use crate::terminal::remote_file::RemoteFile;
use gpui::{App, ForegroundExecutor};
use std::{rc::Rc, sync::Arc};
use url::Url;
use uuid::Uuid;
use webview2_com::{Microsoft::Web::WebView2::Win32::*, *};
use windows::{
    core::{Interface, Result, HSTRING, PWSTR},
    Win32::UI::Shell::SHCreateMemStream,
};

pub(in crate::workspace_view::deck::inspector) fn renders_page(path: &str) -> bool {
    matches!(
        extension(path).as_str(),
        "htm" | "html" | "xhtml" | "svg" | "pdf"
    )
}

fn extension(path: &str) -> String {
    path.rsplit('/')
        .next()
        .and_then(|s| s.rsplit_once('.'))
        .map(|(_, ext)| ext.to_ascii_lowercase())
        .unwrap_or_default()
}

fn mime(path: &str) -> &'static str {
    match extension(path).as_str() {
        "html" | "htm" => "text/html; charset=utf-8",
        "xhtml" => "application/xhtml+xml; charset=utf-8",
        "css" => "text/css; charset=utf-8",
        "js" | "mjs" => "application/javascript; charset=utf-8",
        "json" | "map" => "application/json; charset=utf-8",
        "svg" => "image/svg+xml; charset=utf-8",
        "xml" => "application/xml; charset=utf-8",
        "txt" | "md" | "csv" => "text/plain; charset=utf-8",
        "png" => "image/png",
        "apng" => "image/apng",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "avif" => "image/avif",
        "ico" => "image/x-icon",
        "bmp" => "image/bmp",
        "pdf" => "application/pdf",
        "woff" => "font/woff",
        "woff2" => "font/woff2",
        "ttf" => "font/ttf",
        "otf" => "font/otf",
        "wasm" => "application/wasm",
        "mp4" => "video/mp4",
        "webm" => "video/webm",
        "mp3" => "audio/mpeg",
        "wav" => "audio/wav",
        "ogg" => "audio/ogg",
        _ => "application/octet-stream",
    }
}

struct Route {
    url: Url,
    root: String,
    host: String,
}
impl Route {
    fn new(path: &str, cwd: &str, name: &str, id: Uuid) -> Option<Self> {
        let (dir, leaf) = path.rsplit_once('/')?;
        if leaf.is_empty() || !(path.starts_with('/') || path.as_bytes().get(1..3) == Some(b":/")) {
            return None;
        }
        // Relative links may walk up from docs/ to a sibling assets/
        // directory. A link outside the workspace only shares its own folder.
        let cwd = cwd.replace('\\', "/");
        let base = cwd.trim_end_matches('/');
        let root =
            if !base.is_empty() && !base.ends_with(':') && path.starts_with(&format!("{base}/")) {
                format!("{base}/")
            } else {
                format!("{dir}/")
            };
        let slug: String = name
            .to_ascii_lowercase()
            .chars()
            .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
            .collect();
        let slug = slug.trim_matches('-');
        let mut url = Url::parse(&format!(
            "https://fugue-{}.invalid/",
            Uuid::new_v4().simple()
        ))
        .ok()?;
        url.path_segments_mut()
            .ok()?
            .extend(path.strip_prefix(&root)?.split('/'));
        Some(Self {
            url,
            root,
            host: if slug.is_empty() {
                id.to_string()
            } else {
                slug.to_owned()
            },
        })
    }

    fn resource(&self, raw: &str) -> Option<String> {
        let url = Url::parse(raw).ok()?;
        if url.origin() != self.url.origin()
            || !url.username().is_empty()
            || url.password().is_some()
        {
            return None;
        }
        let mut parts = Vec::new();
        for piece in url.path_segments()? {
            let piece = percent_encoding::percent_decode_str(piece)
                .decode_utf8()
                .ok()?;
            if piece.is_empty()
                || piece.contains(['/', '\\', ':'])
                || piece.chars().any(char::is_control)
                || piece.ends_with(['.', ' '])
            {
                return None;
            }
            parts.push(piece);
        }
        Some(format!("{}{}", self.root, parts.join("/")))
    }

    fn display(&self, raw: &str) -> Option<String> {
        let path = self.resource(raw)?;
        let url = Url::parse(raw).ok()?;
        let mut visible = Url::parse(&format!("fugue-remote://{}/", self.host)).ok()?;
        visible
            .path_segments_mut()
            .ok()?
            .extend(path.trim_start_matches('/').split('/'));
        visible.set_query(url.query());
        visible.set_fragment(url.fragment());
        Some(visible.into())
    }
}

pub(super) struct Remote {
    route: Route,
    reader: RemoteFile,
    executor: ForegroundExecutor,
    alive: Arc<()>,
    slots: Arc<tokio::sync::Semaphore>,
}

impl Page {
    pub(in crate::workspace_view::deck::inspector) fn open_remote(
        &mut self,
        reader: RemoteFile,
        path: &str,
        cwd: &str,
        name: &str,
        id: Uuid,
        cx: &App,
    ) {
        let Some(route) = Route::new(path, cwd, name, id) else {
            return;
        };
        let url = route.url.to_string();
        self.detach();
        let remote = Remote {
            route,
            reader,
            executor: cx.foreground_executor().clone(),
            alive: Arc::new(()),
            slots: Arc::new(tokio::sync::Semaphore::new(4)),
        };
        let page = Native::for_file(remote);
        page.command(Action::Go(url));
        self.remote = Some(page);
    }
}

impl Remote {
    pub(super) fn display(&self, raw: &str) -> Option<String> {
        self.route.display(raw)
    }
    pub(super) fn download(&self, raw: &str) -> Option<(RemoteFile, String)> {
        Some((self.reader.clone(), self.route.resource(raw)?))
    }

    pub(super) fn install(&self, page: &Rc<Native>, web: &ICoreWebView2) -> Result<()> {
        let weak = Rc::downgrade(page);
        unsafe {
            let env = web.cast::<ICoreWebView2_2>()?.Environment()?;
            let mut token = 0;
            web.AddWebResourceRequestedFilter(
                &HSTRING::from(format!(
                    "{}/*",
                    self.route.url.origin().ascii_serialization()
                )),
                COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL,
            )?;
            web.add_WebResourceRequested(
                &WebResourceRequestedEventHandler::create(Box::new(move |_, args| {
                    let (Some(page), Some(args)) = (weak.upgrade(), args) else {
                        return Ok(());
                    };
                    let Some(remote) = &page.remote else {
                        return Ok(());
                    };
                    let request = args.Request()?;
                    let mut uri = PWSTR::null();
                    request.Uri(&mut uri)?;
                    let uri = take_pwstr(uri);
                    let mut method = PWSTR::null();
                    request.Method(&mut method)?;
                    let method = take_pwstr(method);
                    let Some(path) = remote
                        .route
                        .resource(&uri)
                        .filter(|_| matches!(method.as_str(), "GET" | "HEAD"))
                    else {
                        return respond(&env, &args, None, false);
                    };
                    // Only the byte transfer leaves the UI thread. Complete even a
                    // superseded request so WebView2 can release its deferral.
                    let deferral = args.GetDeferral()?;
                    let reader = remote.reader.clone();
                    let root = remote.route.root.clone();
                    let alive = Arc::downgrade(&remote.alive);
                    let slots = remote.slots.clone();
                    let env = env.clone();
                    let kind = mime(&path);
                    remote
                        .executor
                        .spawn(async move {
                            let bytes = if let Ok(_slot) = slots.acquire_owned().await {
                                crate::remote::runtime()
                                    .spawn_blocking(move || {
                                        reader.page_resource(&path, &root, &alive)
                                    })
                                    .await
                                    .ok()
                                    .and_then(|result| result.ok())
                            } else {
                                None
                            };
                            let _ =
                                respond(&env, &args, bytes.map(|b| (b, kind)), method == "HEAD");
                            let _ = deferral.Complete();
                        })
                        .detach();
                    Ok(())
                })),
                &mut token,
            )?;
        }
        Ok(())
    }
}

fn respond(
    env: &ICoreWebView2Environment,
    args: &ICoreWebView2WebResourceRequestedEventArgs,
    value: Option<(Vec<u8>, &str)>,
    head: bool,
) -> Result<()> {
    let (bytes, kind, status, reason) = match value {
        Some((bytes, kind)) => (bytes, kind, 200, "OK"),
        None => (
            b"File unavailable".to_vec(),
            "text/plain; charset=utf-8",
            404,
            "Not Found",
        ),
    };
    let headers = format!("Content-Type: {kind}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\nContent-Security-Policy: default-src 'self' data: blob:; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; worker-src 'none'; base-uri 'self'; form-action 'self'; frame-ancestors 'self'\r\n",bytes.len());
    unsafe {
        let stream = SHCreateMemStream(if head { None } else { Some(&bytes) });
        let response = env.CreateWebResourceResponse(
            stream.as_ref(),
            status,
            &HSTRING::from(reason),
            &HSTRING::from(headers),
        )?;
        args.SetResponse(&response)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn document_and_subresources_keep_the_original_host_and_encoding() {
        let route = Route::new(
            "D:/项目/docs/100% #1.html",
            r"D:\项目",
            "Studio PC",
            Uuid::nil(),
        )
        .unwrap();
        assert_eq!(
            route.resource(route.url.as_str()).unwrap(),
            "D:/项目/docs/100% #1.html"
        );
        let asset = route.url.join("../assets/icon%20one.svg?v=2#tag").unwrap();
        assert_eq!(
            route.resource(asset.as_str()).unwrap(),
            "D:/项目/assets/icon one.svg"
        );
        assert_eq!(
            route.display(asset.as_str()).unwrap(),
            "fugue-remote://studio-pc/D:/%E9%A1%B9%E7%9B%AE/assets/icon%20one.svg?v=2#tag"
        );
        assert!(route.resource("https://other.invalid/app.js").is_none());
        assert!(route.resource("file:///D:/other.html").is_none());
    }
    #[test]
    fn a_different_block_or_an_encoded_separator_cannot_retarget_a_read() {
        let new = || Route::new("/work/preview/test.html", "/other", "远程", Uuid::nil()).unwrap();
        let a = new();
        assert_ne!(a.url.origin(), new().url.origin());
        assert_eq!(a.root, "/work/preview/");
        assert!(a.resource(new().url.as_str()).is_none());
        assert_eq!(
            a.resource(a.url.join("../../other").unwrap().as_str())
                .unwrap(),
            "/work/preview/other"
        );
        for bad in [
            "..%5Cother",
            "a%2Fb",
            "x%00",
            "D%3A",
            "bad%20",
            "foo%0a",
            "p%ff",
        ] {
            assert!(
                a.resource(a.url.join(bad).unwrap().as_str()).is_none(),
                "{bad}"
            );
        }
    }
    #[test]
    fn web_types_and_mime_follow_the_remote_preview() {
        for file in ["a.HTML", "a.htm", "a.xhtml", "b.pdf", "b.Svg"] {
            assert!(renders_page(file));
        }
        for file in ["a.css", "a.png", "src/main.rs", "x.html.txt"] {
            assert!(!renders_page(file));
        }
        assert_eq!(mime("a.JS"), "application/javascript; charset=utf-8");
        assert_eq!(mime("a.css"), "text/css; charset=utf-8");
        assert_eq!(mime("a.svg"), "image/svg+xml; charset=utf-8");
        assert_eq!(mime("a.pdf"), "application/pdf");
        assert_eq!(mime("a.woff2"), "font/woff2");
        assert_eq!(mime("a.xxy"), "application/octet-stream");
    }
}
