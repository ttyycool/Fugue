//! ThemeChromaPicker. Keep requested OKLCH coordinates while the draft
//! holds only the mapped opaque color.
use super::*;
use gpui::{point, Bounds};
use std::cell::Cell;
use std::sync::Arc;
mod color;
use color::{Axis, Color};

#[derive(Clone, Copy, Debug, PartialEq)]
enum Part {
    Hex,
    Plane,
    Slider(Axis),
}

impl Part {
    fn next(self, backwards: bool) -> Self {
        use Axis::*;
        use Part::*;
        const ORDER: [Part; 5] = [Hex, Plane, Slider(Hue), Slider(Chroma), Slider(Lightness)];
        let i = ORDER.iter().position(|p| *p == self).unwrap();
        ORDER[(i + if backwards { ORDER.len() - 1 } else { 1 }) % ORDER.len()]
    }
}

struct Drag {
    origin: Point<Pixels>,
    live: Rc<Cell<bool>>,
}

// Like SwiftUI's .rect(.bounds), keep the popover attached to the swatch
// through layout changes. A fixture may place it at a known screen point.
#[derive(Clone)]
pub(super) struct SwatchBounds(Rc<Cell<Bounds<Pixels>>>);

impl SwatchBounds {
    pub(super) fn track(draft: &Draft, index: usize) -> Self {
        if draft.field == index {
            if let Some(p) = &draft.chooser {
                if p.anchor.0.get().size.width > px(0.) {
                    return p.anchor.clone();
                }
            }
        }
        Self(Default::default())
    }

    pub(super) fn measure(self) -> impl Fn(Vec<Bounds<Pixels>>, &mut Window, &mut gpui::App) + 'static {
        let rect = self.0;
        move |children, w, _| {
            let Some(&swatch) = children.first() else { return };
            let old = rect.replace(swatch);
            if old.size.width > px(0.) && old != swatch {
                w.request_animation_frame();
            }
        }
    }
}

#[cfg(any(test, feature = "visual-tests"))]
impl From<Point<Pixels>> for SwatchBounds {
    fn from(at: Point<Pixels>) -> Self {
        Self(Rc::new(Cell::new(Bounds::centered_at(at, gpui::size(px(0.), px(24.))))))
    }
}

pub(super) struct Chooser {
    id: Uuid,
    anchor: SwatchBounds,
    requested: Color,
    selected: u32,
    drag: Option<Drag>,
    focus: Part,
    gradients: [[u32; 61]; 3],
}

fn gradients(c: Color) -> [[u32; 61]; 3] {
    [Axis::Hue, Axis::Chroma, Axis::Lightness].map(|axis| c.gradient(axis))
}

impl Chooser {
    fn new(anchor: impl Into<SwatchBounds>, selected: u32) -> Self {
        let requested = Color::from_rgb(selected);
        Self {
            id: Uuid::new_v4(),
            anchor: anchor.into(),
            requested,
            selected,
            drag: None,
            focus: Part::Hex,
            gradients: gradients(requested),
        }
    }

    pub(super) fn typing(&self) -> bool {
        self.focus == Part::Hex
    }

    // The disc and marker describe the displayable color. The slider
    // positions remain in the user's original OKLCH coordinates.
    fn plane_lightness(&self) -> f64 {
        Color::from_rgb(self.selected).l
    }

    fn step(&mut self, delta: f64) -> Option<u32> {
        let Part::Slider(axis) = self.focus else { return None };
        let previous = self.requested;
        self.selected = self.requested.change(axis, previous.fraction(axis) + delta);
        if previous != self.requested {
            self.gradients = gradients(self.requested);
        }
        Some(self.selected)
    }

    pub(super) fn accept(&mut self, rgb: u32) {
        if self.selected != rgb {
            self.selected = rgb;
            self.requested = Color::from_rgb(rgb);
            self.gradients = gradients(self.requested);
        }
    }

    fn update(&mut self, position: Point<Pixels>, end: bool) -> Option<u32> {
        let drag = self.drag.as_ref()?;
        if !drag.live.get() {
            self.drag = None;
            return None;
        }
        let origin = drag.origin;
        if end {
            self.drag = None;
        }
        let x = f32::from(position.x - origin.x) as f64;
        let y = f32::from(position.y - origin.y) as f64;
        let previous = self.requested;
        self.selected = match self.focus {
            Part::Hex => return None,
            Part::Plane => self.requested.plane((x - 92.) / 92., (y - 92.) / 92.),
            Part::Slider(axis) => self.requested.change(axis, (x - 8.) / 168.),
        };
        if previous != self.requested {
            self.gradients = gradients(self.requested);
        }
        Some(self.selected)
    }
}

