//! Lazy transcript thumbnails and the window-wide image viewer.
use super::super::inspector::preview::{
    self,
    toolbar::{folder_icon, icon, Icon},
};
use super::*;
use crate::terminal::transcript::photo::Photo;
use std::{cell::Cell, path::PathBuf};

type Texture = Arc<gpui::RenderImage>;
struct Thumb {
    bitmap: Option<Texture>,
    used: Cell<Instant>,
}

// DeckImageLightbox has the same 140 ms ease-out in both directions.
// Hold the last painted frame if Esc interrupts the opening transition.
struct Fade {
    clock: transition::Clock,
    from: f32,
    opacity: f32,
    closing: bool,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    sample_exit: Option<f32>,
}
impl Fade {
    const SECONDS: f32 = 0.14;

    fn open() -> Self {
        Self {
            clock: transition::Clock::start(),
            from: 0.,
            opacity: 0.,
            closing: false,
            #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
            sample_exit: None,
        }
    }

    fn dismiss(&mut self) {
        if !self.closing {
            self.closing = true;
            self.from = self.opacity;
            self.clock = transition::Clock::start();
            #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
            {
                self.clock.sample = self.sample_exit.take();
            }
        }
    }

    fn advance(&mut self, seconds: f32, enabled: bool) -> bool {
        let end = if self.closing { 0. } else { 1. };
        if !enabled || seconds >= Self::SECONDS || self.opacity == end {
            self.opacity = end;
            return false;
        }
        let progress = settings_switch::ease_out(seconds / Self::SECONDS);
        self.opacity = self.from + (end - self.from) * progress;
        self.opacity != end
    }
}
pub(in crate::workspace_view::deck) enum PhotoInput {
    Available(Photo),
    Pending(Uuid),
    Unavailable,
}

struct Zoom {
    id: Uuid,
    fade: Fade,
    dimensions: (u32, u32),
    pending_chip: Option<Uuid>,
    name: String,
    file: Option<(PathBuf, Option<u64>)>,
    bitmap: Option<Texture>,
    failed: bool,
    actual: bool,
    scroll: ScrollHandle,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Tool {
    Zoom,
    Preview,
    Reveal,
    Open,
    Close,
}
impl Tool {
    fn visible(self, shrunk: bool, file: bool) -> bool {
        match self {
            Self::Zoom => shrunk,
            Self::Preview | Self::Reveal | Self::Open => file,
            Self::Close => true,
        }
    }

    fn label(self, actual: bool, zh: bool) -> (&'static str, &'static str) {
        let (id, chinese, english) = match self {
            Self::Zoom if actual => ("turn-zoom", "适应窗口", "Fit to window"),
            Self::Zoom => ("turn-zoom", "实际大小", "Actual size"),
            Self::Preview => ("turn-preview", "在侧栏预览", "Preview in sidebar"),
            Self::Reveal => ("turn-reveal", "在文件资源管理器中显示", "Show in File Explorer"),
            Self::Open => ("turn-open", "用默认应用打开", "Open with default app"),
            Self::Close => ("turn-close", "关闭 (Esc)", "Close (Esc)"),
        };
        (id, if zh { chinese } else { english })
    }

