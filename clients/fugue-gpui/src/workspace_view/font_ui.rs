mod number;
use super::*;
use crate::chrome::chevron;
use crate::cursor_effect::Effect;
use crate::palette_options::{BorderColor, BorderTransition, Edge, CURSORS, FADES, FADE_LABELS};
use crate::palette_options::{LINK, LINK_LABELS};
use crate::terminal::OptionKey;
use crate::typography::{self, Family, Synthesis};
use gpui::{point, ScrollHandle};

#[derive(Clone, Copy, PartialEq, Debug)]
pub(super) enum Field {
    Horizontal,
    Vertical,
    Size,
    Spacing,
    Line,
    Blink,
}
// The preview uses fixed-cell ASCII samples, with one cell reserved for
// the ellipsis when the chosen size or spacing exceeds the box.
fn preview_text(line: &'static str, cells: usize) -> SharedString {
    if line.len() <= cells {
        return line.into();
    }
    if cells == 0 {
        return "".into();
    }
    format!("{}…", &line[..cells - 1]).into()
}

impl Field {
    fn value(self, p: &FuguePreferences) -> f32 {
        match self {
            Self::Horizontal => p.behavior.horizontal,
            Self::Vertical => p.behavior.vertical,
            Self::Size => p.font_size,
            Self::Spacing => p.typography.spacing,
            Self::Line => p.typography.line_adjustment,
            Self::Blink => p.blink_ms as f32,
        }
    }
    fn bounds(self, p: &FuguePreferences) -> (f32, f32) {
        match self {
            Self::Horizontal | Self::Vertical => (0., 48.),
            Self::Size => (8., 64.),
            Self::Spacing => p.typography.spacing_range(),
            Self::Line => (-50., 200.),
            Self::Blink => (1., 60000.),
        }
    }
    fn apply(self, p: &mut FuguePreferences, value: f32) {
        if !value.is_finite() {
            return;
        }
        let (lo, hi) = self.bounds(p);
        let value = value.clamp(lo, hi);
        match self {
            Self::Horizontal => p.behavior.horizontal = value.round(),
            Self::Vertical => p.behavior.vertical = value.round(),
            Self::Size => p.font_size = value.round(),
            Self::Spacing => p.typography.spacing = (value * 100.).round() / 100.,
            Self::Line => p.typography.line_adjustment = (value * 100.).round() / 100.,
            Self::Blink => p.configure_blink(value.round() as u16, true),
        }
    }
    fn formatted(self, p: &FuguePreferences) -> String {
        format!("{:.2}", self.value(p))
            .trim_end_matches('0')
            .trim_end_matches('.')
            .to_string()
    }
}
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub(super) enum Menu {
    Padding,
    Border,
    Transition,
    Inactive,
    Face,
    Unit,
    Synthesis,
    Cursor,
    Blink,
    Shader,
    Scrollback,
    SelectionForeground,
    SelectionBackground,
    OptionKey,
    Links,
}
const HISTORY_MIB: [usize; 6] = [8, 16, 32, 64, 128, 256];
const EDGES: [Edge; 3] = [Edge::Background, Edge::Extend, Edge::Always];
const COLORS: [BorderColor; 4] = [
    BorderColor::Accent,
    BorderColor::Cursor,
    BorderColor::Foreground,
    BorderColor::Custom,
];
const TRANSITIONS: [BorderTransition; 3] = [
    BorderTransition::Fade,
    BorderTransition::Move,
    BorderTransition::Off,
];
const SPEEDS: [(&str, u16); 4] = [("Off", 0), ("Slow", 750), ("Normal", 500), ("Fast", 250)];
use crate::terminal_colors::SelectionSource;
const SOURCES: [SelectionSource; 3] = [
    SelectionSource::Theme,
    SelectionSource::Foreground,
    SelectionSource::Background,
];
impl Menu {
    // The macOS blink picker groups Slow, Normal and Fast between two dividers.
    fn divider_before(self, row: usize) -> bool {
        matches!((self, row), (Menu::Blink, 1 | 4) | (Menu::Synthesis, 2))
    }
    fn offset(self, row: usize) -> f32 {
        let dividers = (0..=row).filter(|&i| self.divider_before(i)).count();
        28. * row as f32 + 9. * dividers as f32
    }
    fn choices(self, p: &FuguePreferences) -> Vec<&'static str> {
        match self {
            Self::OptionKey => OptionKey::LABELS.to_vec(),
            Self::Links => LINK_LABELS.to_vec(),
            Self::SelectionForeground | Self::SelectionBackground => {
                vec!["Theme", "Cell Foreground", "Cell Background"]
            }
            Self::Scrollback => vec!["8 MiB", "16 MiB", "32 MiB", "64 MiB", "128 MiB", "256 MiB"],
            Self::Padding => vec!["Background", "Extend", "Extend Always"],
            Self::Border => vec!["Accent", "Cursor", "Foreground", "Custom"],
            Self::Transition => vec!["Fade", "Move", "Off"],
            Self::Inactive => FADE_LABELS.to_vec(),
            Self::Face => typography::family(&p.font_family).map_or_else(
                || vec!["Regular"],
                |f| f.faces.iter().map(|f| f.name.as_str()).collect(),
            ),
            Self::Synthesis => Synthesis::ALL.map(Synthesis::label).to_vec(),
            Self::Unit => vec!["px", "%"],
            Self::Cursor => CURSORS.map(CursorStyle::label).to_vec(),
            Self::Shader => Effect::ALL.map(Effect::label).to_vec(),
            Self::Blink => vec!["Off", "Slow", "Normal", "Fast", "Custom"],
        }
    }
    fn index(self, p: &FuguePreferences) -> usize {
        match self {
            Self::OptionKey => OptionKey::ALL
                .iter()
                .position(|v| *v == p.option_key)
                .unwrap(),
            Self::Links => LINK.iter().position(|v| *v == p.behavior.links).unwrap(),
            Self::SelectionForeground => SOURCES
                .iter()
                .position(|v| *v == p.terminal_colors.selection_fg)
                .unwrap(),
            Self::SelectionBackground => SOURCES
                .iter()
                .position(|v| *v == p.terminal_colors.selection_bg)
                .unwrap(),
            Self::Scrollback => HISTORY_MIB
                .iter()
                .position(|&v| v == p.scrollback_mib)
                .unwrap_or(1),
            Self::Padding => EDGES.iter().position(|&v| v == p.behavior.edge).unwrap(),
            Self::Border => COLORS
                .iter()
                .position(|&v| v == p.behavior.border_color)
                .unwrap(),
            Self::Transition => TRANSITIONS
                .iter()
                .position(|&v| v == p.behavior.border_transition)
                .unwrap(),
            Self::Inactive => FADES.iter().position(|&v| v == p.behavior.fade).unwrap(),
            Self::Face => typography::family(&p.font_family).map_or(0, |f| p.typography.best(f)),
            Self::Synthesis => Synthesis::ALL
                .iter()
                .position(|v| *v == p.typography.synthesis)
                .unwrap(),
            Self::Unit => p.typography.percent as usize,
            Self::Cursor => CURSORS.iter().position(|v| *v == p.cursor_style).unwrap(),
            Self::Shader => Effect::ALL
                .iter()
                .position(|&e| e == p.cursor_effect)
                .unwrap(),
            Self::Blink if p.custom_blink => 4,
            Self::Blink => SPEEDS
                .iter()
                .position(|(_, ms)| *ms == p.blink_ms)
                .unwrap_or(4),
        }
    }
}
// The 372 pt panel reserves 12 pt for its border and insets, 30 and 22
// for its controls, and two 6 pt gaps. Keep the first list inset in the math.
fn family_scroll_offset(index: Option<usize>, count: usize) -> f32 {
    let viewport = 372. - 12. - 30. - 22. - 12.;
    let center = 2. + 28. * (index.unwrap_or(0) as f32 + 0.5);
    let end = 2. + 28. * count as f32;
    (center - viewport / 2.)
        .max(0.)
        .min((end - viewport).max(0.))
}