type Texture = Arc<gpui::RenderImage>;
#[derive(Default)]
pub(in super::super) struct Plane {
    owner: Option<Uuid>,
    current: Option<(f64, Texture)>,
    ready: Option<(f64, Texture)>,
    pending: bool,
}

impl Picker {
    // Coalesce lightness changes to one raster job per picker. Retire old
    // textures from GPUI's atlas when replaced or when the popover closes.
    pub(in super::super) fn prepare_plane(
        &mut self,
        win: &mut Window,
        cx: &mut Context<FugueWorkspace>,
    ) {
        let picker = self.draft.as_ref().and_then(|d| d.chooser.as_ref());
        let id = picker.map(|p| p.id);
        let cache = &mut self.plane;
        if cache.owner != id {
            cache.owner = id;
            cache.ready = None;
            cache.pending = false;
            if let Some((_, old)) = cache.current.take() {
                let _ = win.drop_image(old);
            }
        }
        let Some(picker) = picker else { return };
        let l = picker.plane_lightness();
        if let Some(next) = cache.ready.take() {
            if let Some((_, old)) = cache.current.replace(next) {
                let _ = win.drop_image(old);
            }
        }
        if cache.pending || cache.current.as_ref().is_some_and(|(v, _)| *v == l) {
            return;
        }
        cache.pending = true;
        cx.spawn(async move |weak, cx| {
            let bitmap = cx
                .background_executor()
                .spawn(async move { color::raster(l) })
                .await;
            let _ = weak.update(cx, |owner, cx| {
                let cache = &mut owner.themes.plane;
                if cache.owner != id {
                    return;
                }
                cache.ready = Some((
                    l,
                    Arc::new(gpui::RenderImage::new([image::Frame::new(bitmap)])),
                ));
                cache.pending = false;
                cx.notify();
            });
        })
        .detach();
    }

    pub(in crate::workspace_view) fn color_drag(&mut self, p: Point<Pixels>, end: bool) -> bool {
        self.draft.as_mut().is_some_and(|d| d.drag_color(p, end))
    }

    pub(in crate::workspace_view) fn interrupt_color_drag(&mut self) {
        let Some(draft) = self.draft.as_mut() else { return };
        draft.token = Rc::new(Uuid::new_v4());
        if let Some(chooser) = &mut draft.chooser {
            chooser.drag = None;
        }
    }
}

impl Draft {
    // The AppKit picker has its own responder chain. Return is consumed by
    // the one-line editor and Tab moves inside the popover, never to Save.
    pub(super) fn picker_key(&mut self, key: &gpui::Keystroke) -> bool {
        let Some(p) = &mut self.chooser else { return false };
        match key.key.as_str() {
            "enter" | "return" => {}
            "tab" => {
                p.drag = None;
                p.focus = p.focus.next(key.modifiers.shift);
                self.lines[self.field].blur();
            }
            _ if p.typing() => return false,
            "left" | "down" | "right" | "up" => {
                let delta = if matches!(key.key.as_str(), "right" | "up") { 0.01 } else { -0.01 };
                if let Some(rgb) = p.step(delta) {
                    self.echo_color(rgb);
                }
            }
            _ => {}
        }
        true
    }

    pub(super) fn open_color(&mut self, index: usize, anchor: impl Into<SwatchBounds>) {
        self.focus(index, false);
        let actual = self.color(index, &self.value.clone().into());
        self.input = format!("#{actual:06X}");
        self.lines[index].start_edit(&self.input);
        // AppKit initially focuses the private hex editor at position zero.
        self.lines[index].move_key(&self.input, "home", false, false);
        self.chooser = Some(Chooser::new(anchor, actual));
    }
    fn drag_color(&mut self, position: Point<Pixels>, end: bool) -> bool {
        let Some(rgb) = self.chooser.as_mut().and_then(|p| p.update(position, end)) else {
            return false;
        };
        self.echo_color(rgb);
        true
    }

    fn echo_color(&mut self, rgb: u32) {
        self.set(self.field, rgb);
        self.pending.remove(&self.field);
        self.lines[self.field].sync_picker_hex(&mut self.input, rgb);
    }
}

