//! References belong to the draft. Only local destinations may name files
//! from the Windows picker, clipboard or Explorer.
use super::*;
use crate::terminal::transcript::photo::Photo;
use crate::workspace_view::deck::conversation::photos::PhotoInput;
use crate::workspace_view::deck::inspector::preview::{
    image_path, raster, toolbar, Picture,
};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
#[cfg(windows)]
mod picker;
mod thumbnail;
use thumbnail::Thumbnail;

#[derive(Eq, PartialEq, Clone, Copy)]
enum Kind {
    Reference,
    File,
    Image,
    Paste,
}

struct PictureView {
    hash: String,
    image: Arc<gpui::Image>,
    width: u32,
    height: u32,
    source_bytes: u64,
    thumbnail: gpui::Entity<Thumbnail>,
    requested_scale: f32,
}
impl PictureView {
    fn photo(&self, token: Option<String>) -> Photo {
        Photo {
            hash: self.hash.clone(),
            width: self.width,
            height: self.height,
            inline: Some(self.image.clone()),
            token,
        }
    }
}
pub(super) struct Chip {
    pub(super) id: Uuid,
    kind: Kind,
    path: String,
    line: Option<u64>,
    preview: Option<PictureView>,
    paste: Option<Arc<Paste>>,
    loading: bool,
}

struct Paste {
    path: PathBuf,
    image: Arc<gpui::Image>,
    written: OnceLock<u64>,
}
impl Paste {
    fn write(&self, hosted: bool) -> bool {
        use std::io::Write;
        if self.written.get().is_some() {
            return self.path.is_file();
        }
        let Ok(mut file) = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&self.path)
        else {
            return false;
        };
        if file
            .write_all(self.image.bytes())
            .and_then(|_| file.flush())
            .is_err()
        {
            drop(file);
            let _ = std::fs::remove_file(&self.path);
            return false;
        }
        self.written.set(if hosted { 30 } else { 300 }).is_ok()
    }
}
impl Drop for Paste {
    fn drop(&mut self) {
        if let Some(&seconds) = self.written.get() {
            let path = self.path.clone();
            crate::remote::runtime().spawn(async move {
                tokio::time::sleep(Duration::from_secs(seconds)).await;
                let _ = std::fs::remove_file(path);
            });
        }
    }
}
#[derive(Default)]
pub(in crate::workspace_view::deck) struct Images {
    pub(super) paths: Vec<String>,
    pasted: Vec<Arc<Paste>>,
}
impl Images {
    pub(in crate::workspace_view::deck) fn prepare(&self, hosted: bool) -> bool {
        self.pasted.iter().all(|p| p.write(hosted))
    }
}
fn short_name(path: &str) -> &str {
    path.trim_end_matches(['/', '\\'])
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or(path)
}
impl Chip {
    fn new(path: String, kind: Kind, line: Option<u64>) -> Self {
        Self {
            id: Uuid::new_v4(),
            kind,
            path,
            line,
            preview: None,
            paste: None,
            loading: matches!(kind, Kind::Paste | Kind::Image),
        }
    }
    fn local(path: &Path) -> Option<Self> {
        if !path.is_absolute() {
            return None;
        }
        let mut name = path.to_str()?.to_owned();
        if name.chars().any(char::is_control) {
            return None;
        }
        let kind = if path.is_dir() {
            name.truncate(name.trim_end_matches(['/', '\\']).len());
            name.push('/');
            Kind::File
        } else if image_path(&name) {
            Kind::Image
        } else {
            Kind::File
        };
        Some(Self::new(name, kind, None))
    }
    fn token(&self) -> String {
        if let Some(line) = self.line {
            return format!("@{}:L{line}", self.path);
        }
        if self.kind != Kind::Reference && self.path.contains(char::is_whitespace) {
            format!("@\"{}\"", self.path)
        } else {
            format!("@{}", self.path)
        }
    }
    fn label(&self, zh: bool) -> String {
        if self.kind == Kind::Paste {
            return if zh {
                "粘贴的图片"
            } else {
                "Pasted image"
            }
            .into();
        }
        let name = short_name(&self.path);
        if let Some(n) = self.line {
            return format!("@{name}:L{n}");
        }
        format!(
            "{}{}{}",
            if self.kind == Kind::Reference {
                "@"
            } else {
                ""
            },
            name,
            if self.path.ends_with('/') { "/" } else { "" }
        )
    }