#[test]
fn family_scroll_centers_the_current_face_and_clamps_at_both_ends() {
    assert_eq!(family_scroll_offset(None, 0), 0.);
    assert_eq!(family_scroll_offset(Some(7), 8), 0.);
    assert_eq!(family_scroll_offset(Some(0), 30), 0.);
    assert_eq!(family_scroll_offset(Some(12), 30), 204.);
    assert_eq!(family_scroll_offset(Some(29), 30), 546.);
}

fn picker_anchor(y: f32, limit: f32) -> (f32, f32) {
    let top = (y - 186.).clamp(8., limit.max(8.));
    // Stay on the straight section between the rounded corners.
    (top, (y - top).clamp(26., 346.))
}

fn picker_arrow(center: f32, t: crate::theme::ThemeColors) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, window, _| {
            let p = |x, y| bounds.origin + point(px(x), px(y));
            for stroke in [false, true] {
                let mut edge = if stroke {
                    gpui::PathBuilder::stroke(px(1.))
                } else {
                    gpui::PathBuilder::fill()
                };
                edge.move_to(p(0.5, 0.));
                edge.curve_to(p(3., 4.), p(0.5, 1.5));
                edge.line_to(p(9.5, 10.5));
                edge.curve_to(p(9.5, 13.5), p(11., 12.));
                edge.line_to(p(3., 20.));
                edge.curve_to(p(0.5, 24.), p(0.5, 22.5));
                if !stroke {
                    edge.line_to(p(-1., 24.));
                    edge.line_to(p(-1., 0.));
                    edge.close();
                }
                if let Ok(path) = edge.build() {
                    window.paint_path(path, if stroke { t.border } else { t.raised_surface });
                }
            }
        },
    )
    .absolute()
    .right(px(-12.))
    .top(px(center - 13.))
    .w(px(12.))
    .h(px(24.))
}

#[test]
fn font_popover_keeps_its_arrow_on_the_button_when_clamped() {
    for (button, limit, expected) in [
        (182., 190., (8., 174.)),
        (426., 190., (190., 236.)),
        (426., 430., (240., 186.)),
        (12., 190., (8., 26.)),
        (565., 190., (190., 346.)),
    ] {
        assert_eq!(picker_anchor(button, limit), expected);
    }
}

struct Picker {
    line: settings_line::Line,
    fallback: bool,
    query: String,
    mono: bool,
    index: Option<usize>,
    scroll: ScrollHandle,
    y: f32,
    button_width: f32,
}
impl Picker {
    fn list(&self) -> Vec<&'static Family> {
        typography::search(&self.query, self.mono)
    }
    fn reset(&mut self, primary: &str) {
        let list = self.list();
        self.index = if self.query.is_empty() {
            list.iter()
                .position(|v| !self.fallback && v.name == primary)
        } else {
            (!list.is_empty()).then_some(0)
        };
        let offset = family_scroll_offset(self.index, list.len());
        self.scroll.set_offset(point(px(0.), px(-offset)));
    }
    fn move_by(&mut self, direction: isize) {
        let count = self.list().len();
        if count == 0 {
            return;
        }
        let next = self
            .index
            .map_or(0, |i| i.saturating_add_signed(direction).min(count - 1));
        self.index = Some(next);
        self.scroll.scroll_to_item(next);
    }
}
#[derive(Default)]
pub(super) struct State {
    pub(super) startup: settings_line::Line,
    pub(super) startup_focused: bool,
    picker: Option<Picker>,
    pub(super) menu: Option<(Menu, usize, f32)>,
    menu_scroll: ScrollHandle,
    anchors: std::rc::Rc<std::cell::RefCell<HashMap<Menu, gpui::Point<gpui::Pixels>>>>,
    numbers: number::Numbers,
    pub(super) scroll: ScrollHandle,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(super) sections: std::rc::Rc<std::cell::RefCell<HashMap<&'static str, gpui::Pixels>>>,
}
impl State {
    pub(super) fn picker_line(&mut self) -> Option<(&mut settings_line::Line, &mut String, bool)> {
        let picker = self.picker.as_mut()?;
        Some((&mut picker.line, &mut picker.query, false))
    }

    pub(super) fn monospaced_only(&self) -> Option<bool> {
        self.picker.as_ref().map(|picker| picker.mono)
    }

    pub(super) fn select_scope(&mut self, mono: bool, primary: &str) {
        if let Some(picker) = &mut self.picker {
            picker.mono = mono;
            picker.reset(primary);
        }
    }

    pub(super) fn picker_open(&self) -> bool {
        self.picker.is_some()
    }

    pub(super) fn filter_families(&mut self, primary: &str) {
        if let Some(picker) = &mut self.picker {
            picker.reset(primary);
        }
    }
}

#[derive(Clone, Copy, Debug)]
enum FallbackAction {
    Up,
    Down,
    Remove,
}

impl FallbackAction {
    fn enabled(self, index: usize, len: usize) -> bool {
        index < len && match self {
            Self::Up => index > 0,
            Self::Down => index + 1 < len,
            Self::Remove => true,
        }
    }

    fn apply(self, list: &mut Vec<String>, name: &str) -> bool {
        let Some(i) = list.iter().position(|item| item == name) else { return false };
        if !self.enabled(i, list.len()) {
            return false;
        }
        match self {
            Self::Up => list.swap(i - 1, i),
            Self::Down => list.swap(i, i + 1),
            Self::Remove => { list.remove(i); }
        }
        true
    }
}