fn anchor(rect: Bounds<Pixels>, viewport: gpui::Size<Pixels>) -> Point<Pixels> {
    let center = rect.center();
    let max_x = (viewport.width - px(210.)).max(px(6.));
    let max_y = (viewport.height - px(352.)).max(px(6.));
    let x = (center.x - px(102.)).clamp(px(6.), max_x);
    if rect.bottom() <= max_y {
        return point(x, rect.bottom());
    }
    if rect.top() >= px(352.) {
        return point(x, rect.top() - px(346.));
    }
    // The native popover can extend outside its parent. In a short GPUI
    // window use the side with room, keeping the source color visible.
    let y = (center.y - px(173.)).clamp(px(6.), max_y);
    if rect.right() <= max_x {
        point(rect.right(), y)
    } else {
        point((rect.left() - px(204.)).clamp(px(6.), max_x), y)
    }
}

fn marker(color: Option<u32>) -> gpui::Div {
    div()
        .absolute()
        .size(px(15.))
        .rounded_full()
        .border_2()
        .border_color(gpui::white())
        .shadow_sm()
        .when_some(color, |d, c| d.bg(rgb(c)))
}

fn track(colors: [u32; 61]) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, window, _| {
            for i in 0..60 {
                let left = bounds.left() + bounds.size.width * (i as f32 / 60.);
                let right = bounds.left() + bounds.size.width * ((i + 1) as f32 / 60.);
                let gradient = gpui::linear_gradient(
                    90.,
                    gpui::linear_color_stop(rgb(colors[i]), 0.),
                    gpui::linear_color_stop(rgb(colors[i + 1]), 1.),
                );
                window.paint_quad(gpui::fill(
                    Bounds::new(
                        point(left, bounds.top()),
                        gpui::size(right - left, bounds.size.height),
                    ),
                    gradient,
                ));
            }
        },
    )
    .size_full()
}

