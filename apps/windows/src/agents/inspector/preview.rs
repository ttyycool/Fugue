//! File contents are read, decoded and parsed off the GPUI thread.
use super::super::markdown::Document;
use super::*;
mod lookup;
mod picture;
pub(in crate::workspace_view::deck) use picture::raster;
pub(in crate::workspace_view::deck) mod toolbar;
pub(super) use lookup::Lookup;
use std::{
    io::Read,
    path::{Path, PathBuf},
};
use toolbar::Icon;
const MAX_LINES: usize = 2000;
const MAX_MARKDOWN: usize = 400_000;

#[derive(Default)]
pub(super) struct File {
    pub local: Option<PathBuf>,
    pub(super) resolved: Option<String>,
    #[cfg(windows)]
    pub(super) page: Option<String>,
    // Retain the originating connection. A later selection or reconnect
    // must not redirect a toolbar click to a different machine.
    pub(super) remote: Option<crate::terminal::remote_file::RemoteFile>,
    cached_image: Option<(tempfile::TempDir, PathBuf)>,
    pub content: Content,
    pub source: bool,
    pub actual_size: bool,
    subtitle: String,
    language: String,
    widest: Option<usize>,
    pub size: u64,
    pub truncated: bool,
}
#[derive(Default)]
pub(super) enum Content {
    Text {
        body: String,
        lines: Vec<String>,
        markdown: bool,
    },
    Picture(Picture),
    RemoteImage,
    RemotePage,
    Unsupported,
    RemotePath,
    Disconnected,
    Binary,
    Directory,
    Missing,
    BadImage,
    #[default]
    Unavailable,
}
pub(in crate::workspace_view::deck) struct Picture {
    pub(in crate::workspace_view::deck) texture: Arc<gpui::RenderImage>,
    pub(in crate::workspace_view::deck) png: Vec<u8>,
    pub(in crate::workspace_view::deck) width: u32,
    pub(in crate::workspace_view::deck) height: u32,
}

fn remote_text(path: &str) -> bool {
    let suffix = ext(path);
    suffix.is_empty() || markdown::known_extension(&suffix)
}