    fn help(&self, label: &str) -> Option<String> {
        match self.kind {
            Kind::Reference => None,
            Kind::File => Some(self.path.clone()),
            Kind::Image | Kind::Paste => Some(label.to_owned()),
        }
    }
}
impl Draft {
    pub(super) fn has_local_attachments(&self) -> bool {
        self.chips.iter().any(|c| c.kind != Kind::Reference)
    }
    pub(super) fn has_content(&self, local: bool) -> bool {
        (!self.text.trim().is_empty() || !self.chips.is_empty())
            && self.chips.iter().all(|c| {
                (local || c.kind == Kind::Reference) && (c.kind != Kind::Paste || c.paste.is_some())
            })
    }
    pub(super) fn referenced_text(&self) -> String {
        let text = self.text.trim();
        let prefix = self
            .chips
            .iter()
            .map(Chip::token)
            .filter(|s| !text.contains(s))
            .collect::<Vec<_>>()
            .join(" ");
        [prefix.as_str(), text]
            .into_iter()
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join("\n")
    }
    fn add(&mut self, c: Chip) -> bool {
        if self
            .chips
            .iter()
            .any(|other| other.path == c.path && other.line == c.line)
        {
            return false;
        }
        self.chips.push(c);
        self.failure = None;
        self.chip_scroll.scroll_to_item(self.chips.len() - 1);
        true
    }
    pub(super) fn prompt_photos(&self) -> Vec<Photo> {
        self.chips
            .iter()
            .filter_map(|chip| {
                let pic = chip.preview.as_ref()?;
                Some(pic.photo((chip.kind == Kind::Paste).then(|| chip.token())))
            })
            .collect()
    }
    pub(super) fn images(&self) -> Images {
        let mut out = Images::default();
        for chip in &self.chips {
            if matches!(chip.kind, Kind::Image | Kind::Paste) {
                out.paths.push(chip.path.clone());
                if let Some(p) = &chip.paste {
                    out.pasted.push(p.clone());
                }
            }
        }
        out
    }
}
impl Composer {
    // A host change moves a draft to a new destination while its decoder
    // may still be running. Only update the exact chip, never recreate it.
    fn loading_chip(&mut self, id: Uuid) -> Option<&mut Chip> {
        self.drafts
            .values_mut()
            .flat_map(|d| d.chips.iter_mut())
            .find(|c| c.id == id && c.loading)
    }
    pub(in crate::workspace_view::deck) fn pending_images(&self) -> Images {
        self.draft().map(Draft::images).unwrap_or_default()
    }
}

// Explorer places file selections in CF_HDROP. Ordinary text and raster
// clipboard entries remain with GPUI.
#[cfg(windows)]
fn clipboard_files() -> Vec<PathBuf> {
    use std::os::windows::ffi::OsStringExt;
    use windows_sys::Win32::{System::DataExchange::*, UI::Shell::DragQueryFileW};
    const CF_HDROP: u32 = 15;
    unsafe {
        if IsClipboardFormatAvailable(CF_HDROP) == 0 || OpenClipboard(std::ptr::null_mut()) == 0 {
            return vec![];
        }
        let handle = GetClipboardData(CF_HDROP);
        let mut files = Vec::new();
        if !handle.is_null() {
            for i in 0..DragQueryFileW(handle, u32::MAX, std::ptr::null_mut(), 0) {
                let n = DragQueryFileW(handle, i, std::ptr::null_mut(), 0);
                if n == 0 {
                    continue;
                }
                let mut path = vec![0; n as usize + 1];
                if DragQueryFileW(handle, i, path.as_mut_ptr(), n + 1) == n {
                    files.push(PathBuf::from(std::ffi::OsString::from_wide(
                        &path[..n as usize],
                    )));
                }
            }
        }
        CloseClipboard();
        files
    }
}