    fn glyph(self, actual: bool, white: Hsla) -> gpui::AnyElement {
        let name = match self {
            Self::Zoom => {
                let kind = if actual { Icon::Fit } else { Icon::Actual };
                return icon(kind, white, 15.).into_any_element();
            }
            Self::Preview => "◨",
            Self::Reveal => return folder_icon(white, 15.).into_any_element(),
            Self::Open => return icon(Icon::Open, white, 15.).into_any_element(),
            Self::Close => "close-pane",
        };
        crate::chrome::toolbar::sized_glyph(name, white, false, 16.).into_any_element()
    }
}

fn unavailable(name: &str, zh: bool, color: Hsla, size: f32) -> impl IntoElement {
    div()
        .flex()
        .items_center()
        .max_w_full()
        .px(px(8.))
        .gap(px(5.))
        .text_color(color)
        .text_size(px(size))
        .child(icon(Icon::PhotoError, color, size + 2.))
        .child(div().min_w_0().truncate().child(if zh {
            format!("无法显示图片：{name}")
        } else {
            format!("Image unavailable: {name}")
        }))
}

#[derive(Default)]
pub(in crate::workspace_view::deck) struct Gallery {
    target: Option<Target>,
    key: Option<Key>,
    revision: u64,
    loading: HashSet<String>,
    small: HashMap<String, Thumb>,
    zoom: Option<Zoom>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    points: std::rc::Rc<std::cell::RefCell<HashMap<(usize, usize), gpui::Bounds<Pixels>>>>,
}

fn dispose(bitmap: Texture, cx: &mut App) {
    cx.defer(move |cx| cx.drop_image(bitmap, None))
}
impl Gallery {
    pub(in crate::workspace_view::deck) fn showing(&self) -> bool {
        self.zoom.is_some()
    }
    fn close(&mut self, cx: &mut App) {
        if let Some(bitmap) = self.zoom.take().and_then(|z| z.bitmap) {
            dispose(bitmap, cx)
        }
    }
    fn dismiss(&mut self, id: Uuid, cx: &mut App) {
        let Some(z) = self.zoom.as_mut().filter(|z| z.id == id) else {
            return;
        };
        z.fade.dismiss();
        if z.fade.opacity == 0. {
            self.close(cx);
        }
    }
    pub(in crate::workspace_view::deck) fn tick(
        &mut self,
        motion: Motion,
        w: &mut Window,
        cx: &mut App,
    ) {
        let Some(z) = &mut self.zoom else {
            return;
        };
        let fade = &mut z.fade;
        let enabled = motion != Motion::Off && !crate::config::reduce_motion();
        if fade.advance(fade.clock.elapsed(), enabled) {
            #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
            if fade.clock.sample.is_some() {
                return;
            }
            w.request_animation_frame();
        } else if fade.closing {
            self.close(cx);
        }
    }
    pub(in crate::workspace_view::deck) fn reset(&mut self, cx: &mut App) {
        self.close(cx);
        for (_, thumb) in self.small.drain() {
            if let Some(pic) = thumb.bitmap {
                dispose(pic, cx)
            }
        }
        self.loading.clear();
        self.revision = self.revision.wrapping_add(1);
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        self.points.borrow_mut().clear();
    }
    pub(in crate::workspace_view::deck) fn bind(
        &mut self,
        key: Option<Key>,
        target: &Option<Target>,
        cx: &mut App,
    ) {
        if self.key != key || &self.target != target {
            self.reset(cx);
            self.key = key;
            self.target = target.clone();
        }
    }
    fn insert(&mut self, hash: String, bitmap: Option<Texture>, cx: &mut App) {
        if self.small.len() >= 48 {
            if let Some(old) = self
                .small
                .iter()
                .min_by_key(|(_, pic)| pic.used.get())
                .map(|(k, _)| k.clone())
            {
                if let Some(pic) = self.small.remove(&old).and_then(|t| t.bitmap) {
                    dispose(pic, cx)
                }
            }
        }
        self.small.insert(
            hash,
            Thumb {
                bitmap,
                used: Cell::new(Instant::now()),
            },
        );
    }
}
fn decode(data: Vec<u8>, full: bool) -> Option<(Texture, u32, u32)> {
    // Apply EXIF orientation before measuring and downsampling, like the inspector.
    let mut pixels = preview::raster(&data)?;
    let (width, height) = pixels.dimensions();
    let limit = if full { 6144 } else { 640 };
    if width.max(height) > limit {
        pixels = image::DynamicImage::ImageRgba8(pixels)
            .thumbnail(limit, limit)
            .into_rgba8();
    }
    for p in pixels.pixels_mut() {
        p.0.swap(0, 2);
    }
    Some((
        Arc::new(gpui::RenderImage::new([image::Frame::new(pixels)])),
        width,
        height,
    ))
}
fn fitted(w: u32, h: u32, room: (f32, f32)) -> (f32, f32) {
    if w == 0 || h == 0 {
        return (160f32.min(room.0), 120f32.min(room.1));
    }
    let (w, h) = (w as f32, h as f32);
    let scale = 1f32.min(room.0 / w).min(room.1 / h);
    ((w * scale).round().max(1.), (h * scale).round().max(1.))
}
impl Agents {
    fn load_photo(&mut self, photo: Photo, zoom: Option<Uuid>, cx: &mut Context<Self>) {
        if zoom.is_none()
            && (self.gallery.loading.len() >= 2
                || self.gallery.small.contains_key(&photo.hash)
                || !self.gallery.loading.insert(photo.hash.clone()))
        {
            return;
        }
        let revision = self.gallery.revision;
        let target = self.thread.target.clone();
        let hash = photo.hash.clone();
        let task = crate::remote::runtime()
            .spawn_blocking(move || decode(photo.read(target.as_ref())?, zoom.is_some()));
        cx.spawn(async move |weak, cx| {
            let result = task.await.ok().flatten();
            let _ = weak.update(cx, |v, cx| {
                let gallery = &mut v.gallery;
                if gallery.revision != revision {
                    return;
                }
                if let Some(id) = zoom {
                    let Some(z) = gallery
                        .zoom
                        .as_mut()
                        .filter(|z| z.id == id && !z.fade.closing)
                    else {
                        return;
                    };
                    if let Some((pic, w, h)) = result {
                        z.dimensions = (w, h);
                        z.bitmap = Some(pic);
                    } else {
                        z.failed = true;
                    }
                } else {
                    gallery.loading.remove(&hash);
                    gallery.insert(hash, result.map(|t| t.0), cx);
                }
                cx.notify();
            });
        })
        .detach();
    }
    pub(in crate::workspace_view::deck) fn enlarge(
        &mut self,
        source: PhotoInput,
        name: String,
        file: Option<(PathBuf, Option<u64>)>,
        cx: &mut Context<Self>,
    ) {
        self.cover_editor();
        self.gallery.close(cx);
        let id = Uuid::new_v4();
        let (dimensions, pending_chip) = match &source {
            PhotoInput::Available(photo) => ((photo.width, photo.height), None),
            PhotoInput::Pending(chip) => ((0, 0), Some(*chip)),
            PhotoInput::Unavailable => ((0, 0), None),
        };
        self.gallery.zoom = Some(Zoom {
            id,
            fade: Fade::open(),
            dimensions,
            pending_chip,
            name,
            // A pending draft can move to a remote host with its local chips still attached.
            file: file.filter(|_| self.selection.is_some_and(|key| key.host.is_none())),
            bitmap: None,
            failed: matches!(&source, PhotoInput::Unavailable),
            actual: false,
            scroll: Default::default(),
        });
        if let PhotoInput::Available(photo) = source {
            self.load_photo(photo, Some(id), cx);
        }
        cx.notify();
    }