fn ext(path: &str) -> String {
    Path::new(path)
        .extension()
        .unwrap_or_default()
        .to_string_lossy()
        .to_ascii_lowercase()
}
pub(in crate::workspace_view::deck) fn image_path(path: &str) -> bool {
    matches!(
        ext(path).as_str(),
        "png" | "jpg" | "jpeg" | "webp" | "gif" | "bmp" | "ico" | "tiff" | "tif" | "heic" | "svg"
    )
}
pub(in crate::workspace_view::deck) fn bytes(n: u64) -> String {
    if n < 1024 {
        format!("{n} B")
    } else if n < 1024 * 1024 {
        format!("{:.1} KB", n as f64 / 1024.)
    } else {
        format!("{:.1} MB", n as f64 / 1048576.)
    }
}
pub(in crate::workspace_view::deck) fn bounded(w: u32, h: u32) -> bool {
    w > 0 && h > 0 && w <= 16384 && h <= 16384 && w as u64 * h as u64 <= 32 * 1024 * 1024
}
impl Picture {
    pub(in crate::workspace_view::deck) fn attachment(
        path: &Path,
        bytes: Option<Vec<u8>>,
    ) -> Option<(Self, u64)> {
        match bytes {
            Some(data) if data.len() <= 64 * 1024 * 1024 => Self::decode(path, &data),
            Some(_) => None,
            None => Self::read(path),
        }
    }
    fn read(path: &Path) -> Option<(Self, u64)> {
        let input = std::fs::File::open(path).ok()?;
        let mut data = vec![];
        const LIMIT: u64 = 64 * 1024 * 1024;
        if input.metadata().ok()?.len() > LIMIT {
            return None;
        }
        input.take(LIMIT + 1).read_to_end(&mut data).ok()?;
        let size = data.len() as u64;
        if size > LIMIT {
            return None;
        }
        Self::decode(path, &data)
    }
    fn decode(path: &Path, data: &[u8]) -> Option<(Self, u64)> {
        let size = data.len() as u64;
        let mut pixels = if path.extension()?.eq_ignore_ascii_case("svg") {
            let options = picture::svg_options();
            let tree = resvg::usvg::Tree::from_data(data, &options).ok()?;
            let s = tree.size().to_int_size();
            if !bounded(s.width(), s.height()) {
                return None;
            }
            let mut bitmap = resvg::tiny_skia::Pixmap::new(s.width(), s.height())?;
            resvg::render(&tree, Default::default(), &mut bitmap.as_mut());
            let mut pixels = image::RgbaImage::from_raw(s.width(), s.height(), bitmap.take())?;
            for pix in pixels.pixels_mut() {
                let alpha = pix.0[3] as u16;
                if alpha > 0 && alpha < 255 {
                    for ch in &mut pix.0[..3] {
                        *ch = ((*ch as u16 * 255 + alpha / 2) / alpha) as u8;
                    }
                }
            }
            pixels
        } else {
            picture::raster(data)?
        };
        let (width, height) = pixels.dimensions();
        let mut png = Vec::new();
        pixels
            .write_to(&mut std::io::Cursor::new(&mut png), image::ImageFormat::Png)
            .ok()?;
        for p in pixels.pixels_mut() {
            p.0.swap(0, 2);
        }
        let texture = Arc::new(gpui::RenderImage::new([image::Frame::new(pixels)]));
        Some((
            Self {
                texture,
                png,
                width,
                height,
            },
            size,
        ))
    }
}
impl File {
    pub(super) fn read(
        pane: Option<&TerminalPane>,
        cwd: &str,
        rel: &str,
        lookup: Option<&Lookup>,
    ) -> (Self, Option<Document>) {
        let mut file = Self::default();
        let local = match pane.map(TerminalPane::preview_is_local).transpose() {
            Ok(value) => value.unwrap_or(true),
            Err(_) => {
                file.content = Content::Disconnected;
                return (file, None);
            }
        };
        if local {
            match lookup::local(cwd, rel, lookup) {
                Ok((full, display)) => {
                    file.local = Some(full);
                    file.resolved = Some(display);
                }
                Err(err) => {
                    if err
                        .downcast_ref::<std::io::Error>()
                        .is_some_and(|e| e.kind() == std::io::ErrorKind::NotFound)
                    {
                        file.content = Content::Missing;
                    }
                    return (file, None);
                }
            }
        } else {
            // Modern hosts resolve their own paths, including absolute ones.
            // Legacy servers can still preview workspace-relative text.
            if let Some(remote) = pane.and_then(TerminalPane::remote_files) {
                if remote.supports_bytes().unwrap_or(false) {
                    return Self::read_remote(&remote, rel);
                }
            }
            #[cfg(windows)]
            if web::renders_page(rel) {
                file.content = Content::RemotePage;
                return (file, None);
            }
            if markdown::rooted(rel) {
                file.content = Content::RemotePath;
                return (file, None);
            }
        }
        if file.local.as_deref().is_some_and(Path::is_dir) {
            file.content = Content::Directory;
            return (file, None);
        }
        file.subtitle = toolbar::parent(file.local.as_deref(), rel, dirs::home_dir().as_deref());
        if image_path(rel) {
            file.content = match file.local.as_deref() {
                Some(path) => {
                    if let Some((pic, size)) = Picture::read(path) {
                        file.size = size;
                        Content::Picture(pic)
                    } else {
                        Content::BadImage
                    }
                }
                None => Content::RemoteImage,
            };
            return (file, None);
        }
        let result = match &file.local {
            Some(path) => crate::terminal::workspace::local_text(path, rel),
            None => {
                let Some(pane) = pane else {
                    return (file, None);
                };
                pane.inspect_workspace(Query::Preview(rel.to_owned()), cwd)
            }
        };
        let Ok(mut data) = result else {
            return (file, None);
        };
        let Value::String(body) = data["content"].take() else {
            return (file, None);
        };
        file.size = data["size"].as_u64().unwrap_or(body.len() as u64);
        let doc = file.parse(rel, body, data["truncated"] == true);
        (file, doc)
    }
    fn read_remote(remote: &crate::terminal::remote_file::RemoteFile, path: &str) -> (Self, Option<Document>) {
        let mut file = Self {
            subtitle: toolbar::parent(None, &path.replace('\\', "/"), None),
            ..Default::default()
        };
        #[cfg(windows)]
        if web::renders_page(path) {
            if let Ok(full) = remote.resolve_page(path) {
                file.page = Some(full);
                file.remote = Some(remote.clone());
            }
            return (file, None);
        }
        let image = image_path(path);
        if !image && !remote_text(path) {
            file.remote = Some(remote.clone());
            file.content = Content::Unsupported;
            return (file, None);
        }
        let Ok((mut bytes, size)) = remote.preview(path, image) else { return (file, None) };
        file.remote = Some(remote.clone());
        file.size = size;
        if image {
            file.content = if let Some((pic, _)) = Picture::decode(Path::new(path), &bytes) {
                file.cached_image = crate::terminal::remote_file::cache_image(path, &bytes).ok();
                Content::Picture(pic)
            } else {
                Content::BadImage
            };
            return (file, None);
        }
        let truncated = size > bytes.len() as u64;
        if truncated {
            if let Some(end) = bytes.iter().rposition(|&b| b == b'\n') { bytes.truncate(end); }
        }
        let doc = file.parse(path, String::from_utf8_lossy(&bytes).into_owned(), truncated);
        (file, doc)
    }