impl FugueWorkspace {
    fn open_fonts(&mut self, fallback: bool, y: f32, button_width: f32) {
        self.search.blur();
        self.blur_startup();
        self.finish_number();
        let mut picker = Picker {
            line: Default::default(),
            fallback,
            query: String::new(),
            mono: true,
            index: None,
            scroll: ScrollHandle::new(),
            y,
            button_width,
        };
        picker.reset(&self.prefs.font_family);
        self.font_ui.picker = Some(picker);
    }
    fn choose_family(&mut self, f: &Family) {
        let Some(picker) = self.font_ui.picker.take() else {
            return;
        };
        let p = &mut self.prefs;
        if picker.fallback {
            if f.name != p.font_family
                && p.typography.fallbacks.len() < 16
                && !p.typography.fallbacks.contains(&f.name)
            {
                p.typography.fallbacks.push(f.name.clone());
            }
        } else {
            let face = &f.faces[p.typography.best(f)];
            p.font_family = f.name.clone();
            p.typography.choose(face);
            p.typography.normalize(&p.font_family);
        }
        p.save();
    }
    pub(super) fn choose_option(&mut self, menu: Menu, i: usize, window: &Window) {
        let p = &mut self.prefs;
        match menu {
            Menu::OptionKey => p.option_key = OptionKey::ALL[i],
            Menu::Links => p.behavior.links = LINK[i],
            Menu::SelectionForeground => p.terminal_colors.selection_fg = SOURCES[i],
            Menu::SelectionBackground => p.terminal_colors.selection_bg = SOURCES[i],
            Menu::Scrollback => p.scrollback_mib = HISTORY_MIB[i],
            Menu::Padding => p.behavior.edge = EDGES[i],
            Menu::Border => p.behavior.border_color = COLORS[i],
            Menu::Transition => p.behavior.border_transition = TRANSITIONS[i],
            Menu::Inactive => p.behavior.fade = FADES[i],
            Menu::Face => {
                if let Some(f) = typography::family(&p.font_family) {
                    p.typography.choose(&f.faces[i])
                }
            }
            Menu::Synthesis => p.typography.synthesis = Synthesis::ALL[i],
            Menu::Unit => {
                let font = p.typography.font(&p.font_family);
                let sys = window.text_system();
                let advance = sys
                    .advance(sys.resolve_font(&font), px(p.font_size), 'M')
                    .map_or(p.font_size * 0.6, |s| s.width.into());
                p.typography
                    .change_unit(i == 1, advance, window.scale_factor());
            }
            Menu::Cursor => p.cursor_style = CURSORS[i],
            Menu::Shader => p.cursor_effect = Effect::ALL[i],
            Menu::Blink => {
                let ms = if i == 4 { p.blink_ms } else { SPEEDS[i].1 };
                p.configure_blink(ms, i == 4);
                self.blink.restart(std::time::Instant::now());
            }
        }
        self.font_ui.menu = None;
        p.save();
    }
    pub(super) fn blur_startup(&mut self) {
        self.font_ui.startup_focused = false;
        self.font_ui.startup.blur();
    }