    // A click during the initial attachment decode joins that same job. An
    // intervening dismissal or chip replacement must never reopen the viewer.
    pub(in crate::workspace_view::deck) fn finish_chip_photo(
        &mut self,
        chip: Uuid,
        result: Option<(Photo, u64)>,
        cx: &mut Context<Self>,
    ) {
        let Some(z) = self.gallery.zoom.as_mut()
            .filter(|z| !z.fade.closing && z.pending_chip == Some(chip))
        else {
            return;
        };
        z.pending_chip = None;
        if let Some((photo, bytes)) = result {
            z.dimensions = (photo.width, photo.height);
            if let Some((_, size)) = &mut z.file {
                *size = Some(bytes);
            }
            let id = z.id;
            self.load_photo(photo, Some(id), cx);
        } else {
            z.failed = true;
        }
        cx.notify();
    }
    pub(super) fn photo_grid(
        &self,
        row: usize,
        c: Paint,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let msg = &self.thread.messages[row];
        if msg.images.is_empty() {
            return None;
        }
        let many = msg.images.len() > 1;
        let badges = many && msg.bubble_text().contains("[图");
        let mut grid = div()
            .flex()
            .flex_col()
            .items_start()
            .gap(px(6.))
            .flex_shrink_0();
        let available = self.column.text_width() - 72. - 30.;
        let cols = msg.images.len().min(3);
        let width = ((available - 6. * (cols - 1) as f32) / cols as f32).max(24.);
        let room = if many {
            (width.min(132.), 112.)
        } else {
            (width.min(320.), 240.)
        };
        for (line, group) in msg.images.chunks(3).enumerate() {
            let mut strip = div().flex().gap(px(6.)).items_start().flex_shrink_0();
            for (col, photo) in group.iter().enumerate() {
                let n = line * 3 + col;
                let (width, height) = fitted(photo.width, photo.height, room);
                let hash = photo.hash.clone();
                let item = self.gallery.small.get(&hash);
                let fetch = item.is_none() && !self.gallery.loading.contains(&hash);
                let revision = self.gallery.revision;
                let weak = cx.weak_entity();
                let meta = photo.clone();
                let source = meta.clone();
                let name = if c.zh {
                    "消息中的图片"
                } else {
                    "Message image"
                };
                #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                let points = self.gallery.points.clone();
                let mut tile = div()
                    .id(gpui::ElementId::Name(
                        format!("turn-photo-{row}-{n}").into(),
                    ))
                    .relative()
                    .flex()
                    .items_center()
                    .justify_center()
                    .flex_shrink_0()
                    .overflow_hidden()
                    .rounded(px(8.))
                    .w(px(width))
                    .h(px(height))
                    .bg(c.code)
                    .cursor_pointer()
                    .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                    .on_click(cx.listener(move |v, _, _, cx| {
                        cx.stop_propagation();
                        v.enlarge(PhotoInput::Available(source.clone()), name.into(), None, cx)
                    }));
                if let Some(pic) = item.and_then(|t| t.bitmap.clone()) {
                    tile = tile.child(
                        gpui::img(pic)
                            .rounded(px(8.))
                            .size_full()
                            .object_fit(gpui::ObjectFit::Contain),
                    );
                } else if item.is_some() {
                    tile = tile.child(unavailable(name, c.zh, c.p.tertiary(), 11.));
                } else {
                    tile = tile.child(icon(Icon::Photo, c.p.tertiary(), 16.));
                }
                if badges {
                    tile = tile.child(
                        div()
                            .absolute()
                            .top(px(5.))
                            .left(px(5.))
                            .rounded_full()
                            .px(px(5.))
                            .py(px(2.))
                            .bg(hsla(0., 0., 0., 0.55))
                            .text_color(rgb(0xffffff))
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_size(px(10.))
                            .line_height(px(12.))
                            .child(if c.zh {
                                format!("图{}", n + 1)
                            } else {
                                format!("Fig. {}", n + 1)
                            }),
                    );
                }
                tile = tile
                    .child(
                        div()
                            .absolute()
                            .inset_0()
                            .border_1()
                            .rounded(px(8.))
                            .border_color(c.border),
                    )
                    .child(
                        gpui::canvas(
                            |_, _, _| (),
                            move |b, _, w, cx| {
                                if !b.intersects(&w.content_mask().bounds) {
                                    return;
                                }
                                #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                                points.borrow_mut().insert((row, n), b);
                                cx.defer(move |cx| {
                                    let _ = weak.update(cx, |v, cx| {
                                        if v.gallery.revision != revision {
                                            return;
                                        }
                                        if let Some(item) = v.gallery.small.get(&hash) {
                                            item.used.set(Instant::now());
                                        } else if fetch {
                                            v.load_photo(meta, None, cx);
                                        }
                                    });
                                });
                            },
                        )
                        .absolute()
                        .inset_0(),
                    );
                strip = strip.child(tile);
            }
            grid = grid.child(strip);
        }
        Some(grid.into_any_element())
    }
    pub(in crate::workspace_view::deck) fn photo_key(
        &mut self,
        e: &KeyDownEvent,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(id) = self.gallery.zoom.as_ref().map(|z| z.id) else {
            return false;
        };
        if e.keystroke.key == "escape" {
            self.photo_action(id, Tool::Close, cx);
        }
        cx.stop_propagation();
        true
    }