impl Agents {
    pub(in crate::workspace_view::deck) fn cite(
        &mut self,
        path: &str,
        number: Option<u64>,
        cx: &mut Context<Self>,
    ) {
        if path.trim().is_empty() || path.chars().any(char::is_control) {
            return;
        }
        self.inspector.blur();
        self.drawer.blur();
        let Some(d) = self.composer.draft_mut() else {
            return;
        };
        if d.pending {
            return;
        }
        d.add(Chip::new(path.into(), Kind::Reference, number));
        self.composer.mentions.remember(path);
        self.composer.focused = true;
        cx.notify();
    }
    pub(super) fn can_attach(&self) -> bool {
        self.composer
            .active
            .as_ref()
            .is_some_and(|d| d.key.host.is_none())
            && self.composer.draft().is_some_and(|d| !d.pending)
    }
    pub(super) fn add_paths(&mut self, _w: &Window, cx: &mut Context<Self>) {
        if !self.can_attach() {
            return;
        }
        let dest = self.composer.active.clone();
        #[cfg(windows)]
        let files = {
            let Some(owner) = crate::app_icon::native::hwnd(_w) else { return };
            let cwd = self.inspector.workspace_root().to_owned();
            let zh = self.language.is_chinese();
            async move { picker::choose(owner, &cwd, zh).map_err(|_| ()) }
        };
        #[cfg(not(windows))]
        let files = cx.prompt_for_paths(gpui::PathPromptOptions {
            files: true,
            directories: true,
            multiple: true,
            prompt: None,
        });
        cx.spawn(async move |weak, cx| {
            #[cfg(windows)]
            let result = files.await;
            #[cfg(not(windows))]
            let result = files.await.unwrap_or(Ok(None));
            let _ = weak.update(cx, |v, cx| {
                if dest != v.composer.active || !v.can_attach() {
                    return;
                }
                match result {
                    Ok(Some(paths)) => v.attach_paths(&paths, cx),
                    Ok(None) => {}
                    Err(_) => {
                        if let Some(d) = v.composer.draft_mut() {
                            d.failure = Some(Failure::Attachment);
                            cx.notify();
                        }
                    }
                }
            });
        })
        .detach();
    }
    pub(super) fn attach_paths(&mut self, paths: &[PathBuf], cx: &mut Context<Self>) {
        if !self.can_attach() {
            return;
        }
        for path in paths {
            if let Some(chip) = Chip::local(path) {
                self.attach_chip(chip, None, cx);
            }
        }
    }
    pub(super) fn paste_attachments(&mut self, cx: &mut Context<Self>) -> bool {
        #[cfg(windows)]
        {
            let files = clipboard_files();
            if !files.is_empty() {
                return self.receive_files(&files, cx);
            }
        }
        let Some(item) = cx.read_from_clipboard() else {
            return false;
        };
        self.attach_clipboard(&item, cx)
    }
    fn attach_clipboard(&mut self, item: &gpui::ClipboardItem, cx: &mut Context<Self>) -> bool {
        let Some(bytes) = item.entries().iter().find_map(|e| match e {
            gpui::ClipboardEntry::Image(i) => Some(i.bytes().to_vec()),
            _ => None,
        }) else {
            return false;
        };
        if !self.can_attach() {
            self.remote_drop_notice(cx);
            return false;
        }
        self.attach_image(bytes, cx);
        true
    }
    pub(super) fn attach_image(&mut self, bytes: Vec<u8>, cx: &mut Context<Self>) {
        let path = std::env::temp_dir().join(format!("FugueDeck-{}.png", Uuid::new_v4()));
        self.attach_chip(
            Chip::new(path.to_string_lossy().into_owned(), Kind::Paste, None),
            Some(bytes),
            cx,
        );
    }
    fn attach_chip(&mut self, chip: Chip, bytes: Option<Vec<u8>>, cx: &mut Context<Self>) {
        let (id, path, load) = (chip.id, PathBuf::from(&chip.path), chip.loading);
        if !self.composer.draft_mut().is_some_and(|d| d.add(chip)) {
            return;
        }
        self.inspector.blur();
        self.drawer.blur();
        self.composer.focused = true;
        cx.notify();
        if !load {
            return;
        }
        let file = path.clone();
        let scale = self.composer.chip_scale.max(1.);
        let job = crate::remote::runtime().spawn_blocking(move || {
            let (source, source_bytes) = Picture::attachment(&file, bytes)?;
            let (w, h) = (source.width, source.height);
            let thumb = Thumbnail::make(source.texture.as_bytes(0)?, w, h, scale)?;
            let png = source.png;
            let hash = fugue_feishu::turn_images::hash_of(&png);
            Some((png, w, h, hash, source_bytes, thumb))
        });
        cx.spawn(async move |weak, cx| {
            let decoded = job.await.ok().flatten();
            let _ = weak.update(cx, |v, cx| {
                let Some(c) = v.composer.loading_chip(id) else {
                    v.finish_chip_photo(id, None, cx);
                    return;
                };
                c.loading = false;
                if let Some((png, w, h, hash, source_bytes, thumb)) = decoded {
                    let image = Arc::new(gpui::Image::from_bytes(gpui::ImageFormat::Png, png));
                    if c.kind == Kind::Paste {
                        c.paste = Some(Arc::new(Paste {
                            path,
                            image: image.clone(),
                            written: OnceLock::new(),
                        }));
                    }
                    c.preview = Some(PictureView {
                        hash,
                        image,
                        width: w,
                        height: h,
                        source_bytes,
                        thumbnail: thumb.mount(cx),
                        requested_scale: scale,
                    });
                }
                let result = c
                    .preview
                    .as_ref()
                    .map(|pic| (pic.photo(None), pic.source_bytes));
                v.finish_chip_photo(id, result, cx);
                cx.notify();
            });
        })
        .detach();
    }