    fn parse(&mut self, path: &str, body: String, truncated: bool) -> Option<Document> {
        if body.as_bytes().iter().take(8192).any(|b| *b == 0) {
            self.content = Content::Binary;
            return None;
        }
        let mut raw = body.split('\n');
        let lines: Vec<_> = raw
            .by_ref()
            .take(MAX_LINES)
            .map(|l| l.trim_end_matches('\r').replace('\t', "    "))
            .collect();
        self.truncated = truncated || raw.next().is_some();
        // Width is measured in display columns, not UTF-8 bytes. Calculate it off the UI thread.
        self.widest = lines
            .iter()
            .enumerate()
            .max_by_key(|(_, line)| unicode_width::UnicodeWidthStr::width(line.as_str()))
            .map(|(n, _)| n);
        self.language = ext(path);
        let markdown =
            matches!(ext(path).as_str(), "md" | "markdown" | "mdx") && body.len() < MAX_MARKDOWN;
        let doc = markdown.then(|| Document::parse(&body, false));
        self.content = Content::Text {
            body,
            lines,
            markdown,
        };
        doc
    }
    pub(super) fn language(&self) -> &str {
        &self.language
    }
    pub fn lines(&self) -> &[String] {
        match &self.content {
            Content::Text { lines, .. } => lines,
            _ => &[],
        }
    }
    fn copy(&self) -> Option<gpui::ClipboardItem> {
        match &self.content {
            Content::Text { body, .. } => Some(gpui::ClipboardItem::new_string(body.clone())),
            Content::Picture(pic) => Some(gpui::ClipboardItem::new_image(
                &gpui::Image::from_bytes(gpui::ImageFormat::Png, pic.png.clone()),
            )),
            _ => None,
        }
    }
}
impl Preview {
    pub(super) fn scroll_to_link(&self) {
        let Some(line) = self.target_line.filter(|&n| n > 1) else {
            return;
        };
        let count = self.file.lines().len();
        if count > 0 {
            self.source_scroll
                .scroll_to_item_strict(line.min(count) - 1, gpui::ScrollStrategy::Center);
        }
    }
    pub(super) fn clear_item(&mut self, cx: &mut App) {
        let mut browser = std::mem::take(&mut self.web);
        browser.detach();
        self.dispose(cx);
        self.web = browser;
    }
    pub(super) fn dispose(&mut self, cx: &mut App) {
        let old = std::mem::take(self);
        old.web.hide();
        if let Content::Picture(pic) = old.file.content {
            cx.defer(move |cx| cx.drop_image(pic.texture, None));
        }
    }
}
impl Inspector {
    pub(in crate::workspace_view::deck) fn relative_link(&self, path: &str) -> String {
        if markdown::rooted(path) {
            return path.to_owned();
        }
        self.preview
            .path
            .rsplit_once('/')
            .map_or_else(|| path.to_owned(), |(dir, _)| format!("{dir}/{path}"))
    }
}