    fn photo_action(&mut self, id: Uuid, tool: Tool, cx: &mut Context<Self>) {
        let Some(z) = self
            .gallery
            .zoom
            .as_mut()
            .filter(|z| z.id == id && !z.fade.closing)
        else {
            return;
        };
        match (tool, &z.file) {
            (Tool::Zoom, _) => {
                z.actual = !z.actual;
                z.scroll = Default::default();
            }
            (Tool::Close, _) => self.gallery.dismiss(id, cx),
            (Tool::Preview, Some((path, _))) => {
                let path = path.to_string_lossy().into_owned();
                self.gallery.dismiss(id, cx);
                self.preview_link(&path, None, cx);
            }
            (Tool::Reveal, Some((path, _))) => cx.reveal_path(path),
            (Tool::Open, Some((path, _))) => cx.open_with_system(path),
            (_, None) => return,
        }
        cx.notify();
    }
    pub(in crate::workspace_view::deck) fn photo_viewer(
        &self,
        p: Palette,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let z = self.gallery.zoom.as_ref()?;
        let id = z.id;
        let zh = self.language.is_chinese();
        let white = hsla(0., 0., 1., 1.);
        let (width, height) = z.dimensions;
        let viewport = w.viewport_size();
        let room = (
            (f32::from(viewport.width) - 112.).max(80.),
            (f32::from(viewport.height) - 128.).max(80.),
        );
        let (fit_w, fit_h) = fitted(width, height, room);
        let shrunk = width as f32 > room.0 + 0.5 || height as f32 > room.1 + 0.5;
        let actual = shrunk && z.actual;
        let mut layer = div()
            .id("turn-lightbox")
            .absolute()
            .inset_0()
            .occlude()
            .opacity(z.fade.opacity)
            .bg(hsla(0., 0., 0., 0.78))
            .flex()
            .items_center()
            .justify_center()
            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
            .on_click(cx.listener(move |v, _, _, cx| {
                cx.stop_propagation();
                v.photo_action(id, Tool::Close, cx);
            }));
        let mut caption = if width > 0 && height > 0 {
            format!("{}  ·  {width} × {height}", z.name)
        } else {
            z.name.clone()
        };
        if let Some((_, Some(size))) = &z.file {
            caption.push_str("  ·  ");
            caption.push_str(&preview::bytes(*size));
        }
        let mut font = w.text_style().font();
        font.weight = FontWeight::MEDIUM;
        let caption = caption::middle_with_font(
            w,
            &caption,
            11.5,
            (f32::from(viewport.width) - 24.).max(0.),
            font,
        );
        if let Some(bitmap) = z.bitmap.clone() {
            let (x, y) = if actual {
                (width as f32, height as f32)
            } else {
                (fit_w, fit_h)
            };
            let image = div()
                .id("turn-zoom-image")
                .flex_shrink_0()
                .w(px(x))
                .h(px(y))
                .when(!actual, |s| {
                    s.shadow(vec![gpui::BoxShadow {
                        color: hsla(0., 0., 0., 0.5),
                        offset: gpui::point(px(0.), px(6.)),
                        blur_radius: px(24.),
                        spread_radius: px(0.),
                    }])
                })
                .when(shrunk, |s| s.cursor_pointer())
                .child(
                    gpui::img(bitmap)
                        .size_full()
                        .object_fit(gpui::ObjectFit::Contain),
                )
                .on_click(cx.listener(move |v, _, _, cx| {
                    cx.stop_propagation();
                    if shrunk {
                        v.photo_action(id, Tool::Zoom, cx);
                    }
                }));
            layer = if actual {
                layer.child(
                    div()
                        .id("turn-pan")
                        .track_scroll(&z.scroll)
                        .w_full()
                        .h(px(room.1))
                        .overflow_scroll()
                        .child(
                            div()
                                .w(px(x.max(f32::from(viewport.width))))
                                .h(px(y.max(room.1)))
                                .flex()
                                .items_center()
                                .justify_center()
                                .child(image),
                        ),
                )
                .child(Self::rail(&z.scroll, RailAxis::Vertical, p, cx))
                .child(Self::rail(&z.scroll, RailAxis::Horizontal, p, cx))
            } else {
                layer.child(image)
            };
        } else if z.failed {
            layer = layer.child(unavailable(&z.name, zh, white.opacity(0.85), 13.));
        } else {
            layer = layer.child(icon(Icon::Photo, white.opacity(0.5), 28.));
        }
        let mut toolbar = div()
            .absolute()
            .top(px(14.))
            .right(px(16.))
            .flex()
            .items_center()
            .gap(px(6.));
        for tool in [
            Tool::Zoom,
            Tool::Preview,
            Tool::Reveal,
            Tool::Open,
            Tool::Close,
        ] {
            if !tool.visible(shrunk, z.file.is_some()) {
                continue;
            }
            let (button, help) = tool.label(actual, zh);
            toolbar = toolbar.child(
                div()
                    .id(button)
                    .size(px(30.))
                    .rounded_full()
                    .flex()
                    .items_center()
                    .justify_center()
                    .cursor_pointer()
                    .bg(white.opacity(0.14))
                    .hover(move |s| s.bg(white.opacity(0.24)))
                    .child(tool.glyph(actual, white))
                    .deck_help(help)
                    .on_click(cx.listener(move |v, _, _, cx| {
                        cx.stop_propagation();
                        v.photo_action(id, tool, cx);
                    })),
            );
        }
        Some(
            layer
                .child(toolbar)
                .child(
                    div()
                        .absolute()
                        .bottom(px(20.))
                        .left_0()
                        .right_0()
                        .flex()
                        .justify_center()
                        .child(
                            div()
                                .px(px(12.))
                                .py(px(6.))
                                .rounded_full()
                                .bg(hsla(0., 0., 0., 0.45))
                                .text_color(white.opacity(0.82))
                                .font_weight(FontWeight::MEDIUM)
                                .text_size(px(11.5))
                                .line_height(px(14.))
                                .whitespace_nowrap()
                                .child(caption),
                        ),
                )
                .into_any_element(),
        )
    }
}
#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    // Arm before the real Escape event so scheduling cannot miss the midpoint.
    pub(in crate::workspace_view) fn sample_photo_exit(
        &mut self,
        hold: bool,
        cx: &mut Context<Self>,
    ) -> bool {
        let enabled = self.motion != Motion::Off && !crate::config::reduce_motion();
        if enabled {
            let fade = &mut self.gallery.zoom.as_mut().unwrap().fade;
            if hold {
                assert!(!fade.closing && fade.opacity == 1.);
                fade.sample_exit = Some(Fade::SECONDS / 2.);
            } else {
                assert!(fade.closing && (fade.opacity - 0.315).abs() < 0.002);
                fade.clock.sample = None;
                cx.notify();
            }
        }
        enabled
    }