    pub(super) fn sync_chip_scale(&mut self, scale: f32, cx: &mut Context<Self>) {
        let scale = scale.max(1.);
        self.composer.chip_scale = scale;
        let Some(d) = self.composer.draft_mut() else {
            return;
        };
        // Inactive drafts can still hold the previous monitor's thumbnail.
        // Leave it visible until the replacement for this scale arrives.
        for c in &mut d.chips {
            let Some(pic) = c.preview.as_mut() else {
                continue;
            };
            if pic.requested_scale == scale {
                continue;
            }
            pic.requested_scale = scale;
            let id = c.id;
            let image = pic.image.clone();
            let job = crate::remote::runtime().spawn_blocking(move || {
                let mut pixels = raster(image.bytes())?;
                let (w, h) = pixels.dimensions();
                for p in pixels.pixels_mut() {
                    p.0.swap(0, 2);
                }
                Thumbnail::make(pixels.as_raw(), w, h, scale)
            });
            cx.spawn(async move |weak, cx| {
                let Ok(Some(thumb)) = job.await else {
                    return;
                };
                let _ = weak.update(cx, |v, cx| {
                    let pic = v
                        .composer
                        .drafts
                        .values_mut()
                        .flat_map(|d| d.chips.iter_mut())
                        .find(|c| c.id == id)
                        .and_then(|c| c.preview.as_mut());
                    if let Some(pic) = pic.filter(|p| p.requested_scale == scale) {
                        pic.thumbnail = thumb.mount(cx);
                        cx.notify();
                    }
                });
            })
            .detach();
        }
    }

    fn open_chip(&mut self, id: Uuid, cx: &mut Context<Self>) {
        let Some(c) = self
            .composer
            .draft()
            .and_then(|d| d.chips.iter().find(|c| c.id == id))
        else {
            return;
        };
        let source = match &c.preview {
            Some(pic) => PhotoInput::Available(pic.photo(None)),
            None if c.loading => PhotoInput::Pending(id),
            None => PhotoInput::Unavailable,
        };
        // A clipboard attachment has only a temporary write destination.
        let file = (c.kind == Kind::Image).then(|| {
            (
                PathBuf::from(c.path.as_str()),
                c.preview.as_ref().map(|p| p.source_bytes),
            )
        });
        let name = c.label(self.language.is_chinese());
        self.enlarge(source, name, file, cx);
    }