    pub(super) fn startup_field(&self, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let command = &self.prefs.startup_command;
        let focused = self.font_ui.startup_focused;
        let error = crate::terminal::launch::parse(command).err();
        let field = div()
            .id("startup-command")
            .flex()
            .flex_1()
            .min_w_0()
            .items_center()
            .h(px(26.))
            .cursor_text()
            .child(self.font_ui.startup.field(
                command,
                self.tr("Default login shell"),
                focused,
                false,
                true,
                13.,
                t,
            ))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, e: &MouseDownEvent, _, cx| {
                    this.search.blur();
                    this.finish_number();
                    this.font_ui.startup_focused = true;
                    this.font_ui.startup.down(&this.prefs.startup_command, e);
                    cx.stop_propagation();
                    cx.notify();
                }),
            )
            .when(focused, |d| {
                d.on_mouse_down_out(cx.listener(|this, _, _, cx| {
                    this.blur_startup();
                    cx.notify();
                }))
            });
        div()
            .flex()
            .flex_col()
            .child(
                div()
                    .h(px(36.))
                    .flex()
                    .items_center()
                    .gap(px(20.))
                    .child(self.tr("Startup command"))
                    .child(field),
            )
            .when_some(error, |d, error| {
                d.child(
                    div()
                        .flex()
                        .items_center()
                        .h(px(34.))
                        .border_t_1()
                        .border_color(t.fg_alpha(0.12))
                        .text_size(px(11.))
                        .text_color(rgb(0xff3b30))
                        .child(self.tr(error)),
                )
            })
    }

    pub(super) fn font_key(
        &mut self,
        key: &gpui::Keystroke,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if !matches!(
            self.settings_page,
            SettingsTab::Terminal | SettingsTab::AdvancedFont | SettingsTab::PaneBehavior
        ) {
            return false;
        }
        // An IME can send a key event immediately before it commits or
        // cancels marked text. Do not submit a stale filter or numeric draft.
        if self.font_ui.picker_open() || self.font_ui.editing_number() || self.font_ui.startup_focused {
            if let Some((line, text, _)) = self.active_settings_line() {
                if line.marked(text).is_some() {
                    if key.key == "escape" {
                        line.blur();
                        cx.notify();
                    }
                    return true;
                }
            }
        }
        if self.font_ui.startup_focused && self.settings_page == SettingsTab::Terminal {
            if matches!(key.key.as_str(), "escape" | "enter" | "tab") {
                self.blur_startup();
                cx.notify();
                return true;
            }
            if let Some(changed) =
                self.font_ui
                    .startup
                    .key(&mut self.prefs.startup_command, key, false, cx)
            {
                if changed {
                    self.prefs.save();
                }
                cx.notify();
                return true;
            }
            return false;
        }
        if let Some((menu, i, y)) = self.font_ui.menu {
            use settings_picker::Action;
            let labels = menu.choices(&self.prefs).into_iter().map(|s| self.tr(s)).collect::<Vec<_>>();
            match self.interface.tracking.key(key, i, &labels, std::time::Instant::now()) {
                Action::Select(row) => {
                    self.font_ui.menu = Some((menu, row, y));
                    self.font_ui.menu_scroll.scroll_to_item(row);
                }
                Action::Accept => self.choose_option(menu, i, window),
                Action::Cancel => self.font_ui.menu = None,
            }
        } else if let Some(picker) = &mut self.font_ui.picker {
            match key.key.as_str() {
                "up" => picker.move_by(-1),
                "down" => picker.move_by(1),
                "escape" => self.font_ui.picker = None,
                "tab" => {
                    let mono = !picker.mono;
                    self.change_font_scope(mono);
                }
                "enter" => {
                    if let Some(f) = picker.list().get(picker.index.unwrap_or(0)) {
                        self.choose_family(f)
                    }
                }
                _ => {
                    let changed =
                        if let Some(changed) = picker.line.key(&mut picker.query, key, false, cx) {
                            changed
                        } else if !key.modifiers.control
                            && !key.modifiers.alt
                            && !key.modifiers.platform
                        {
                            let Some(s) = key.key_char.as_ref() else {
                                return false;
                            };
                            picker.line.commit(&mut picker.query, None, s, false);
                            true
                        } else {
                            return false;
                        };
                    if changed {
                        picker.reset(&self.prefs.font_family);
                    }
                }
            }
        } else {
            return self.number_key(key, cx);
        }
        cx.notify();
        true
    }
    pub(super) fn font_dropdown(&self, menu: Menu, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let active = menu.index(&self.prefs);
        let anchors = self.font_ui.anchors.clone();
        settings_picker::button(t)
            .id(("font-dropdown", menu as usize))
            .relative()
            .child(
                gpui::canvas(
                    |_, _, _| (),
                    move |bounds, _, _, _| {
                        anchors.borrow_mut().insert(menu, bounds.center());
                    },
                )
                .absolute()
                .inset_0(),
            )
            .cursor_pointer()
            .child(div().relative().left(px(1.)).child(self.tr(menu.choices(&self.prefs)[active])))
            .child(div().relative().top(px(1.)).child(settings_picker::indicator(t)))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |this, e: &MouseDownEvent, _, cx| {
                    this.search.blur();
                    let y = this
                        .font_ui
                        .anchors
                        .borrow()
                        .get(&menu)
                        .copied()
                        .unwrap_or(e.position)
                        .y;
                    this.blur_startup();
                    this.finish_number();
                    this.interface.tracking.open(e.position);
                    this.font_ui.menu_scroll = ScrollHandle::default();
                    this.font_ui.menu_scroll.scroll_to_item(active);
                    this.font_ui.menu = Some((menu, active, y.into()));
                    cx.stop_propagation();
                    cx.notify()
                }),
            )
    }
    fn font_button(&self, fallback: bool, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let enabled = !fallback || self.prefs.typography.fallbacks.len() < 16;
        let button = std::rc::Rc::new(std::cell::Cell::new((px(0.), px(0.))));
        let measured = button.clone();
        div()
            .relative()
            .child(
                gpui::canvas(
                    move |rect, _, _| measured.set((rect.center().y, rect.size.width)),
                    |_, _, _, _| {},
                )
                .absolute()
                .inset_0(),
            )
            .id(if fallback {
                "add-fallback"
            } else {
                "choose-font"
            })
            .h(px(24.))
            .px(px(if fallback { 11. } else { 12. }))
            .rounded_full()
            .flex()
            .items_center()
            .bg(t.capsule_fill())
            .when(!enabled, |s| s.opacity(0.5))
            .child(self.tr(if fallback { "Add…" } else { "Choose..." }))
            .when(enabled, |s| {
                s.cursor_pointer()
                    .hover(move |s| s.bg(t.fg_alpha(0.12)))
                    .active(move |s| s.bg(t.fg_alpha(0.19)))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        let (y, width) = button.get();
                        this.open_fonts(fallback, y.into(), width.into());
                        cx.notify()
                    }))
            })
    }

    pub(super) fn font_popover(&self, cx: &Context<Self>) -> Option<gpui::AnyElement> {
        let t = self.theme();
        let dismiss = div().absolute().inset_0().occlude().on_mouse_down(
            MouseButton::Left,
            cx.listener(|this, _, _, cx| {
                this.font_ui.menu = None;
                this.font_ui.picker = None;
                cx.notify()
            }),
        );
        let surface = || {
            div()
                .absolute()
                .rounded(px(14.))
                .bg(t.raised_surface)
                .border_1()
                .border_color(t.border)
                .shadow_lg()
                .text_size(px(13.))
                .p(px(5.))
                .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
        };
        if let Some((menu, selected, y)) = self.font_ui.menu {
            let items = menu.choices(&self.prefs);
            let h = (menu.offset(items.len() - 1) + 40.).min(420.);
            let current = menu.index(&self.prefs);
            let limit = self.settings_split.popover_limit(0., h);
            let top = (y - 20. - menu.offset(current)).clamp(8., limit.y.into());
            return Some(
                dismiss
                    .child(
                        surface()
                            .id("font-values")
                            .track_scroll(&self.font_ui.menu_scroll)
                            .overflow_y_scroll()
                            .right(px(28.))
                            .top(px(top))
                            .w(px(if menu == Menu::OptionKey { 264. } else { 193. }))
                            .h(px(h))
                            .children(items.into_iter().enumerate().map(|(i, text)| {
                                div()
                                    .when(menu.divider_before(i), |row| {
                                        row.child(
                                            div()
                                                .h(px(9.))
                                                .px(px(7.))
                                                .pt(px(4.))
                                                .child(div().h(px(1.)).bg(t.border)),
                                        )
                                    })
                                    .child(
                                        div()
                                            .id(("font-option", i))
                                            .rounded(px(7.))
                                            .flex()
                                            .items_center()
                                            .h(px(28.))
                                            .px(px(9.))
                                            .cursor_pointer()
                                            .when(i == selected, |s| {
                                                s.bg(t.accent_solid).text_color(rgb(0xffffff))
                                            })
                                            .child(div().w(px(18.)).child(if i == current {
                                                "✓"
                                            } else {
                                                ""
                                            }))
                                            .child(self.tr(text))
                                            .map(|d| self.track_option(d, i, cx)),
                                    )
                            })),
                    )
                    .into_any_element(),
            );
        }
        let picker = self.font_ui.picker.as_ref()?;
        let list = picker.list();
        let limit = f32::from(self.settings_split.popover_limit(288., 372.).y);
        let (top, arrow) = picker_anchor(picker.y, limit);
        Some(
            dismiss
                .child(
                    surface()
                        .w(px(288.))
                        .h(px(372.))
                        .top(px(top))
                        // The trailing form inset is 30 pt. Leave room for the arrow.
                        .right(px(42. + picker.button_width))
                        .child(picker_arrow(arrow, t))
                        .flex()
                        .flex_col()
                        .gap(px(6.))
                        .child(
                            div()
                                .h(px(30.))
                                .flex_shrink_0()
                                .px(px(10.))
                                .flex()
                                .gap(px(7.))
                                .items_center()
                                .rounded_full()
                                .bg(t.fg_alpha(0.08))
                                .child(symbol("⌕", t.secondary))
                                .cursor_text()
                                .child(picker.line.field(
                                    &picker.query,
                                    self.tr("Search fonts"),
                                    true,
                                    false,
                                    false,
                                    13.,
                                    t,
                                ))
                                .on_mouse_down(
                                    MouseButton::Left,
                                    cx.listener(|this, e: &MouseDownEvent, _, cx| {
                                        if let Some((line, s, _)) = this.font_ui.picker_line() {
                                            line.down(s, e);
                                            cx.notify();
                                        }
                                    }),
                                )
                                .when(!picker.query.is_empty(), |s| {
                                    s.child(
                                        div()
                                            .id("clear-font")
                                            .size(px(14.))
                                            .rounded_full()
                                            .flex()
                                            .items_center()
                                            .justify_center()
                                            .bg(t.secondary)
                                            .text_color(t.surface)
                                            .text_size(px(12.))
                                            .cursor_pointer()
                                            .child("×")
                                            .on_mouse_down(MouseButton::Left, |_, _, cx| {
                                                cx.stop_propagation()
                                            })
                                            .on_click(cx.listener(|this, _, _, cx| {
                                                if let Some(p) = &mut this.font_ui.picker {
                                                    p.line.focus(&p.query, true);
                                                    p.line.commit(&mut p.query, None, "", false);
                                                    p.reset(&this.prefs.font_family);
                                                }
                                                cx.notify()
                                            })),
                                    )
                                }),
                        )
                        .child(self.font_scope(cx))
                        .child(
                            div()
                                .id("family-list")
                                .flex_1()
                                .min_h_0()
                                .overflow_y_scroll()
                                .track_scroll(&picker.scroll)
                                .pt(px(2.))
                                .children(list.into_iter().enumerate().map(|(i, f)| {
                                    let selected = !picker.fallback && f.name == self.prefs.font_family;
                                    div()
                                        .id(SharedString::from(format!("family-{}", f.name)))
                                        .h(px(28.))
                                        .flex()
                                        .px(px(10.))
                                        .items_center()
                                        .rounded(px(9.))
                                        .cursor_pointer()
                                        .when(picker.index == Some(i), |s| {
                                            s.bg(self.settings_tint(&t)).text_color(rgb(0xffffff))
                                        })
                                        .child(
                                            div()
                                                .flex_1()
                                                .min_w_0()
                                                .truncate()
                                                .child(f.name.clone()),
                                        )
                                        .when(selected, |s| {
                                            s.child(
                                                div()
                                                    .ml(px(10.))
                                                    .font_weight(FontWeight::MEDIUM)
                                                    .text_color(if picker.index == Some(i) {
                                                        hsla(0., 0., 1., 0.5)
                                                    } else {
                                                        t.secondary
                                                    })
                                                    .child("✓"),
                                            )
                                        })
                                        // Match SwiftUI onHover: enter a row to highlight it.
                                        // Movement within that row must not undo an arrow key.
                                        .on_hover(cx.listener(move |this, inside: &bool, _, cx| {
                                            if let Some(p) = &mut this.font_ui.picker {
                                                if *inside && p.index != Some(i) {
                                                    p.index = Some(i);
                                                    cx.notify();
                                                }
                                            }
                                        }))
                                        .active(|s| s.opacity(0.65))
                                        .on_click(cx.listener(move |this, _, _, cx| {
                                            this.choose_family(f);
                                            cx.notify()
                                        }))
                                })),
                        ),
                )
                .into_any_element(),
        )
    }
    fn type_preview(&self, cursor: bool) -> impl IntoElement {
        let p = &self.prefs;
        let t = self.selected_theme().terminal_ink(p.terminal_colors.display_p3);
        let accent = self.settings_tint(&self.theme());
        let fs = p.font_size;
        let font = p.typography.font(&p.font_family);
        let styles = p.typography.styles(&p.font_family);
        let lh = p.terminal_cell(self.settings_split.scale).height;
        let style = p.cursor_style;
        let config = p.typography.clone();
        let h = if cursor { fs * 1.25 } else { 3. * lh };
        div()
            .rounded(px(9.))
            .bg(t.background)
            .h(px(h + if cursor { 19. } else { 16. }))
            .border_1()
            .border_color(t.fg_alpha(0.10))
            .overflow_hidden()
            .px(px(11.))
            .py(px(if cursor { 8. } else { 7. }))
            .flex_shrink_0()
            .child(
                gpui::canvas(
                    |_, _, _| (),
                    move |bounds, _, window, cx| {
                        let sys = window.text_system();
                        let make = |len, font| gpui::TextRun {
                            len,
                            font,
                            color: t.foreground,
                            background_color: None,
                            underline: None,
                            strikethrough: None,
                        };
                        let glyph =
                            sys.shape_line("M".into(), px(fs), &[make(1, font.clone())], None);
                        let advance = if cursor {
                            glyph.width
                        } else {
                            px(config.width(glyph.width.into(), window.scale_factor()))
                        };
                        let bold = typography::styled_font(&font, styles.0, false);
                        let italic = typography::styled_font(&font, false, styles.1);
                        let lines: &[&'static str] = if cursor {
                            &["~/fugue $ "]
                        } else {
                            &[
                                "~/fugue    main $ swift build && swift test",
                                "main.swift:4: warning: 'run() -> Bool' is deprecated",
                                "Build complete! (1.24 sec)",
                            ]
                        };
                        for (i, &line) in lines.iter().enumerate() {
                            let at = point(bounds.origin.x, bounds.origin.y + px(lh * i as f32));
                            let cells = (f32::from(bounds.size.width) / f32::from(advance)).floor()
                                as usize;
                            let text = if cursor {
                                SharedString::from(line)
                            } else {
                                preview_text(line, cells)
                            };
                            // Separate same-color faces as in the live grid. The
                            // ellipsis counts as one cell even though it is UTF-8.
                            let mut draw = |sample: SharedString, face: &gpui::Font, col: usize| {
                                if sample.is_empty() {
                                    return;
                                }
                                let run = make(sample.len(), face.clone());
                                let shape =
                                    window
                                        .text_system()
                                        .shape_line(sample, px(fs), &[run], None);
                                let shape = typography::grid_line(
                                    shape,
                                    advance,
                                    window.scale_factor(),
                                    config.smoothing,
                                );
                                let origin = point(at.x + advance * col as f32, at.y);
                                let _ = shape.paint(
                                    origin,
                                    px(if cursor { h } else { lh }),
                                    window,
                                    cx,
                                );
                            };
                            if i == 2 {
                                let split = "Build complete! ".len();
                                if let Some((byte, _)) = text.char_indices().nth(split) {
                                    draw(text[..byte].to_owned().into(), &bold, 0);
                                    draw(text[byte..].to_owned().into(), &italic, split);
                                } else {
                                    draw(text, &bold, 0);
                                }
                            } else {
                                draw(text, &font, 0);
                            }
                            if i == 0 && !cursor && cells >= 12 {
                                let center = point(at.x + advance * 9., at.y + px(lh / 2.));
                                let p = |x: f32, y: f32| {
                                    center + point(px(x * fs / 12.), px(y * fs / 12.))
                                };
                                let mut branch = gpui::PathBuilder::stroke(px(fs / 11.));
                                for k in [-1., 1.] {
                                    branch.move_to(p(0., 5.));
                                    branch.line_to(p(0., 0.));
                                    branch.line_to(p(k * 4.5, -4.5));
                                    branch.line_to(p(k * 1.5, -4.5));
                                    branch.move_to(p(k * 4.5, -4.5));
                                    branch.line_to(p(k * 4.5, -1.5));
                                }
                                if let Ok(path) = branch.build() {
                                    window.paint_path(path, t.foreground);
                                }
                            }
                            if cursor {
                                let w = if style == CursorStyle::Bar {
                                    px(2.)
                                } else {
                                    advance
                                };
                                let height = if style == CursorStyle::Underline {
                                    px(2.)
                                } else {
                                    px(h)
                                };
                                window.paint_quad(gpui::fill(
                                    gpui::Bounds::new(
                                        point(
                                            at.x + advance * line.len() as f32,
                                            at.y + px(h) - height,
                                        ),
                                        gpui::size(w, height),
                                    ),
                                    accent,
                                ));
                            }
                        }
                    },
                )
                .size_full(),
            )
    }
    pub(super) fn terminal_typography(&self, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let font = self.prefs.typography.font(&self.prefs.font_family);
        let row = |key| {
            div()
                .h(px(38.5))
                .flex()
                .items_center()
                .justify_between()
                .relative()
                .pt(px(1.))
                .child(interface_ui::form_rule(t, false, if key == "Advanced" { -0.5 } else { 0. }))
                .child(self.settings_row_title(key))
        };
        div()
            .when(!self.prefs.language.is_chinese(), |d| {
                d.font_family("Segoe UI Variable Small")
            })
            .child(self.type_preview(false))
            .child(
                div()
                    .h(px(40.))
                    .pt(px(7.))
                    .flex()
                    .items_center()
                    .gap(px(12.))
                    .child(self.settings_row_title("Terminal font").flex_1())
                    .child(
                        div()
                            .max_w(px(202.))
                            .truncate()
                            .font(font)
                            .child(self.prefs.font_family.clone()),
                    )
                    .child(self.font_button(false, cx)),
            )
            .child(
                row("Font size").h(px(43.)).pb(px(1.)).child(
                    div()
                        .flex()
                        .gap(px(6.))
                        .items_center()
                        .child(self.stepper(Field::Size, cx))
                        .child(div().text_color(t.tertiary).child("pt")),
                ),
            )
            .child(
                row("Style")
                    .pb(px(1.))
                    .child(self.font_dropdown(Menu::Face, cx)),
            )
            .child(
                row("Advanced")
                    .h(px(39.5))
                    .id("advanced-font")
                    .cursor_pointer()
                    .hover(move |s| s.bg(t.hover_fill()))
                    .tooltip({
                        let help = self.tr("Opens Advanced Font Settings");
                        move |_, cx| update_notice::detail(help, t, cx)
                    })
                    .child(
                        crate::chrome::toolbar::sized_glyph(
                            "settings-disclosure", t.fg_alpha(0.25), true, 12.,
                        ),
                    )
                    .on_click(cx.listener(|this, _, _, cx| {
                        this.open_settings_page(SettingsTab::AdvancedFont);
                        cx.notify()
                    })),
            )
    }
    fn font_row_labels(&self, title: &'static str, detail: &'static str) -> gpui::Div {
        let t = self.theme();
        let chinese = self.prefs.language.is_chinese();
        div().flex().flex_col().flex_1().min_w_0().gap(px(4.))
            .child(self.settings_row_title(title).line_height(px(16.)))
            .child(div().line_height(px(12.)).text_size(px(if chinese { 10. } else { 10.45 }))
                .when(!chinese, |d| d.font_family("Segoe UI Variable Small"))
                .text_color(if chinese && !t.dark { t.tertiary.opacity(0.72) } else { t.tertiary })
                .child(self.tr(detail)))
    }

    fn cursor_toggle(
        &self,
        key: &'static str,
        title: &'static str,
        detail: &'static str,
        on: bool,
        toggle: fn(&mut FuguePreferences),
        cx: &Context<Self>,
    ) -> gpui::Div {
        let t = self.theme();
        let tip = self.tr(detail);
        div().min_h(px(46.)).py(px(6.)).gap(px(8.))
            .flex().items_center().border_t_1().border_color(t.fg_alpha(0.12))
            .child(self.font_row_labels(title, detail))
            .child(self.settings_switch(key, on, true, cx.listener(move |this, _, _, cx| {
                toggle(&mut this.prefs);
                this.prefs.save();
                cx.notify();
            })).tooltip(move |_, cx| update_notice::detail(tip, t, cx)))
    }

    pub(super) fn cursor_settings(&self, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let row = |key| {
            div()
                .h(px(39.))
                .flex()
                .items_center()
                .justify_between()
                .border_t_1()
                .border_color(t.fg_alpha(0.14))
                .child(self.settings_row_title(key))
        };
        div()
            .pt(px(10.))
            .child(self.type_preview(true))
            .child(
                row("Cursor style")
                    .border_t_0()
                    .child(self.font_dropdown(Menu::Cursor, cx)),
            )
            .child(row("Blink speed").child(self.font_dropdown(Menu::Blink, cx)))
            .when(Menu::Blink.index(&self.prefs) == 4, |s| {
                s.child(
                    row("Blink interval").child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(6.))
                            .child(self.stepper(Field::Blink, cx))
                            .child(div().text_color(t.tertiary).child("ms")),
                    ),
                )
            })
            .child(self.cursor_toggle(
                "force-cursor", "Force style", "Ignore application requests to change cursor shape.",
                self.prefs.force_cursor, |p| p.force_cursor = !p.force_cursor, cx,
            ))
            .child(self.cursor_toggle(
                "cursor-shaders", "Cursor shaders", "Draw a trail shader behind terminal cursors.",
                self.prefs.cursor_shaders, |p| p.cursor_shaders = !p.cursor_shaders, cx,
            ))
            .when(self.prefs.cursor_shaders, |s| {
                s.child(row("Cursor shader").child(self.font_dropdown(Menu::Shader, cx)))
            })
    }

    fn reset_spacing_button(&self, cx: &Context<Self>) -> impl IntoElement {
        let theme = self.theme();
        let tip = self.tr("Reset character spacing");
        let enabled = self.prefs.typography.spacing != 0.;
        div().id("reset-spacing").size(px(22.)).flex_shrink_0()
            .flex().items_center().justify_center().rounded(px(5.))
            .tooltip(move |_, cx| update_notice::detail(tip, theme, cx))
            .child(gpui::canvas(
                |_, _, _| (),
                move |bounds, _, window, _| {
                    let at = |x, y| bounds.center() + point(px(x), px(y));
                    let mut path = gpui::PathBuilder::stroke(px(1.35));
                    path.move_to(at(-4.6, -5.6));
                    path.line_to(at(-4.6, -1.7));
                    path.line_to(at(-0.7, -1.7));
                    for i in 0..=32 {
                        let a = -2.76 + 5.38 * i as f32 / 32.;
                        let p = at(4.8 * a.cos(), 4.8 * a.sin());
                        if i == 0 { path.move_to(p); } else { path.line_to(p); }
                    }
                    if let Ok(path) = path.build() {
                        window.paint_path(path, theme.foreground);
                    }
                },
            ).size(px(14.)))
            .when(!enabled, |d| d.opacity(0.34))
            .when(enabled, |d| d.cursor_pointer()
                .hover(move |d| d.bg(theme.hover_fill()))
                .active(|d| d.opacity(0.6))
                .on_click(cx.listener(|this, _, _, cx| {
                    this.finish_number();
                    this.prefs.typography.spacing = 0.;
                    this.prefs.save();
                    cx.notify();
                })))
    }

    fn fallback_control(
        &self,
        name: &str,
        index: usize,
        action: FallbackAction,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        use FallbackAction::*;
        let t = self.theme();
        let enabled = action.enabled(index, self.prefs.typography.fallbacks.len());
        let tip = self.tr(match action {
            Up => "Move fallback %@ up",
            Down => "Move fallback %@ down",
            Remove => "Remove fallback %@",
        }).replace("%@", name);
        let family = name.to_owned();
        div().id(SharedString::from(format!("fallback-{action:?}-{name}")))
            .size(px(23.)).flex_shrink_0().flex().items_center().justify_center().rounded(px(5.))
            .map(|d| match action {
                Up => d.child(chevron("up", 7.)),
                Down => d.child(chevron("down", 7.)),
                Remove => d.child("−"),
            })
            .tooltip(move |_, cx| update_notice::detail(tip.clone(), t, cx))
            .when(!enabled, |d| d.opacity(0.35))
            .when(enabled, |d| d.cursor_pointer()
                .hover(move |s| s.bg(t.hover_fill()))
                .active(|s| s.opacity(0.6))
                .on_click(cx.listener(move |this, _, _, cx| {
                    if action.apply(&mut this.prefs.typography.fallbacks, &family) {
                        this.prefs.save();
                        cx.notify();
                    }
                })))
    }

    pub(super) fn advanced_font(&self, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let config = &self.prefs.typography;
        let row = |label| {
            div()
                .flex()
                .items_center()
                .justify_between()
                .border_t_1()
                .border_color(t.fg_alpha(0.12))
                .h(px(40.))
                .child(self.settings_row_title(label))
        };
        let card = || {
            div()
                .rounded(px(12.))
                .bg(t.settings_group_fill())
                .px(px(10.))
                .mb(px(8.))
        };
        div().pt(px(12.)).text_size(px(13.)).line_height(px(17.))
            .child(card().pt(px(10.)).child(self.type_preview(false))
                .child(row("Character spacing").border_t_0().child(div().flex().items_center().gap(px(6.))
                    .child(self.reset_spacing_button(cx))
                    .child(self.stepper(Field::Spacing,cx)).child(self.font_dropdown(Menu::Unit,cx))))
                .child(row("Line height").child(div().flex().items_center().gap(px(6.)).child(self.stepper(Field::Line,cx)).child(div().text_color(t.tertiary).child("%"))))
                .child(row("Ligatures").child(self.settings_switch("ligatures",config.ligatures,true, cx.listener(|this,_,_,cx|{
                    this.prefs.typography.ligatures=!this.prefs.typography.ligatures;this.prefs.save();cx.notify()
                }))))
                .child(row("Bold and italic").child(self.font_dropdown(Menu::Synthesis,cx))))
            .child(div().px(px(10.)).mb(px(28.)).text_size(px(10.)).text_color(t.secondary).child(self.tr(config.synthesis.detail())))
            .child(card().child(row("Font smoothing").border_t_0()
                .child(self.settings_switch("font-smoothing",config.smoothing,true, cx.listener(|this,_,_,cx|{
                    this.prefs.typography.smoothing=!this.prefs.typography.smoothing;this.prefs.save();cx.notify()
                }))))
                .child(div().flex().items_center().justify_between().h(px(46.)).border_t_1().border_color(t.fg_alpha(0.12))
                    .child(self.font_row_labels("Fallback fonts", "Used in order for characters the terminal font doesn't have."))
                    .child(self.font_button(true,cx)))
                .children(config.fallbacks.iter().enumerate().map(|(i,name)|{
                    div().flex().items_center().h(px(40.)).border_t_1().border_color(t.fg_alpha(0.13)).gap(px(6.))
                        .child(div().flex_1().truncate().child(name.clone()))
                        .children([FallbackAction::Up, FallbackAction::Down, FallbackAction::Remove]
                            .into_iter().map(|action| self.fallback_control(name, i, action, cx)))
                })))
    }
}
#[cfg(all(target_os = "windows", feature = "visual-tests"))]
impl FugueWorkspace {
    pub(super) fn place_terminal_section(&self, section: &str, y: f32) {
        let scroll = &self.font_ui.scroll;
        let top = self.font_ui.sections.borrow()[section];
        scroll.set_offset(point(px(0.), scroll.offset().y + px(y) - top));
    }