impl Agents {
    pub(in crate::workspace_view::deck) fn reveal_link(&mut self, path: String, cx: &mut Context<Self>) {
        let cwd = self.inspector.workspace_root().to_owned();
        let lookup = Lookup::capture(self);
        let work = crate::remote::runtime().spawn_blocking(move || {
            lookup::local(&cwd, &path, Some(&lookup)).ok().map(|(full, _)| full)
        });
        cx.spawn(async move |weak, cx| {
            let found = work.await.ok().flatten();
            let _ = weak.update(cx, |v, cx| {
                if let Some(full) = found {
                    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-links") {
                        v.inspector.test_copy = Some(gpui::ClipboardItem::new_string(full.to_string_lossy().into_owned()));
                        return;
                    }
                    cx.reveal_path(&full);
                } else {
                    v.side_warning(if v.language.is_chinese() { "找不到文件" } else { "File not found" }, cx);
                }
            });
        }).detach();
    }

    pub(super) fn preview(
        &mut self,
        width: f32,
        p: Palette,
        c: Colors,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let zh = self.language.is_chinese();
        let state = &mut self.inspector.preview;
        let path = state.path.replace('\\', "/");
        let name = basename(&path).to_owned();
        let note = match (&state.file.content, zh) {
            (Content::Text { .. } | Content::Picture(_), _) => None,
            (Content::RemotePath, true) => {
                Some(format!("请更新远端服务器以预览绝对路径：{path}"))
            }
            (Content::RemotePath, false) => Some(format!(
                "Update the remote server to preview this path: {path}"
            )),
            (Content::Disconnected, true) => Some("未连接到远端主机。".to_owned()),
            (Content::Disconnected, false) => Some("Not connected to the remote host.".to_owned()),
            (Content::RemotePage, true) => Some("请更新远端服务器以预览此页面。".to_owned()),
            (Content::RemotePage, false) => Some("Update the remote server to preview this page.".to_owned()),
            (Content::Unsupported, true) => Some("这类文件无法在此预览，可以下载到本机。".to_owned()),
            (Content::Unsupported, false) => Some("This file type cannot be previewed here. Download it to your computer instead.".to_owned()),
            (Content::Binary, true) if state.file.remote.is_some() => Some("二进制文件，无法以文本预览，可以下载到本机。".to_owned()),
            (Content::Binary, false) if state.file.remote.is_some() => Some("Binary files cannot be previewed as text. You can download this file.".to_owned()),
            (Content::RemoteImage, true) => Some("请更新远端服务器以预览图片。".to_string()),
            (Content::RemoteImage, false) => {
                Some("Update the remote server to preview images.".to_string())
            }
            (Content::Binary, true) => Some("二进制文件，无法以文本预览。".to_string()),
            (Content::Binary, false) => {
                Some("Binary files cannot be previewed as text.".to_string())
            }
            (Content::Directory, true) => Some("这是一个文件夹，无法在此预览。".to_string()),
            (Content::Directory, false) => {
                Some("This is a folder and cannot be previewed here.".to_string())
            }
            (Content::Missing, true) => Some(format!("找不到文件：{path}")),
            (Content::Missing, false) => Some(format!("File not found: {path}")),
            (Content::BadImage, true) => Some("无法读取图片".to_string()),
            (Content::BadImage, false) => Some("Cannot read this image.".to_string()),
            (_, true) => Some("无法读取文件。".to_string()),
            _ => Some("Cannot read this file.".to_string()),
        };
        if let Some(msg) = &note {
            state.source_text.plain_buffer(msg);
        }
        let i = &self.inspector;
        let file = &i.preview.file;
        let theme = self.theme;
        let code_bg = rgb(if theme.dark { 0x111215 } else { 0xf7f8fa });
        let button = |id, hint: &'static str| {
            tool(id, p)
                .size(px(25.))
                .deck_help(hint)
        };
        let mut actions = div().flex().items_center().gap(px(2.)).flex_shrink_0();
        let download_label = if zh { "下载到本机" } else { "Download to this computer" };
        match &file.content {
            Content::Text { markdown, .. } => {
                if *markdown {
                    actions = actions.child(
                        button(
                            "agents-source-toggle",
                            match (zh, file.source) {
                                (true, true) => "显示渲染效果",
                                (true, false) => "显示源码",
                                (false, true) => "Show rendered Markdown",
                                _ => "Show source",
                            },
                        )
                        .child(if file.source {
                            folder::icon(folder::Glyph::Source, p.muted, 16., false)
                                .into_any_element()
                        } else {
                            toolbar::icon(Icon::Code, p.muted, 16.).into_any_element()
                        })
                        .on_click(cx.listener(|v, _, _, cx| {
                            let i = &mut v.inspector;
                            i.preview.file_text.clear();
                            i.preview.source_text.clear();
                            i.preview.file.source = !i.preview.file.source;
                            cx.notify();
                        })),
                    );
                }
                let cite = path.clone();
                actions = actions.child(
                    button(
                        "agents-attach-preview",
                        if zh {
                            "引用此文件到输入框"
                        } else {
                            "Cite file"
                        },
                    )
                    .text_size(px(12.))
                    .child("@")
                    .on_click(cx.listener(move |v, _, _, cx| v.cite(&cite, None, cx))),
                );
            }
            Content::Picture(_) | Content::BadImage => {
                actions = actions.child(
                    button(
                        "agents-image-mode",
                        match (zh, file.actual_size) {
                            (true, true) => "适应窗口",
                            (true, false) => "实际大小",
                            (false, true) => "Fit to window",
                            _ => "Actual size",
                        },
                    )
                    .child(toolbar::icon(
                        if file.actual_size {
                            Icon::Fit
                        } else {
                            Icon::Actual
                        },
                        p.muted,
                        16.,
                    ))
                    .on_click(cx.listener(|v, _, _, cx| {
                        let preview = &mut v.inspector.preview;
                        preview.file.actual_size = !preview.file.actual_size;
                        preview.document_scroll = ScrollHandle::default();
                        cx.notify();
                    })),
                );
            }
            _ => (),
        }
        if matches!(
            file.content,
            Content::Text { .. } | Content::Picture(_) | Content::BadImage
        ) {
            actions = actions.child(
                button(
                    "agents-copy-preview",
                    match (
                        zh,
                        matches!(file.content, Content::Picture(_) | Content::BadImage),
                    ) {
                        (true, true) => "复制图片",
                        (true, false) => "复制文件内容",
                        (false, true) => "Copy image",
                        _ => "Copy file contents",
                    },
                )
                .child(about::copy_symbol(false, p.muted))
                .on_click(cx.listener(|v, _, _, cx| {
                    let f = &v.inspector.preview.file;
                    let Some(item) = f.copy() else { return };
                    let picture = matches!(f.content, Content::Picture(_));
                    v.copy_preview(
                        item,
                        if picture {
                            Copied::Picture
                        } else {
                            Copied::File
                        },
                        cx,
                    );
                })),
            );
        }
        // A shell launch for a script or executable would run the file.
        // Limit Open With to documents with a known viewer association.
        let openable = file.local.as_ref().or_else(|| file.cached_image.as_ref().map(|(_, path)| path)).filter(|_| {
            !matches!(file.content, Content::Directory)
                && (image_path(&path)
                    || matches!(
                        ext(&path).as_str(),
                        "md" | "mdx"
                            | "markdown"
                            | "txt"
                            | "log"
                            | "json"
                            | "csv"
                            | "pdf"
                            | "rs"
                            | "swift"
                            | "toml"
                            | "yaml"
                            | "yml"
                            | "css"
                            | "html"
                            | "xml"
                            | "go"
                            | "cpp"
                            | "c"
                            | "h"
                            | "ts"
                            | "tsx"
                            | "jsx"
                            | "java"
                    ))
        });
        let open_label = if zh {
            "用默认应用打开"
        } else {
            "Open with default app"
        };
        if let Some(local) = openable.cloned() {
            actions = actions.child(
                button("agents-open-preview", open_label)
                    .child(toolbar::icon(Icon::Open, p.muted, 15.))
                    .on_click(cx.listener(move |_view, _, _, cx| {
                        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-folders") {
                            _view.inspector.test_copy = Some(gpui::ClipboardItem::new_string(local.to_string_lossy().into_owned()));
                            return;
                        }
                        cx.open_with_system(&local);
                    })),
            );
        }
        if let Some(remote) = file.remote.clone() {
            let download = path.clone();
            actions = actions.child(button("agents-download-file", download_label)
                .children(tab_menu::icon("download", p.muted))
                .on_click(cx.listener(move |v, _, _, cx| {
                    v.download_link(remote.clone(), download.clone(), cx);
                    cx.stop_propagation();
                })));
        }
        actions = actions.child(
            button(
                "agents-close-preview",
                if zh { "关闭预览" } else { "Close preview" },
            )
            .child(crate::chrome::toolbar::sized_glyph(
                "close-pane",
                p.muted,
                false,
                16.,
            ))
            .on_click(cx.listener(|v, _, _, cx| {
                v.close_preview(cx);
            })),
        );
        let (symbol, controls) = match &file.content {
            Content::Text { markdown, .. } => (
                folder::icon(folder::Glyph::Source, p.muted, 16., false).into_any_element(),
                2 + usize::from(*markdown),
            ),
            Content::Picture(_) | Content::BadImage => (
                toolbar::icon(Icon::Photo, p.muted, 16.).into_any_element(),
                2,
            ),
            _ => (
                toolbar::icon(Icon::Missing, p.muted, 16.).into_any_element(),
                0,
            ),
        };
        let subtitle = if file.remote.is_none() && note.is_some() && !matches!(file.content, Content::BadImage) {
            ""
        } else {
            &file.subtitle
        };
        // GPUI retains an already shown tooltip by element id, including its
        // text and theme. A stationary pointer must not keep the old action.
        let header = div()
            .id(gpui::ElementId::Name(
                format!(
                    "file-toolbar-{}-{zh}-{}-{}-{path}",
                    theme.dark, file.source, file.actual_size
                )
                .into(),
            ))
            .w_full()
            .h(px(39.))
            .flex_shrink_0()
            .px(px(10.))
            .flex()
            .items_center()
            .gap(px(6.))
            .border_b_1()
            .border_color(c.border)
            .child(symbol)
            .child(toolbar::heading(
                w,
                width,
                controls + 1 + usize::from(openable.is_some()) + usize::from(file.remote.is_some()),
                &name,
                subtitle,
                p,
                c,
            ))
            .child(actions);
        let recovery_button = |id: &'static str, label: &'static str| {
            // Compose the translucent interaction tint over the button face,
            // otherwise the dark inspector shines through and cancels it out.
            div()
                .id(id)
                .mt(px(4.))
                .rounded(px(5.))
                .bg(c.raised)
                .border_1()
                .border_color(c.border)
                .text_size(px(11.5))
                .line_height(px(16.))
                .text_color(p.ink)
                .px(px(8.))
                .py(px(3.))
                .hover(move |s| s.bg(c.raised.blend(p.hover)))
                .active(move |s| s.bg(c.raised.blend(p.selected)))
                .child(label)
        };
        let body = match &file.content {
            Content::Text { markdown: true, .. } if !file.source => self.markdown_file(p, w, cx),
            Content::Text { .. } => self.source_rows(p, c, cx),
            Content::BadImage => div()
                .size_full()
                .flex()
                .items_center()
                .justify_center()
                .bg(code_bg)
                .text_size(px(12.))
                .text_color(c.weak)
                .child(note.clone().unwrap_or_default())
                .into_any_element(),
            Content::Picture(pic) => {
                let bitmap = gpui::img(pic.texture.clone()).object_fit(gpui::ObjectFit::Contain);
                let view = if file.actual_size {
                    div()
                        .id("agents-image-scroll")
                        .track_scroll(&i.preview.document_scroll)
                        .overflow_scroll()
                        .child(
                            div()
                                .w(px(pic.width as f32 + 24.))
                                .h(px(pic.height as f32 + 24.))
                                .p(px(12.))
                                .child(bitmap.size_full()),
                        )
                        .size_full()
                        .into_any_element()
                } else {
                    div()
                        .size_full()
                        .p(px(14.))
                        .flex()
                        .items_center()
                        .justify_center()
                        .child(
                            bitmap
                                .size_full()
                                .max_w(px(pic.width as f32))
                                .max_h(px(pic.height as f32)),
                        )
                        .into_any_element()
                };
                div()
                    .size_full()
                    .flex()
                    .flex_col()
                    .child(div().flex_1().min_h_0().bg(code_bg).child(view))
                    .child(
                        div()
                            .w_full()
                            .flex_shrink_0()
                            .border_t_1()
                            .border_color(c.border)
                            .text_center()
                            .py(px(6.))
                            .text_size(px(10.5))
                            .line_height(px(14.))
                            .text_color(c.weak)
                            .font_family("Consolas")
                            .child(format!(
                                "{} × {} · {}",
                                pic.width,
                                pic.height,
                                bytes(file.size)
                            )),
                    )
                    .into_any_element()
            }
            _ => div()
                .size_full()
                .flex()
                .flex_col()
                .justify_center()
                .items_center()
                .text_center()
                .gap(px(10.))
                .p(px(24.))
                .child(toolbar::icon(Icon::Missing, c.weak, 26.))
                .child(
                    div()
                        .text_size(px(12.5))
                        .line_height(px(16.))
                        .max_h(px(32.))
                        .overflow_hidden()
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(p.ink)
                        .child(name),
                )
                .child(
                    div()
                        .text_size(px(11.5))
                        .line_height(px(16.))
                        .max_w(px(280.))
                        .text_center()
                        .text_color(c.weak)
                        .whitespace_normal()
                        .child(self.source_line(0, p, cx)),
                )
                .when_some(file.remote.clone(), |d, remote| {
                    d.child(
                        recovery_button("preview-unavailable-download", download_label)
                            .on_click(cx.listener(move |v, _, _, cx| {
                                v.download_link(remote.clone(), path.clone(), cx);
                                cx.stop_propagation();
                            })),
                    )
                })
                .when_some(openable.cloned(), |d, local| {
                    d.child(
                        recovery_button("preview-unavailable-open", open_label)
                            .on_click(cx.listener(move |_, _, _, cx| cx.open_with_system(&local))),
                    )
                })
                .into_any_element(),
        };
        div()
            .size_full()
            .flex()
            .flex_col()
            .child(header)
            .child(div().relative().flex_1().min_h_0().overflow_hidden().child(body)
                .map(|d| match &file.content {
                    Content::Text { markdown: true, .. } if !file.source =>
                        d.child(Self::rail(&i.preview.document_scroll, RailAxis::Vertical, p, cx)),
                    Content::Picture(_) if file.actual_size =>
                        d.child(Self::rail(&i.preview.document_scroll, RailAxis::Vertical, p, cx))
                            .child(Self::rail(&i.preview.document_scroll, RailAxis::Horizontal, p, cx)),
                    _ => d,
                }))
            .into_any_element()
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn file_state(&self) -> (&'static str, bool, bool) {
        let f = &self.inspector.preview.file;
        let mode = match &f.content {
            Content::Text { markdown: true, .. } if !f.source => "markdown",
            Content::Text { .. } => "source",
            Content::Picture(_) => "picture",
            Content::Binary => "binary",
            Content::Unsupported => "unsupported",
            Content::BadImage => "bad",
            _ => "unavailable",
        };
        (
            mode,
            f.actual_size,
            self.inspector.preview.source_text.has_selection()
                || self.inspector.preview.file_text.has_selection(),
        )
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn image_scroll(&self) -> (f32, f32) {
        let offset = self.inspector.preview.document_scroll.offset();
        (-f32::from(offset.x), -f32::from(offset.y))
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn link_sample(&self) -> (String, Option<usize>, usize, bool) {
        let p = &self.inspector.preview;
        (
            p.path.clone(),
            p.target_line,
            p.file.lines().len(),
            p.pending.is_some(),
        )
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn review_preview(
        &mut self,
        path: &str,
        line: Option<usize>,
        cx: &mut Context<Self>,
    ) {
        self.preview_link(path, line, cx)
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn review_offset(&self) -> Option<f32> {
        let i = &self.inspector.preview;
        i.pending
            .is_none()
            .then(|| -f32::from(i.source_scroll.0.borrow().base_handle.offset().y))
    }
    fn source_rows(&self, p: Palette, c: Colors, cx: &mut Context<Self>) -> gpui::AnyElement {
        let data = &self.inspector.preview;
        let path = data.path.clone();
        let lines = data.file.lines();
        let gutter = 14. + 7.5 * lines.len().to_string().len() as f32;
        let n = lines.len();
        let tail = data.file.truncated.then(|| {
            let size = bytes(data.file.size);
            if self.language.is_chinese() {
                format!("… 只显示了前 {n} 行（文件共 {size}）")
            } else {
                format!("… First {n} lines shown ({size} total)")
            }
        });
        let dark = self.theme.dark;
        let rows = gpui::uniform_list(
            gpui::ElementId::Name(format!("agents-source-{path}").into()),
            n + if tail.is_some() { 2 } else { 0 },
            cx.processor(move |v, range: Range<usize>, _, cx| {
                range
                    .filter_map(|idx| {
                        if idx >= n {
                            // Reserve two 18px slots for the single 36px footer. It scrolls with the file.
                            let mut slot = div().w_full().h(px(18.)).relative();
                            if idx == n {
                                slot = slot.child(
                                    div()
                                        .absolute()
                                        .top(px(10.))
                                        .left(px(14.))
                                        .text_size(px(11.))
                                        .line_height(px(16.))
                                        .whitespace_nowrap()
                                        .text_color(c.weak)
                                        .child(tail.clone()?),
                                );
                            }
                            return Some(slot.id(("agents-source-tail", idx)));
                        }
                        v.inspector.preview.file.lines().get(idx)?;
                        let selected = v.inspector.preview.target_line == Some(idx + 1);
                        let file = path.clone();
                        Some(
                            div()
                                .id(("agents-source-row", idx))
                                .when(selected, |s| {
                                    s.bg(c.blue.opacity(if dark { 0.14 } else { 0.11 }))
                                })
                                .w_full()
                                .h(px(18.))
                                .flex()
                                .items_center()
                                .gap(px(10.))
                                .font_family("Consolas")
                                .text_size(px(11.5))
                                .child(
                                    div()
                                        .text_right()
                                        .flex_shrink_0()
                                        .w(px(gutter))
                                        .text_size(px(10.5))
                                        .text_color(if selected {
                                            p.ink
                                        } else {
                                            c.weak.opacity(0.75)
                                        })
                                        .id(("agents-cite-line", idx))
                                        .cursor_pointer()
                                        .on_click(cx.listener(move |v, _, _, cx| {
                                            v.inspector.preview.source_text.clear();
                                            v.cite(&file, Some(idx as u64 + 1), cx);
                                        }))
                                        .child((idx + 1).to_string()),
                                )
                                .child(
                                    div()
                                        .flex_shrink_0()
                                        .whitespace_nowrap()
                                        .pr(px(14.))
                                        .child(v.source_line(idx, p, cx)),
                                ),
                        )
                    })
                    .collect::<Vec<_>>()
            }),
        )
        .track_scroll(data.source_scroll.clone())
        .with_width_from_item(data.file.widest)
        .with_horizontal_sizing_behavior(gpui::ListHorizontalSizingBehavior::Unconstrained)
        .size_full();
        div()
            .size_full()
            .py(px(8.))
            .bg(rgb(if dark { 0x111215 } else { 0xf7f8fa }))
            .relative()
            .child(rows)
            .child(Self::rail(&data.source_scroll.0.borrow().base_handle, RailAxis::Vertical, p, cx))
            .child(Self::rail(&data.source_scroll.0.borrow().base_handle, RailAxis::Horizontal, p, cx))
            .into_any_element()
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn remote_text_uses_the_same_extensions_as_conversation_links() {
        for path in ["Dockerfile", ".env", "readme.MDX", "docs/test.TXT", "x.rs", "sample.ipynb"] {
            assert!(remote_text(path), "{path}");
        }
        for path in ["archive.7z", "report.bin", "data.exe", "file.dmg", "x.txt.bak"] {
            assert!(!remote_text(path), "{path}");
        }
    }

    #[test]
    fn markdown_limit_and_exact_source() {
        let mut file = File::default();
        let raw = "# Title\r\n\t中文\n";
        assert!(file.parse("intro.MDX", raw.into(), false).is_some());
        assert_eq!(file.lines(), ["# Title", "    中文", ""]);
        assert!(matches!(&file.content,Content::Text{body,..} if body==raw));
        assert!(file
            .parse("a.md", "a".repeat(MAX_MARKDOWN), false)
            .is_none());
        assert!(file
            .parse("a.txt", "x\n".repeat(MAX_LINES), false)
            .is_none());
        assert!(file.truncated);
        assert_eq!(file.lines().len(), MAX_LINES);
        assert!(file.parse("data", "hello\0world".into(), false).is_none());
        assert!(matches!(file.content, Content::Binary));
    }
    #[test]
    fn source_width_uses_columns_not_bytes_and_jump_clamps_without_false_highlight() {
        let mut state = Preview::default();
        state
            .file
            .parse("src/a.rs", "中中\n12345\n".to_owned(), false);
        assert_eq!(state.file.widest, Some(1));
        state.target_line = Some(12345);
        state.scroll_to_link();
        let scroll = state.source_scroll.0.borrow();
        let jump = scroll.deferred_scroll_to_item.as_ref().unwrap();
        assert_eq!(jump.item_index, 2);
        assert!(jump.scroll_strict);
        assert_eq!(state.target_line, Some(12345));
    }
    #[test]
    fn unreadable_files_report_distinct_reasons() {
        let dir = tempfile::tempdir().unwrap();
        let cwd = dir.path().to_str().unwrap();
        assert!(matches!(
            File::read(None, cwd, "missing.txt", None).0.content,
            Content::Missing
        ));
        assert!(matches!(
            File::read(None, cwd, ".", None).0.content,
            Content::Directory
        ));
        std::fs::write(dir.path().join("invalid.png"), b"invalid").unwrap();
        assert!(matches!(
            File::read(None, cwd, "invalid.png", None).0.content,
            Content::BadImage
        ));
    }
    #[test]
    fn image_bounds_and_color_channels() {
        assert!(image_path("foo/test.PNG") && !image_path("test.png.rs"));
        assert!(!bounded(16384, 16384));
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("red.svg");
        std::fs::write(&path,r#"<svg xmlns="http://www.w3.org/2000/svg" width="7" height="5"><rect width="7" height="5" fill="red"/></svg>"#).unwrap();
        let (image, size) = Picture::attachment(&path, None).unwrap();
        assert_eq!(size, std::fs::metadata(&path).unwrap().len());
        assert_eq!((image.width, image.height), (7, 5));
        assert_eq!(&image.texture.as_bytes(0).unwrap()[..4], &[0, 0, 255, 255]);
        assert_eq!(
            image::load_from_memory(&image.png)
                .unwrap()
                .into_rgba8()
                .get_pixel(0, 0)
                .0,
            [255, 0, 0, 255]
        );
        assert_eq!(bytes(1536), "1.5 KB");
    }
}