    pub(in crate::workspace_view) fn photo_state(
        &self,
    ) -> (usize, usize, bool, bool, Option<(f32, f32)>) {
        let g = &self.gallery;
        let point = g
            .points
            .borrow()
            .get(&(self.thread.messages.len().saturating_sub(1), 0))
            .map(|b| (f32::from(b.center().x), f32::from(b.center().y)));
        (
            g.small.values().filter(|v| v.bitmap.is_some()).count(),
            g.small.len(),
            g.zoom.as_ref().is_some_and(|z| z.bitmap.is_some()),
            g.zoom.as_ref().is_some_and(|z| z.actual),
            point,
        )
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn lightbox_uses_the_same_ease_out_when_opening_and_dismissing() {
        let mut fade = Fade::open();
        assert!(fade.advance(0., true));
        assert_eq!(fade.opacity, 0.);
        assert!(fade.advance(0.07, true));
        assert!((fade.opacity - 0.685).abs() < 0.002);
        assert!(!fade.advance(0.14, true));
        assert_eq!(fade.opacity, 1.);
        fade.dismiss();
        assert!(fade.advance(0.07, true));
        assert!((fade.opacity - 0.315).abs() < 0.002);
        assert!(!fade.advance(0.14, true));
        assert_eq!(fade.opacity, 0.);
    }

    #[test]
    fn escape_reverses_from_the_painted_opacity_and_never_restarts_the_exit() {
        let mut fade = Fade::open();
        fade.advance(0.035, true);
        let painted = fade.opacity;
        fade.dismiss();
        assert!(fade.advance(0., true));
        assert_eq!(fade.opacity, painted);
        fade.advance(0.07, true);
        let half = fade.opacity;
        fade.dismiss();
        assert!(fade.advance(0.07, true));
        assert_eq!(fade.opacity, half);
        assert!(half < painted);
        assert!(!fade.advance(0.08, false));
        assert_eq!(fade.opacity, 0.);

        let mut instant = Fade::open();
        assert!(!instant.advance(0., false));
        assert_eq!(instant.opacity, 1.);
        instant.dismiss();
        assert!(!instant.advance(0., false));
        assert_eq!(instant.opacity, 0.);
    }

    #[test]
    fn only_file_photos_expose_local_actions_and_only_shrunk_images_can_zoom() {
        for file in [false, true] {
            for shrunk in [false, true] {
                assert!(Tool::Close.visible(shrunk, file));
                assert_eq!(Tool::Zoom.visible(shrunk, file), shrunk);
                for tool in [Tool::Preview, Tool::Reveal, Tool::Open] {
                    assert_eq!(tool.visible(shrunk, file), file);
                }
            }
        }
        assert_eq!(Tool::Zoom.label(false, true).1, "实际大小");
        assert_eq!(Tool::Zoom.label(true, true).1, "适应窗口");
    }

    #[test]
    fn fixed_thumbnail_boxes_match_the_single_and_three_column_limits() {
        assert_eq!(fitted(1200, 800, (320., 240.)), (320., 213.));
        assert_eq!(fitted(800, 1200, (132., 112.)), (75., 112.));
        assert_eq!(fitted(40, 24, (320., 240.)), (40., 24.));
        assert_eq!(fitted(0, 0, (132., 112.)), (132., 112.));
    }
    #[test]
    fn thumbnail_and_full_caption_use_the_oriented_jpeg_dimensions() {
        use image::ImageEncoder;
        let mut jpeg = Vec::new();
        let mut encoder = image::codecs::jpeg::JpegEncoder::new(&mut jpeg);
        encoder
            .set_exif_metadata(
                b"II\x2a\0\x08\0\0\0\x01\0\x12\x01\x03\0\x01\0\0\0\x06\0\0\0\0\0\0\0".to_vec(),
            )
            .unwrap();
        encoder.encode_image(&image::RgbImage::new(48, 24)).unwrap();
        drop(encoder);
        for full in [false, true] {
            let (_, width, height) = decode(jpeg.clone(), full).unwrap();
            assert_eq!((width, height), (24, 48));
        }
    }

    #[test]
    fn thumbnail_decode_limits_pixels_and_preserves_bgra_and_alpha() {
        assert!(decode(vec![0; 10], false).is_none());
        let src = image::RgbaImage::from_pixel(900, 450, image::Rgba([213, 45, 11, 180]));
        let mut png = Vec::new();
        src.write_to(&mut std::io::Cursor::new(&mut png), image::ImageFormat::Png)
            .unwrap();
        let (texture, w, h) = decode(png.clone(), false).unwrap();
        assert_eq!((w, h), (900, 450));
        let bytes = texture.as_bytes(0).unwrap();
        assert_eq!(bytes.len(), 640 * 320 * 4);
        assert_eq!(&bytes[..4], &[11, 45, 213, 180]);
        assert_eq!(
            decode(png, true).unwrap().0.as_bytes(0).unwrap().len(),
            900 * 450 * 4
        );
    }
}