    pub(super) fn fixture_dropdown(&self, menu: Menu) -> gpui::Point<gpui::Pixels> {
        self.font_ui.anchors.borrow()[&menu]
    }

    pub(super) fn fixture_fonts(&mut self, state: &str) {
        let s = &mut self.font_ui;
        match state {
            "settings-border-choices" => {
                s.menu = Some((Menu::Border, Menu::Border.index(&self.prefs), 289.))
            }
            "settings-border-transition" => {
                s.menu = Some((Menu::Transition, Menu::Transition.index(&self.prefs), 370.))
            }
            "settings-border-padding" => s.numbers.begin(Field::Horizontal, "10".into()),
            "settings-terminal-fonts" => self.open_fonts(false, 182., 78.),
            "settings-terminal-filter" => {
                assert_eq!(s.picker.as_ref().unwrap().list()[0].name, "Consolas")
            }
            "settings-terminal-empty" => assert!(s.picker.as_ref().unwrap().list().is_empty()),
            "settings-terminal-style" => {
                assert_eq!(FuguePreferences::load().font_family, "Consolas");
                s.menu = Some((Menu::Face, Menu::Face.index(&self.prefs), 261.));
            }
            "settings-terminal-size" => {
                assert_ne!(Menu::Face.index(&self.prefs), 0);
                s.numbers
                    .begin(Field::Size, Field::Size.formatted(&self.prefs));
            }
            "settings-terminal-14" => {
                assert_eq!(FuguePreferences::load().font_size, 14.);
                let f = typography::family(&self.prefs.font_family).unwrap();
                self.prefs.typography.choose(
                    f.faces
                        .iter()
                        .find(|f| f.weight == 400 && !f.italic)
                        .unwrap(),
                );
                self.prefs.save();
            }
            "settings-terminal-advanced" => {
                s.numbers.begin(Field::Spacing, "0".into());
            }
            "settings-terminal-leading" => {
                assert_eq!(self.prefs.typography.spacing, 2.);
                s.numbers.begin(Field::Line, "0".into());
            }
            "settings-terminal-fallback" => {
                assert_eq!(self.prefs.typography.line_adjustment, 25.);
                self.open_fonts(true, 426., 60.);
            }
            "settings-terminal-added" => {
                assert_eq!(FuguePreferences::load().typography.fallbacks, ["Segoe UI"]);
            }
            "settings-terminal-cursor" => {
                // Standalone settings captures start with blinking off. The
                // keyboard sequence below tests Normal -> Fast -> Custom.
                self.set_blink(SPEEDS[2].1);
                self.font_ui.scroll.set_offset(point(px(0.), px(-440.)));
            }
            "settings-terminal-blink" => {
                assert_eq!(self.prefs.cursor_style, CursorStyle::Bar);
                assert_eq!(Menu::Blink.index(&self.prefs), 2);
            }
            "settings-terminal-custom" => {
                assert!(self.prefs.custom_blink && self.prefs.blink_ms > 0);
                s.numbers
                    .begin(Field::Blink, Field::Blink.formatted(&self.prefs));
            }
            "settings-terminal-effects" => {
                assert_eq!(FuguePreferences::load().blink_ms, 340);
                self.prefs.cursor_shaders = true;
            }
            "settings-shortcuts" if !self.prefs.typography.fallbacks.is_empty() => {
                assert_eq!(FuguePreferences::load().cursor_effect, Effect::Blaze);
                self.prefs.cursor_effect = Effect::default();
                self.prefs.cursor_shaders = false;
                self.prefs.typography = Default::default();
                self.prefs.font_family = typography::default_family();
                self.prefs.font_size = 12.;
                self.prefs.cursor_style = CursorStyle::Block;
                self.set_blink(0);
                eprintln!("Installed font search, style, number editing, live grid metrics, fallbacks and cursor controls passed");
            }
            _ => {}
        }
    }
}
#[test]
fn fallback_buttons_follow_family_after_reordering() {
    use FallbackAction::*;
    let mut list = vec!["Segoe UI".to_owned(), "Arial".to_owned()];
    assert!(!Up.apply(&mut list, "Segoe UI"));
    assert!(!Down.apply(&mut list, "Arial"));
    assert!(Down.apply(&mut list, "Segoe UI"));
    assert_eq!(list, ["Arial", "Segoe UI"]);
    assert!(Up.apply(&mut list, "Segoe UI"));
    assert_eq!(list, ["Segoe UI", "Arial"]);
    assert!(Remove.apply(&mut list, "Arial"));
    assert!(!Remove.apply(&mut list, "Arial"));
    assert!(!Down.apply(&mut list, "Segoe UI"));
    assert_eq!(list, ["Segoe UI"]);
}