    fn remove_chip(&mut self, id: Uuid, cx: &mut Context<Self>) {
        if let Some(d) = self.composer.draft_mut() {
            d.chips.retain(|c| c.id != id);
            d.failure = None;
            cx.notify();
        }
    }
    pub(super) fn chip_row(
        &self,
        d: &Draft,
        p: Palette,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> (f32, Option<gpui::AnyElement>) {
        if d.chips.is_empty() {
            return (0., None);
        }
        let large = d
            .chips
            .iter()
            .any(|c| matches!(c.kind, Kind::Image | Kind::Paste));
        let h = if large { 61. } else { 24. };
        let mut row = div()
            .id("attachment-chips")
            .w_full()
            .flex_shrink_0()
            .h(px(h + 4.))
            .pb(px(4.))
            .track_scroll(&d.chip_scroll)
            .overflow_x_scroll()
            .flex()
            .items_center()
            .px(px(12.))
            .gap(px(6.));
        for c in &d.chips {
            let id = c.id;
            let label = c.label(self.language.is_chinese());
            let theme = self.theme;
            let tip = c.help(&label);
            let close = div()
                .id(gpui::ElementId::Name(format!("chip-close-{id}").into()))
                .flex_shrink_0()
                .cursor_pointer()
                .flex()
                .items_center()
                .justify_center()
                .rounded_full()
                .on_click(cx.listener(move |v, _, _, cx| {
                    v.remove_chip(id, cx);
                    cx.stop_propagation();
                }));
            let item = div()
                .id(gpui::ElementId::Name(format!("chip-{id}").into()))
                .flex_shrink_0()
                .when_some(tip, |item, tip| {
                    item.tooltip(move |_, cx| {
                        super::super::super::update_notice::detail(tip.clone(), theme, cx)
                    })
                });
            if matches!(c.kind, Kind::Image | Kind::Paste) {
                let width = c.preview.as_ref().map_or(thumbnail::HEIGHT, |pic| {
                    thumbnail::width(pic.width, pic.height)
                });
                let mut tile = div()
                    .id(gpui::ElementId::Name(format!("thumbnail-{id}").into()))
                    .relative()
                    .w(px(width))
                    .h(px(thumbnail::HEIGHT))
                    .rounded(px(8.))
                    .overflow_hidden()
                    .bg(rgb(if theme.dark { 0x111215 } else { 0xf7f8fa }))
                    .flex()
                    .items_center()
                    .justify_center()
                    .cursor_pointer()
                    .on_click(cx.listener(move |v, _, _, cx| {
                        cx.stop_propagation();
                        v.open_chip(id, cx);
                    }));
                if let Some(pic) = &c.preview {
                    tile = tile.child(
                        gpui::img(pic.thumbnail.read(cx).0.clone())
                            .rounded(px(8.))
                            .object_fit(gpui::ObjectFit::Fill)
                            .size_full(),
                    );
                } else {
                    let kind = if c.loading {
                        toolbar::Icon::Photo
                    } else {
                        toolbar::Icon::PhotoError
                    };
                    tile = tile.child(toolbar::icon(kind, p.tertiary(), 15.));
                }
                // Overlay the stroke without taking two pixels from the bitmap.
                tile = tile.child(
                    div()
                        .absolute()
                        .inset_0()
                        .rounded(px(8.))
                        .border_1()
                        .border_color(p.card_border()),
                );
                row = row.child(
                    item.relative().pt(px(5.)).pr(px(5.)).child(tile).child(
                        close
                            .absolute()
                            .top_0()
                            .right_0()
                            .size(px(16.))
                            .bg(hsla(0., 0., 0., 0.62))
                            .border_1()
                            .border_color(hsla(0., 0., 1., 0.7))
                            .child(crate::chrome::toolbar::sized_glyph(
                                "close-pane",
                                rgb(0xffffff).into(),
                                false,
                                11.,
                            )),
                    ),
                );
            } else {
                let mono = c.kind == Kind::Reference;
                let mut font = w.text_style().font();
                font.weight = FontWeight::MEDIUM;
                if mono {
                    font.family = "Consolas".into();
                }
                let display = caption::middle_with_font(w, &label, 11., 220., font);
                row = row.child(
                    item.flex()
                        .items_center()
                        .gap(px(5.))
                        .px(px(7.))
                        .h(px(22.))
                        .rounded_full()
                        .bg(p.pill())
                        .border_1()
                        .border_color(p.card_border())
                        .child(if c.path.ends_with('/') {
                            toolbar::folder_icon(p.accent(), 12.).into_any_element()
                        } else {
                            toolbar::document_icon(mono, p.accent(), 12.).into_any_element()
                        })
                        .child(
                            div()
                                .whitespace_nowrap()
                                .line_height(px(14.))
                                .text_size(px(11.))
                                .font_weight(gpui::FontWeight::MEDIUM)
                                .when(mono, |s| s.font_family("Consolas"))
                                .text_color(p.ink)
                                .child(display),
                        )
                        .child(close.size(px(14.)).child(
                            crate::chrome::toolbar::sized_glyph(
                                "close-pane",
                                p.tertiary(),
                                false,
                                14.,
                            ),
                        )),
                );
            }
        }
        let scroll = d.chip_scroll.clone();
        let row = row.on_scroll_wheel(cx.listener(move |_, e: &gpui::ScrollWheelEvent, _, cx| {
            let delta = e.delta.pixel_delta(px(28.));
            if delta.y.abs() > delta.x.abs() {
                let min = -scroll.max_offset().width;
                scroll.set_offset(gpui::point(
                    (scroll.offset().x + delta.y).clamp(min, px(0.)),
                    px(0.),
                ));
                cx.notify();
                cx.stop_propagation();
            }
        }));
        (h + 6., Some(row.into_any_element()))
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn chip_info(&self) -> (usize, bool, bool) {
        let d = self.composer.draft().unwrap();
        (
            d.chips.len(),
            d.chips.iter().all(|c| !c.loading),
            self.gallery.showing(),
        )
    }
    pub(in crate::workspace_view) fn chip_location(&self, n: usize, close: bool) -> (f32, f32) {
        let d = self.composer.draft().unwrap();
        let b = d.chip_scroll.bounds_for_item(n).unwrap();
        if !close {
            return (b.center().x.into(), b.center().y.into());
        }
        let img = matches!(d.chips[n].kind, Kind::Paste | Kind::Image);
        (
            f32::from(b.right()) - if img { 8. } else { 16. },
            if img {
                f32::from(b.top()) + 8.
            } else {
                b.center().y.into()
            },
        )
    }
    pub(in crate::workspace_view) fn sample_attachment(
        &mut self,
        path: PathBuf,
        cx: &mut Context<Self>,
    ) {
        self.attach_paths(&[path], cx);
    }
    pub(in crate::workspace_view) fn check_chip_thumbnails(&self, w: &Window, cx: &App) {
        let d = self.composer.draft().unwrap();
        let scale = w.scale_factor().max(1.);
        for n in [0, 3] {
            let pic = d.chips[n].preview.as_ref().unwrap();
            assert_eq!((pic.width, pic.height), (840, 420));
            let size = pic.thumbnail.read(cx).0.size(0);
            assert_eq!(u32::from(size.width), (112. * scale).round() as u32);
            assert_eq!(u32::from(size.height), (56. * scale).round() as u32);
        }
    }
    pub(in crate::workspace_view) fn sample_invalid_paste(&mut self, cx: &mut Context<Self>) {
        // Open in the same event, before the decoder can report failure.
        self.attach_image(b"broken image".to_vec(), cx);
        let chip = self.composer.draft().unwrap().chips.last().unwrap();
        assert!(chip.loading);
        self.open_chip(chip.id, cx);
    }
    pub(in crate::workspace_view) fn sample_files(
        &mut self,
        base: &Path,
        item: &gpui::ClipboardItem,
        cx: &mut Context<Self>,
    ) {
        self.attach_paths(
            &[
                base.join("app/缩放.svg"),
                base.join("app/状态.rs"),
                base.join("app/状态.rs"),
                base.join("app"),
            ],
            cx,
        );
        assert!(self.attach_clipboard(item, cx));
    }
    pub(in crate::workspace_view) fn reference_line(&mut self, cx: &mut Context<Self>) {
        self.cite("app/状态.rs", Some(2), cx);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn image_help_uses_the_display_name_and_never_exposes_the_paste_destination() {
        let local = Chip::new("D:/work/图像.png".into(), Kind::Image, None);
        assert_eq!(local.help(&local.label(true)).as_deref(), Some("图像.png"));
        let paste = Chip::new("D:/temp/scratch.png".into(), Kind::Paste, None);
        assert_eq!(paste.help(&paste.label(true)).as_deref(), Some("粘贴的图片"));
        assert_eq!(paste.help(&paste.label(false)).as_deref(), Some("Pasted image"));
    }

    #[test]
    fn references_and_files_precede_text_without_repeating_existing_mentions() {
        let mut d = Draft::default();
        let line = || Chip::new("app/状态.rs".into(), Kind::Reference, Some(2));
        d.add(line());
        assert!(!d.add(line()));
        assert_eq!(d.chips[0].label(false), "@状态.rs:L2");
        assert_eq!(d.outgoing(), "@app/状态.rs:L2");
        assert!(d.has_content(false));
        d.add(Chip::new("D:/work files/notes.md".into(), Kind::File, None));
        d.add(Chip::new("D:/work/app/".into(), Kind::File, None));
        d.text = "  Explain @app/状态.rs:L2  ".into();
        assert_eq!(
            d.outgoing(),
            "@\"D:/work files/notes.md\" @D:/work/app/\nExplain @app/状态.rs:L2"
        );
        assert!(!d.has_content(false));
        assert!(d.has_content(true));
        assert_eq!(d.chips[2].label(false), "app/");
        assert_eq!(d.chips[0].help("@状态.rs:L2"), None);
        assert_eq!(d.chips[1].help("notes.md").as_deref(), Some("D:/work files/notes.md"));
    }
    #[test]
    fn decoding_follows_the_pending_draft_across_hosts_but_never_revives_a_removed_chip() {
        let mut c = Composer::default();
        let source = Key {
            host: None,
            pane: Uuid::new_v4(),
        };
        let target = Key {
            host: Some(Uuid::new_v4()),
            pane: Uuid::new_v4(),
        };
        c.bind_pending(source);
        let image = Chip::new("D:/images/review.png".into(), Kind::Image, None);
        let id = image.id;
        c.draft_mut().unwrap().add(image);
        c.move_pending(source, target);
        c.bind_pending(target);
        assert!(c.draft().unwrap().has_local_attachments());
        assert!(c.pending_input().is_none());
        assert!(c.loading_chip(id).is_some());
        c.draft_mut().unwrap().chips.clear();
        c.draft_mut()
            .unwrap()
            .add(Chip::new("D:/images/review.png".into(), Kind::Image, None));
        assert!(c.loading_chip(id).is_none());
        c.draft_mut().unwrap().chips.clear();
        c.draft_mut()
            .unwrap()
            .add(Chip::new("src/app.rs".into(), Kind::Reference, None));
        assert!(!c.draft().unwrap().has_local_attachments());
        assert!(c.pending_input().is_some());
    }
    #[test]
    fn pending_launch_waits_for_pasted_image_decoding() {
        let mut c = Composer::default();
        c.bind_pending(Key {
            host: None,
            pane: Uuid::new_v4(),
        });
        let d = c.draft_mut().unwrap();
        d.text = "check".into();
        d.add(Chip::new("unwritten.png".into(), Kind::Paste, None));
        assert_eq!(c.pending_input(), None);
        c.draft_mut().unwrap().chips.clear();
        assert_eq!(c.pending_input().as_deref(), Some("check"));
    }
    #[test]
    fn clipboard_images_stay_in_memory_until_submit_and_are_not_history_entries() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("clipboard.png");
        let image = Arc::new(gpui::Image::from_bytes(
            gpui::ImageFormat::Png,
            vec![1, 2, 3],
        ));
        let mut d = Draft::default();
        let mut chip = Chip::new(file.to_string_lossy().to_string(), Kind::Paste, None);
        chip.paste = Some(Arc::new(Paste {
            path: file.clone(),
            image,
            written: OnceLock::new(),
        }));
        d.add(chip);
        assert!(!file.exists());
        assert!(d.images().prepare(true));
        assert_eq!(std::fs::read(&file).unwrap(), [1, 2, 3]);
        d.complete(Ok(()), Some(String::new()));
        assert!(d.history.is_empty());
    }
}