impl FugueWorkspace {
    pub(super) fn color_popover(
        &self,
        draft: &Draft,
        theme: crate::theme::ThemeColors,
        cx: &Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let p = draft.chooser.as_ref()?;
        let i = draft.field;
        let label = match i {
            1..=6 => SharedString::from(self.tr(BASE[i - 1].1)),
            7..=22 => SharedString::from(self.tr(ANSI[(i - 7) % 8])),
            _ => SharedString::from((i - 7).to_string()),
        };
        let actual = Color::from_rgb(p.selected);
        let (x, y) = actual.position();
        let corner = anchor(p.anchor.0.get(), self.themes.viewport);
        let token = *draft.token;
        let picker_id = p.id;
        let ring = p.typing() && self.themes.window_active && !self.imports.alert(true);
        let accent: Hsla = rgb(if theme.dark { 0x0a84ff } else { 0x007aff }).into();
        let start = |part: Part| {
            cx.listener(move |this, event: &MouseDownEvent, window, cx| {
                cx.stop_propagation();
                if !window.is_window_active() || this.imports.alert(true) {
                    return;
                }
                if let Some(d) = this.themes.draft.as_mut().filter(|d| *d.token == token && d.field == i) {
                    if let Some(p) = d.chooser.as_mut().filter(|p| p.id == picker_id) {
                        p.focus = part;
                        let live = Rc::new(Cell::new(true));
                        #[cfg(windows)]
                        settings_switch::watch_button_capture(&live, window, cx);
                        p.drag = Some(Drag {
                            origin: point(corner.x + px(10.), corner.y + px(42.)),
                            live,
                        });
                        d.drag_color(event.position, false);
                        cx.notify();
                    }
                }
            })
        };
        let plane = div()
            .relative()
            .size(px(184.))
            .flex_shrink_0()
            .rounded_full()
            .bg(theme.fg_alpha(0.04))
            .when_some(self.themes.plane.current.as_ref(), |d, (_, image)| {
                d.child(gpui::img(image.clone()).size_full())
            })
            .child(
                gpui::canvas(
                    |_, _, _| (),
                    move |rect, _, window, _| {
                        for row in 0..23 {
                            for col in 0..23 {
                                let x = (col - 11) * 8;
                                let y = (row - 11) * 8;
                                if x * x + y * y < 92 * 92 {
                                    let origin = point(
                                        rect.left() + px(91.7 + x as f32),
                                        rect.top() + px(91.7 + y as f32),
                                    );
                                    window.paint_quad(gpui::fill(
                                        Bounds::new(origin, gpui::size(px(0.6), px(0.6))),
                                        theme.fg_alpha(0.16),
                                    ));
                                }
                            }
                        }
                    },
                )
                .absolute()
                .inset_0(),
            )
            .child(
                marker(None)
                    .left(px(84.5 + x * 92.))
                    .top(px(84.5 + y * 92.)),
            )
            .on_mouse_down(MouseButton::Left, start(Part::Plane));
        let sliders = [
            ("Hue", Axis::Hue),
            ("Chroma", Axis::Chroma),
            ("Lightness", Axis::Lightness),
        ]
        .into_iter()
        .enumerate()
        .map(|(i, (label, axis))| {
            let caption = match axis {
                Axis::Hue => format!("{:.0}°", p.requested.h),
                Axis::Chroma => format!("{:.3}", actual.c),
                Axis::Lightness => format!("{:.3}", actual.l),
            };
            div()
                .relative()
                .h(px(34.))
                .flex_shrink_0()
                .text_size(px(11.))
                .child(
                    div()
                        .flex()
                        .justify_between()
                        .child(div().text_color(theme.secondary).child(label))
                        .child(caption),
                )
                .child(
                    div()
                        .absolute()
                        .top(px(24.))
                        .w_full()
                        .h(px(10.))
                        .overflow_hidden()
                        .rounded_full()
                        .child(track(p.gradients[i])),
                )
                .child(
                    marker(Some(p.selected))
                        .left(px(0.5 + 168. * p.requested.fraction(axis) as f32))
                        .top(px(21.5)),
                )
                .on_mouse_down(MouseButton::Left, start(Part::Slider(axis)))
        });
        let card = div()
            .absolute()
            .left(corner.x)
            .top(corner.y)
            .w(px(204.))
            .p(px(10.))
            .flex()
            .flex_col()
            .rounded(px(12.))
            .shadow_lg()
            .bg(theme.raised_surface)
            .text_color(theme.foreground)
            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(4.))
                    .h(px(20.))
                    .mb(px(12.))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .truncate()
                            .text_size(px(12.))
                            .font_weight(FontWeight::SEMIBOLD)
                            .child(label),
                    )
                    .child(
                        div()
                            .relative()
                            .w(px(65.))
                            .h(px(22.))
                            .px(px(4.))
                            .flex()
                            .items_center()
                            .cursor_text()
                            .bg(theme.background)
                            .border_1()
                            .rounded(px(5.))
                            .font_family("Consolas")
                            .border_color(if parse_hex(&draft.input).is_none() {
                                rgb(0xe34239).into()
                            } else {
                                theme.border
                            })
                            .when(ring, |d| d.child(
                                div()
                                    .absolute()
                                    .inset(px(-4.))
                                    .rounded(px(8.))
                                    .border(px(3.))
                                    .border_color(accent.opacity(0.55)),
                            ))
                            .child(draft.lines[i].picker_hex_field(&draft.input, p.typing(), theme))
                            .on_mouse_down(
                                MouseButton::Left,
                                cx.listener(move |this, e, window, cx| {
                                    cx.stop_propagation();
                                    if !window.is_window_active() || this.imports.alert(true) {
                                        return;
                                    }
                                    if let Some(d) = this.themes.draft.as_mut().filter(|d| *d.token == token && d.field == i) {
                                        if let Some(p) = d.chooser.as_mut().filter(|p| p.id == picker_id) {
                                            p.drag = None;
                                            p.focus = Part::Hex;
                                            d.lines[d.field].down(&d.input, e);
                                            cx.notify();
                                        }
                                    }
                                }),
                            ),
                    ),
            )
            .child(plane)
            .child(div().flex().flex_col().gap(px(4.)).children(sliders));
        Some(
            div()
                .absolute()
                .inset_0()
                .occlude()
                .child(card)
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(move |this, _, _, cx| {
                        cx.stop_propagation();
                        if this.imports.alert(true) { return; }
                        if let Some(d) = &mut this.themes.draft {
                            if *d.token == token && d.chooser.as_ref().is_some_and(|p| p.id == picker_id) {
                                d.focus(d.field, false);
                                cx.notify();
                            }
                        }
                    }),
                )
                .into_any_element(),
        )
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl FugueWorkspace {
    pub(in crate::workspace_view) fn picker_lightness(&self) -> (f64, u32) {
        let d = self.themes.draft.as_ref().expect("theme editor");
        let p = d.chooser.as_ref().expect("color popover");
        assert_eq!(p.focus, Part::Slider(Axis::Lightness));
        assert_eq!(p.selected, d.value.colors["cursor"]);
        assert_eq!(d.input, format!("#{:06X}", p.selected));
        (p.requested.l, p.selected)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn out_of_gamut_echo_and_interrupted_drag() {
        let mut p = Chooser::new(Point::default(), 0x0969da);
        let l = p.requested.l;
        p.focus = Part::Slider(Axis::Chroma);
        p.drag = Some(Drag { origin: Point::default(), live: Rc::new(Cell::new(true)) });
        assert_eq!(p.update(point(px(176.), px(0.)), false), Some(0x007aff));
        p.accept(0x007aff);
        assert_eq!(p.requested.l, l);
        assert_eq!(p.plane_lightness(), Color::from_rgb(0x007aff).l);
        assert!((p.plane_lightness() - p.requested.l).abs() > 0.01);
        assert_eq!(p.requested.c, 0.37);
        assert_eq!(p.update(point(px(92.), px(0.)), true), Some(0x126ad7));
        assert!(p.update(Point::default(), false).is_none());
        assert_eq!(p.selected, 0x126ad7);
    }

    #[test]
    fn cancelled_capture_ignores_late_release_and_keeps_slider_focus() {
        let mut p = Chooser::new(Point::default(), 0x0969da);
        let live = Rc::new(Cell::new(true));
        p.focus = Part::Slider(Axis::Lightness);
        p.drag = Some(Drag { origin: Point::default(), live: live.clone() });
        let before = p.update(point(px(92.), px(3.)), false).unwrap();
        live.set(false);
        assert_eq!(p.update(point(px(174.), px(0.)), true), None);
        assert_eq!(p.selected, before);
        assert!(p.drag.is_none());
        assert!(p.step(0.01).is_some());
        assert!((p.requested.l - 0.51).abs() < 1e-10);
    }

    #[test]
    fn picker_tab_and_arrows_use_requested_coordinates_and_stay_in_the_popover() {
        let mut d = Draft::new(FugueTheme::default_light(), true);
        d.set(3, 0x0969da);
        d.open_color(3, Point::default());
        let key = |s| gpui::Keystroke::parse(s).unwrap();
        assert!(d.picker_key(&key("enter")));
        assert!(!d.picker_key(&key("right")));
        assert!(d.picker_key(&key("tab")));
        assert_eq!(d.chooser.as_ref().unwrap().focus, Part::Plane);
        assert!(d.picker_key(&key("left")));
        assert_eq!(d.input, "#0969DA");
        for axis in [Axis::Hue, Axis::Chroma, Axis::Lightness] {
            assert!(d.picker_key(&key("tab")));
            let p = d.chooser.as_ref().unwrap();
            assert_eq!(p.focus, Part::Slider(axis));
            let before = p.requested.fraction(axis);
            for (arrow, shift) in [("up", 0.01), ("right", 0.02), ("down", 0.01), ("left", 0.)] {
                assert!(d.picker_key(&key(arrow)));
                let p = d.chooser.as_ref().unwrap();
                assert!((p.requested.fraction(axis) - (before + shift)).abs() < 1e-10);
                assert_eq!(d.input, format!("#{:06X}", p.selected));
                assert_eq!(d.value.colors["cursor"], p.selected);
            }
        }
        assert!(d.picker_key(&key("tab")));
        assert!(d.chooser.as_ref().unwrap().typing());
        assert_eq!(d.lines[3].selected(&d.input), 0..0);
        assert!(d.picker_key(&key("shift-tab")));
        assert_eq!(d.chooser.as_ref().unwrap().focus, Part::Slider(Axis::Lightness));
    }

    #[test]
    fn keyboard_steps_clamp_without_wrapping_or_recalculating_from_rgb() {
        let mut p = Chooser::new(Point::default(), 0x0969da);
        p.focus = Part::Slider(Axis::Chroma);
        p.step(1.).unwrap();
        p.step(0.01).unwrap();
        assert_eq!(p.requested.c, color::MAX);
        p.step(-0.01).unwrap();
        assert!((p.requested.c - color::MAX * 0.99).abs() < 1e-10);
        p.focus = Part::Slider(Axis::Hue);
        p.step(-1.).unwrap();
        p.step(-0.01).unwrap();
        assert_eq!(p.requested.h, 0.);
    }
    #[test]
    fn position_stays_inside_settings() {
        let size = gpui::size(px(740.), px(640.));
        for (x, y) in [(4., 4.), (725., 623.), (366., 310.)] {
            let rect = Bounds::centered_at(point(px(x), px(y)), gpui::size(px(54.), px(26.)));
            let origin = anchor(rect, size);
            assert!(origin.x >= px(6.) && origin.x + px(204.) <= size.width);
            assert!(origin.y >= px(6.) && origin.y + px(346.) <= size.height);
            assert!(origin.y >= rect.bottom() || origin.y + px(346.) <= rect.top()
                || origin.x >= rect.right() || origin.x + px(204.) <= rect.left());
        }
    }
}