#[test]
fn stepper_units_blink_and_clamping() {
    let mut prefs = FuguePreferences::default();
    Field::Size.apply(&mut prefs, 7.8);
    assert_eq!(prefs.font_size, 8.);
    Field::Size.apply(&mut prefs, 99.);
    assert_eq!(prefs.font_size, 64.);
    Field::Line.apply(&mut prefs, -53.);
    assert_eq!(prefs.typography.line_adjustment, -50.);
    Field::Spacing.apply(&mut prefs, 0.756);
    assert_eq!(Field::Spacing.formatted(&prefs), "0.76");
    Field::Spacing.apply(&mut prefs, f32::NAN);
    assert_eq!(Field::Spacing.formatted(&prefs), "0.76");
    Field::Blink.apply(&mut prefs, 750.);
    assert_eq!(Menu::Blink.index(&prefs), 4);
    prefs.custom_blink = false;
    assert_eq!(Menu::Blink.index(&prefs), 1);
    Field::Blink.apply(&mut prefs, 70000.);
    assert_eq!(prefs.blink_ms, 60000);
}

#[test]
fn custom_interval_survives_off_and_reloading_the_settings() {
    let mut p = FuguePreferences::default();
    Field::Blink.apply(&mut p, 340.);
    p.configure_blink(0, false);
    p.configure_blink(0, false);
    assert_eq!(Menu::Blink.index(&p), 0);
    assert_eq!(p.blink_ms, 0);
    let mut p: FuguePreferences = serde_json::from_value(serde_json::to_value(p).unwrap()).unwrap();
    p.configure_blink(p.blink_ms, true);
    assert_eq!(Menu::Blink.index(&p), 4);
    assert_eq!(p.blink_ms, 340);
    p.configure_blink(750, false);
    p.configure_blink(0, false);
    p.configure_blink(p.blink_ms, true);
    assert_eq!(p.blink_ms, 750);
    let mut legacy: FuguePreferences = serde_json::from_str(r#"{"blink_ms":0}"#).unwrap();
    legacy.configure_blink(legacy.blink_ms, true);
    assert_eq!(legacy.blink_ms, 500);
}

#[test]
fn blink_menu_separates_presets_without_adding_keyboard_stops() {
    let prefs = FuguePreferences::default();
    assert_eq!(
        Menu::Blink.choices(&prefs),
        ["Off", "Slow", "Normal", "Fast", "Custom"]
    );
    assert_eq!(
        (0..5).map(|i| Menu::Blink.offset(i)).collect::<Vec<_>>(),
        [0., 37., 65., 93., 130.]
    );
    assert_eq!(Menu::Cursor.offset(2), 56.);
    assert_eq!(
        (0..5).map(|i| Menu::Synthesis.offset(i)).collect::<Vec<_>>(),
        [0., 28., 65., 93., 121.]
    );
}

#[test]
fn typography_preview_keeps_whole_cells() {
    assert_eq!(preview_text("Build", 0).as_ref(), "");
    assert_eq!(preview_text("Build", 1).as_ref(), "…");
    assert_eq!(preview_text("Build", 4).as_ref(), "Bui…");
    assert_eq!(preview_text("Build", 5).as_ref(), "Build");
}
