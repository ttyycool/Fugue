use super::*;
mod tick_slider;
mod segments;
use tick_slider::Field;
use crate::app_icon::{Choice, Visibility};
use crate::config::{ShellIcon, SidebarSwipe, TabIconColor, UpdateAutomation};
use crate::theme::{hex, ThemeColors};

// TerminalTheme in Appearance.swift resolves the window, tab and pane
// roles separately. Keep the selected terminal palette and accent intact.
fn appearance_colors(mut t: ThemeColors, p: &FuguePreferences) -> ThemeColors {
    if !p.glass && p.tint_with_theme {
        return t;
    }
    let color = |light, dark| -> gpui::Hsla { rgb(if t.dark { dark } else { light }).into() };
    t.window_surface = color(0xececee, 0x242426);
    t.chrome = t.window_surface;
    t.selected_tab_surface = color(0xfafafa, 0x3a3a3c);
    t.horizontal_tab_track = color(0xe5e5e7, 0x303032);
    t.horizontal_tab_divider = color(0xd4d4d6, 0x48484a);
    t.horizontal_tab_stroke_inner = t.horizontal_tab_divider;
    t.horizontal_tab_stroke_outer = t.horizontal_tab_divider;
    if !p.tint_with_theme {
        t.foreground = color(0x282828, 0xf2f2f2);
        t.secondary = color(0x777779, 0xa3a3a5);
        t.tertiary = color(0x969698, 0x777779);
    }
    if p.glass {
        let pane = color(
            if p.tint_with_theme { 0xf8f8fa } else { 0xfbfbfb },
            if p.pane_glass { 0x1b1b1d } else { 0x303033 },
        );
        t.background = pane;
        t.inactive_surface = pane;
        t.compact_inactive_surface = pane;
        t.compact_inactive_header_surface = pane;
        t.floating_inactive_surface = pane;
        t.border = color(0xdedee1, 0x424244);
        // Preserve the GPUI backdrop contribution on the Windows surface.
        t.window_surface.a = 0.68;
        t.surface.a = 0.55;
        t.selected_tab_surface.a = 0.82;
    }
    t
}

// ProgramIconStackGeometry reserves the entire stack before measuring the caption.
#[derive(Clone, Copy)]
pub(super) struct BadgeSlot {
    pub(super) count: usize,
    pub(super) prominent: bool,
    pub(super) width: f32,
    pub(super) spacing: f32,
}
impl BadgeSlot {
    pub(super) fn new(count: usize, prominent: bool) -> Self {
        let count = count.min(5);
        let width = if prominent {
            [0., 24., 28., 35., 41., 47.]
        } else {
            [0., 20., 24., 29., 35., 41.]
        }[count];
        let spacing = match (count, prominent) {
            (0, _) => 0.,
            (_, false) => 7.,
            (1 | 2, true) => 8.,
            _ => 4.,
        };
        Self {
            count,
            prominent,
            width,
            spacing,
        }
    }
    pub(super) fn layer(self, index: usize) -> (f32, f32, i32) {
        if index == 0 {
            return (0., 1., if self.count > 1 { -5 } else { 0 });
        }
        if self.count == 2 {
            return (if self.prominent { 6. } else { 5.5 }, 0.85, 0);
        }
        if index == 1 {
            return (if self.prominent { 6.5 } else { 6. }, 0.9, 0);
        }
        (
            (if self.prominent { 12.5 } else { 11. }) + (index - 2) as f32 * 6.,
            0.85,
            0,
        )
    }
}
#[test]
fn icon_stack_reserves_caption_width() {
    for large in [false, true] {
        let empty = BadgeSlot::new(0, large);
        assert_eq!(empty.width + empty.spacing, 0.);
        for n in 1..=5 {
            let slot = BadgeSlot::new(n, large);
            let (offset, scale, _) = slot.layer(n - 1);
            let half = if large { 11. } else { 9. };
            assert!(half + 1. + offset + half * scale <= slot.width);
            assert_eq!(slot.layer(0).2, if n == 1 { 0 } else { -5 });
        }
    }
}

/// Keep the edge samples on both sides of a half-point boundary. D3D
/// excludes the bottom/right pixel center and GPUI skips straight-edge
/// coverage for borderless fills. A transparent rim enables the edge shader.
pub(super) fn control_edges(bounds: gpui::Bounds<Pixels>) -> gpui::Bounds<Pixels> {
    bounds.dilate(px(1. / 128.))
}

pub(super) fn track_fill(bounds: gpui::Bounds<Pixels>, radius: f32, fill:Hsla) -> gpui::PaintQuad {
    gpui::quad(
        control_edges(bounds),
        px(radius),
        fill,
        px(0.5),
        gpui::transparent_black(),
        Default::default(),
    )
}

// Form rows are 38.5 or 45.5 points tall. Taffy rounds layout edges to
// whole points. Recover the half-point phase before rasterizing a 1 pt rule.
fn coverage(top: f32, scale: f32, pixel: i32) -> f32 {
    let start = top * scale;
    let y = pixel as f32;
    ((start + scale).min(y + 1.) - start.max(y)).clamp(0., 1.)
}

pub(super) fn form_rule(t: ThemeColors, bottom: bool, phase: f32) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, window, _| {
            let scale = window.scale_factor();
            let top = f32::from(b.top()) + phase;
            let first = (top * scale).floor() as i32;
            let end = ((top + 1.) * scale).ceil() as i32;
            let mut strip = b;
            strip.size.height = px(1. / scale);
            for y in first..end {
                strip.origin.y = px(y as f32 / scale);
                window.paint_quad(gpui::fill(strip, t.fg_alpha(0.18 * coverage(top, scale, y))));
            }
        },
    )
    .absolute()
    .left_0()
    .right_0()
    .h(px(1.))
    .when(bottom, |d| d.bottom_0())
    .when(!bottom, |d| d.top_0())
}

#[cfg(test)]
#[test]
fn control_paint_includes_both_edge_samples_without_moving_the_center() {
    for (width, height) in [(36., 16.), (21., 13.), (9.5, 18.)] {
        let hit = gpui::Bounds::new(gpui::point(px(674.), px(227.5)), gpui::size(px(width), px(height)));
        let paint = control_edges(hit);
        assert_eq!(hit.center(), paint.center());
        for (outer, inner) in [
            (hit.top(), paint.top()), (hit.left(), paint.left()),
            (paint.bottom(), hit.bottom()), (paint.right(), hit.right()),
        ] {
            let distance: f32 = (outer - inner).into();
            assert!(distance > 0. && distance * 3. < 0.03);
        }
    }
}

#[cfg(test)]
#[test]
fn form_rules_preserve_one_point_across_fractional_dpi_and_scroll_offsets() {
    for scale in [1_f32, 1.25, 1.5, 1.75, 2., 3.] {
        for top in [-2.5, 0., 0.25, 0.5, 13.125, 215.5, 356.5, 472.] {
            let first = (top * scale).floor() as i32;
            let total: f32 = (first - 1..first + 5).map(|i| coverage(top, scale, i)).sum();
            assert!((total-scale).abs() < 0.0001);
        }
    }
    assert_eq!(coverage(215.5, 1., 215), 0.5);
    assert_eq!(coverage(215.5, 1., 216), 0.5);
    assert_eq!(coverage(215.5, 2., 431), 1.);
    assert_eq!(coverage(215.5, 2., 432), 1.);
}

#[derive(Clone, Copy, PartialEq)]
enum Segment {
    Tab,
    Pane,
    Motion,
    FontScope,
}

#[derive(Clone, Copy)]
struct Slide {
    kind: Segment,
    from: (f32, f32),
    started: std::time::Instant,
    progress: f32,
}
impl Slide {
    fn frame(&self, dest: (f32, f32)) -> (f32, f32) {
        let p = self.progress;
        (
            self.from.0 + (dest.0 - self.from.0) * p,
            self.from.1 + (dest.1 - self.from.1) * p,
        )
    }
}
#[derive(Default)]
pub(super) struct State {
    pub glass: bool,
    slide: Option<Slide>,
    pressed: Option<(Segment, usize)>,
    drag: Option<tick_slider::Drag>,
    active: bool,
    pub menu: Option<(Picker, usize, f32)>,
    pub(super) tracking: settings_picker::Tracking,
}
impl State {
    pub(super) fn animate(&mut self, win: &Window, motion: Motion, page: SettingsTab, font_picker: bool) {
        self.active = win.is_window_active();
        if !self.active || self.menu.is_some_and(|(kind, _, _)| match kind {
            Picker::SendShortcut(_) => page != SettingsTab::AgentsGeneral,
            Picker::Sound(status) => page != SettingsTab::Activity(status),
            _ => page != SettingsTab::Interface,
        }) {
            self.menu = None;
        }
        let visible = |kind| match kind {
            Segment::FontScope => font_picker,
            _ => page == SettingsTab::Interface,
        };
        if !self.active || page != SettingsTab::Interface {
            self.drag = None;
        }
        if !self.active || self.pressed.is_some_and(|(kind, _)| !visible(kind)) {
            self.pressed = None;
        }
        let Some(slide) = &mut self.slide else {
            return;
        };
        let t = slide.started.elapsed().as_secs_f32() / 0.16;
        if !visible(slide.kind)
            || motion == Motion::Off
            || crate::config::reduce_motion()
            || t >= 1.
        {
            self.slide = None;
        } else {
            slide.progress = t * t * (3. - 2. * t);
            win.request_animation_frame();
        }
    }
}

pub(super) fn set_material(window: &Window, current: &mut bool, glass: bool) {
    if *current != glass {
        *current = glass;
        window.set_background_appearance(if glass {
            gpui::WindowBackgroundAppearance::Blurred
        } else {
            gpui::WindowBackgroundAppearance::Opaque
        });
    }
}
const COLORS: [TabIconColor; 4] = [
    TabIconColor::Always,
    TabIconColor::ActivePanes,
    TabIconColor::ActiveTabs,
    TabIconColor::Never,
];
const ICONS: [ShellIcon; 3] = [ShellIcon::Standard, ShellIcon::Theme, ShellIcon::Accent];
const LANGUAGES: [Language; 3] = [
    Language::System,
    Language::English,
    Language::SimplifiedChinese,
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Picker {
    SendShortcut(SendShortcut),
    Sound(Status),
    IconVisibility,
    IconColor,
    Shell,
    Swipe,
    Language,
    Updates,
}

fn update_detail(mode: UpdateAutomation) -> &'static str {
    match mode {
        UpdateAutomation::Notify => "Check automatically and ask before downloading updates.",
        UpdateAutomation::Download => "Download updates automatically on unmetered networks and ask before restarting.",
        UpdateAutomation::Install => "Download updates automatically and relaunch to install when Fugue is idle.",
    }
}

impl Picker {
    fn labels(self) -> &'static [&'static str] {
        match self {
            Self::SendShortcut(_) => &SendShortcut::LABELS,
            Self::Sound(_) => &Tone::LABELS,
            Self::Updates => &UpdateAutomation::LABELS,
            Self::Shell => &["Default", "Use theme", "Use theme accent"],
            Self::IconColor => &["Always", "For active panes", "For active tabs", "Never"],
            Self::Swipe => &SidebarSwipe::LABELS,
            Self::IconVisibility => &Visibility::LABELS,
            Self::Language => &["System", "English", "简体中文"],
        }
    }
    fn divider(self) -> Option<usize> {
        match self {
            Self::Swipe => Some(2),
            Self::Language => Some(1),
            _ => None,
        }
    }
    fn active(self, p: &FuguePreferences) -> usize {
        match self {
            Self::SendShortcut(mode) => Some(mode as usize),
            Self::Sound(status) => Some(p.notifications.policy(status).tone as usize),
            Self::Shell => ICONS.iter().position(|v| *v == p.shell_icon),
            Self::IconColor => COLORS.iter().position(|v| *v == p.tab_icon_color),
            Self::Swipe => SidebarSwipe::ALL.iter().position(|v| *v == p.sidebar_swipe),
            Self::IconVisibility => Visibility::ALL
                .iter()
                .position(|v| *v == p.app_icon_visibility),
            Self::Updates => UpdateAutomation::ALL.iter().position(|v| *v == p.update_automation),
            Self::Language => LANGUAGES.iter().position(|v| *v == p.language),
        }
        .unwrap_or_default()
    }
    fn apply(self, p: &mut FuguePreferences, index: usize) {
        if index >= self.labels().len() {
            return;
        }
        match self {
            Self::SendShortcut(_) => return, // Stored by Agents, never in Terminal preferences.
            Self::Sound(status) => {
                let policy = &mut p.notifications.policies[status as usize];
                if policy.sound_picker_visible() {
                    policy.tone = Tone::ALL[index];
                }
            }
            Self::Shell => p.shell_icon = ICONS[index],
            Self::IconColor => p.tab_icon_color = COLORS[index],
            Self::Swipe if p.trackpad_gestures => p.sidebar_swipe = SidebarSwipe::ALL[index],
            Self::Swipe => {}
            Self::IconVisibility => p.app_icon_visibility = Visibility::ALL[index],
            Self::Updates => p.update_automation = UpdateAutomation::ALL[index],
            Self::Language => p.language = LANGUAGES[index],
        }
    }
}

fn mini(t: ThemeColors) -> String {
    let mix = |amount| hex(t.background.blend(t.foreground.opacity(amount)));
    let active = if t.dark { mix(0.04) } else { hex(t.background) };
    let inactive = if t.dark {
        mix(0.02)
    } else {
        hex(t.inactive_surface)
    };
    let rule = mix(0.17);
    let chrome = hex(t.window_surface);
    format!(
        r##"<rect width="44" height="40" rx="4" fill="#{chrome:06x}"/>
    <circle cx="5.5" cy="4.75" r="1.5" fill="#ed6356"/><circle cx="10" cy="4.75" r="1.5" fill="#f5bf45"/><circle cx="14.5" cy="4.75" r="1.5" fill="#61c759"/>
    <g stroke="#{rule:06x}" stroke-width=".5" fill="#{inactive:06x}">
    <rect x="2.75" y="10.75" width="38.5" height="14.5" rx="1.5" fill="#{active:06x}"/>
    <rect x="2.75" y="26.75" width="18.25" height="11.5" rx="1.5"/>
    <rect x="23" y="26.75" width="18.25" height="11.5" rx="1.5"/></g>"##
    )
}

impl FugueWorkspace {
    pub(super) fn settings_tint(&self, theme: &ThemeColors) -> gpui::Hsla {
        if self.prefs.tint_with_theme {
            self.selected_theme().settings_tint()
        } else {
            theme.accent_solid
        }
    }

    pub(super) fn interface_colors(&self) -> ThemeColors {
        appearance_colors(self.selected_theme().colors, &self.prefs)
    }
    pub(super) fn badge_slot(&self, tab: Option<&crate::model::TabModel>, side: bool) -> BadgeSlot {
        let count = tab
            .map_or(0, |t| t.pane_ids().len())
            .min(self.prefs.max_tab_icons as usize);
        // SettingsForms limits the sidebar slider to three, but TabPill and
        // NativeTabStrip still use a four/five-icon preference set above.
        BadgeSlot::new(count, !side && self.prefs.pane_style == PaneStyle::Comfortable)
    }

    pub(super) fn choose_icon(&mut self, choice: Choice, cx: &mut Context<Self>) {
        self.search.blur();
        self.prefs.app_icon = choice;
        self.prefs.save();
        cx.notify();
    }
    fn icon_card(&self, choice: Choice, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let selected = self.prefs.app_icon == choice;
        let dynamic = choice == Choice::Dynamic;
        let previews = match choice {
            Choice::Dynamic => 0..3,
            Choice::Bright => 0..1,
            Choice::Twilight => 1..2,
        };
        let label = div()
            .flex()
            .justify_center()
            .pt(px(6.))
            .text_size(px(11.))
            .line_height(px(14.))
            .text_color(if selected { t.foreground } else { t.secondary })
            .child(
                div()
                    .when(selected, |d| d.font_weight(FontWeight::SEMIBOLD))
                    .child(self.tr(if dynamic {
                        "Default"
                    } else {
                        Choice::LABELS[choice as usize]
                    })),
            )
            .when(dynamic, |d| {
                d.child(
                    div()
                        .text_color(t.secondary)
                        .child(format!(" — {}", self.tr("Dynamic"))),
                )
            });
        self.switches.pressed.card(format!("app-icon-{}", choice as usize), 0.7,
            cx.listener(move |this, _, _, cx| this.choose_icon(choice, cx)))
            .w(px(if dynamic { 216. } else { 108. }))
            .flex_shrink_0()
            .child(
                div()
                    .relative()
                    .w_full()
                    .h(px(self.settings_split.tile_width() * 59.5 / 76.))
                    .flex()
                    .items_center()
                    .justify_center()
                    .gap(px(11.))
                    .when(selected, |d| {
                        d.child(
                            div()
                                .absolute()
                                .inset(px(-3.75))
                                .rounded(px(16.375))
                                .border(px(1.75))
                                .border_color(self.settings_tint(&t)),
                        )
                    })
                    .child(
                        gpui::img(crate::app_icon::wallpaper(t.dark, dynamic))
                            .absolute()
                            .size_full()
                            .object_fit(gpui::ObjectFit::Fill)
                            .rounded(px(12.)),
                    )
                    .children(previews.map(|i| {
                        gpui::img(crate::app_icon::preview(i))
                            .size(px(40.))
                            .when(i == 2, |d| d.opacity(0.85))
                    })),
            )
            .child(label)
    }

    fn choice_tile(&self, i: usize, cx: &Context<Self>) -> impl IntoElement {
        self.choice_tile_sized(i, self.settings_split.tile_width(), &self.switches.pressed, cx)
    }
    pub(super) fn choice_tile_sized(&self, i: usize, width: f32, buttons: &settings_switch::Buttons, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let selected = match i {
            0 => self.prefs.follow_system,
            1 | 2 => !self.prefs.follow_system && t.dark == (i == 2),
            _ => self.prefs.glass == (i == 4),
        };
        let name = self.tr(["Auto", "Light", "Dark", "Classic", "Glass"][i]);
        let art = if t.dark {
            include_bytes!("../../assets/settings/InterfaceChoice-dark.png").as_slice()
        } else {
            include_bytes!("../../assets/settings/InterfaceChoice-light.png").as_slice()
        };
        let overlay = if i < 3 {
            let light = mini(self.prefs.selected_theme(false).colors);
            let dark = mini(self.prefs.selected_theme(true).colors);
            let body = match i {
                1 => light,
                2 => dark,
                _ => format!(
                    r##"{light}<defs><clipPath id="split"><path d="M25.2 0H44V40H15.5Z"/></clipPath></defs><g clip-path="url(#split)">{dark}</g>"##
                ),
            };
            let svg = format!(
                r#"<svg xmlns="http://www.w3.org/2000/svg" width="88" height="80" viewBox="0 0 44 40">{body}</svg>"#
            );
            server_ui::svg_image(svg.into_bytes())
                .w(px(44.))
                .h(px(40.))
                .into_any_element()
        } else {
            let mut fill = t.window_surface;
            if !self.prefs.tint_with_theme {
                fill = rgb(if t.dark { 0 } else { 0xffffff }).into();
            }
            fill.a = 1.;
            div()
                .size(px(40.))
                .rounded_full()
                .bg(if i == 4 { hsla(0., 0., 1., 0.82) } else { fill })
                .into_any_element()
        };
        buttons.card(format!("appearance-tile-{i}"), 0.7,
            cx.listener(move |this, _, window, cx| {
                match i {
                    0..=2 => {
                        this.prefs.follow_system = i == 0;
                        this.prefs.dark_mode = if i == 0 {
                            crate::config::system_dark(window)
                        } else {
                            i == 2
                        };
                    }
                    _ => this.prefs.glass = i == 4,
                }
                this.prefs.save();
                cx.notify()
            }))
            .w(px(width))
            .child(
                div()
                    .relative()
                    .w_full()
                    .h(px(width * 59.5 / 76.))
                    .flex()
                    .items_center()
                    .justify_center()
                    .when(selected, |s| {
                        s.child(
                            div()
                                .absolute()
                                .inset(px(-3.75))
                                .rounded(px(16.375))
                                .border(px(1.75))
                                .border_color(self.settings_tint(&t)),
                        )
                    })
                    .child(
                        gpui::img(Arc::new(gpui::Image::from_bytes(
                            gpui::ImageFormat::Png,
                            art.to_vec(),
                        )))
                        .absolute()
                        .size_full()
                        .object_fit(gpui::ObjectFit::Fill)
                        .rounded(px(12.)),
                    )
                    .child(overlay),
            )
            .child(
                div()
                    .pt(px(6.))
                    .text_center()
                    .text_size(px(11.))
                    .line_height(px(14.))
                    .text_color(if selected { t.foreground } else { t.secondary })
                    .when(selected, |d| d.font_weight(FontWeight(550.)))
                    .child(name),
            )
    }
    pub(super) fn sidebar_size(&self) -> f32 {
        self.prefs
            .sidebar_text_size
            .map_or(13., |v| v.clamp(13, 15) as f32)
    }
    pub(super) fn picker(&self, kind: Picker, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let active = kind.active(&self.prefs);
        let enabled = kind != Picker::Swipe || self.prefs.trackpad_gestures;
        let center = std::rc::Rc::new(std::cell::Cell::new(None));
        let measured = center.clone();
        settings_picker::button(t)
            .id(SharedString::from(format!("settings-picker-{kind:?}")))
            .relative()
            // Keep the two controls in the tab group centred between the
            // half-point form rules after layout rounds the row bounds.
            .when(matches!(kind,Picker::IconColor | Picker::Shell), |d| d.top(px(-1.)))
            .child(gpui::canvas(|_,_,_|(), move |bounds,_,_,_| {
                measured.set(Some(bounds.center().y));
                #[cfg(all(windows, feature = "visual-tests"))]
                if matches!(kind, Picker::SendShortcut(_)) {
                    agents_settings::PICKER_CENTER.set(Some(bounds.center()));
                }
            }).absolute().inset_0())
            .child(self.tr(kind.labels()[active]))
            .child(settings_picker::indicator(t))
            .when(enabled, |d| {
                d.cursor_pointer().on_mouse_down(
                    MouseButton::Left,
                    cx.listener(move |this, e: &MouseDownEvent, _, cx| {
                        this.search.blur();
                        this.interface.tracking.open(e.position);
                        this.interface.menu = Some((kind, active, center.get().unwrap_or(e.position.y).into()));
                        cx.stop_propagation();
                        cx.notify()
                    }),
                )
            })
    }
    pub(super) fn set_choice(&mut self, kind: Picker, i: usize, cx: &mut Context<Self>) {
        if matches!(kind, Picker::SendShortcut(_)) {
            self.interface.menu = None;
            self.change_send_shortcut(i, cx);
            return;
        }
        if matches!(kind, Picker::Sound(s) if self.settings_page != SettingsTab::Activity(s)) {
            self.interface.menu = None;
            return;
        }
        let previous_language = self.prefs.language;
        kind.apply(&mut self.prefs, i);
        if self.settings_page == SettingsTab::Interface && self.prefs.language != previous_language {
            self.search.target.set(Some("language"));
        }
        self.interface.menu = None;
        self.prefs.save();
    }
    pub(super) fn interface_key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        let Some((kind, i, y)) = self.interface.menu else {
            return false;
        };
        use settings_picker::Action;
        let labels = kind.labels().iter().map(|s| self.tr(s)).collect::<Vec<_>>();
        match self.interface.tracking.key(key, i, &labels, std::time::Instant::now()) {
            Action::Select(row) => self.interface.menu = Some((kind, row, y)),
            Action::Accept => self.set_choice(kind, i, cx),
            Action::Cancel => self.interface.menu = None,
        }
        cx.notify();
        true
    }
    pub(super) fn interface_menu(&self, cx: &mut Context<Self>) -> Option<gpui::AnyElement> {
        let (kind, selected, y) = self.interface.menu?;
        let t = self.theme();
        let active = kind.active(&self.prefs);
        let divider = kind.divider();
        let extra = if divider.is_some() { 7. } else { 0. };
        let height = 10. + kind.labels().len() as f32 * 26. + extra;
        let max_y = (f32::from(self.search.scroll.bounds().bottom()) - height - 4.).max(4.);
        let offset = if divider.is_some_and(|i| active >= i) {
            extra
        } else {
            0.
        };
        Some(
            div()
                .absolute()
                .inset_0()
                .occlude()
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(|this, _, _, cx| {
                        this.interface.menu = None;
                        cx.notify()
                    }),
                )
                .child(
                    div()
                        .absolute()
                        .right(px(if matches!(kind, Picker::Sound(_)) { 60. } else { 28. }))
                        .top(px((y - 18. - 26. * active as f32 - offset).clamp(4., max_y)))
                        .w(px(if kind == Picker::IconVisibility {
                            215.
                        } else {
                            183.
                        }))
                        .rounded(px(11.))
                        .shadow_md()
                        .bg(t.raised_surface)
                        .p(px(5.))
                        .text_size(px(13.))
                        .children(kind.labels().iter().enumerate().map(|(j, label)| {
                            div()
                                .when(divider == Some(j), |d| {
                                    d.child(
                                        div().my(px(3.)).mx(px(5.)).h(px(1.)).bg(t.fg_alpha(0.13)),
                                    )
                                })
                                .child(
                                    div()
                                        .id(("interface-choice", j))
                                        .flex()
                                        .items_center()
                                        .h(px(26.))
                                        .rounded(px(6.))
                                        .px(px(8.))
                                        .when(j == selected, |s| {
                                            s.bg(t.accent_solid).text_color(t.accent_on_solid)
                                        })
                                        .child(div().w(px(18.)).child(if j == active {
                                            "✓"
                                        } else {
                                            ""
                                        }))
                                        .child(self.tr(label))
                                        .map(|d| self.track_option(d, j, cx)),
                                )
                        })),
                )
                .into_any_element(),
        )
    }
    fn update_status(&self, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        // The dev build has no update feed. Use the same error and retry
        // timeout as About and the application menu.
        let subtitle = if update_notice::visible(cx) {
            self.tr(update_notice::MESSAGE).to_owned()
        } else {
            self.tr("Version %@ (%@)")
                .replacen("%@", env!("CARGO_PKG_VERSION"), 1)
                .replacen("%@", std::env::consts::ARCH, 1)
        };
        div()
            .flex()
            .items_center()
            .gap(px(8.))
            .h(px(48.))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .gap(px(2.))
                    .child(self.tr("Software update"))
                    .child(
                        div()
                            .truncate()
                            .text_size(px(10.))
                            .line_height(px(13.))
                            .text_color(t.secondary)
                            .child(subtitle),
                    ),
            )
            .child(
                theme_ui::pill(self.tr("Check for Updates"), "settings-update-action", t)
                    .on_click(cx.listener(|v, _, _, cx| {
                        if v.settings_page == SettingsTab::Interface && v.interface.menu.is_none() {
                            update_notice::check(cx);
                        }
                    })),
            )
    }

    // Apply the optical correction to Latin row labels only. Values, menus
    // and CJK text need their original metrics to keep wraps and hit regions.
    fn interface_label(&self, label: &'static str) -> gpui::Div {
        let t = self.theme();
        div()
            .when(!self.prefs.language.is_chinese(), |d| {
                d.text_size(px(13.))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(t.fg_alpha(if t.dark { 0.98 } else { 0.92 }))
            })
            .child(self.tr(label))
    }

    pub(super) fn render_settings_interface(&self, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let p = &self.prefs;
        let header = |label| self.settings_group_title(label).pl(px(10.)).h(px(26.));
        let card = || {
            div()
                .rounded(px(12.))
                .px(px(10.))
                .bg(t.settings_group_fill())
        };
        let row = |label| {
            div()
                .flex()
                .items_center()
                .justify_between()
                .h(px(38.5))
                .child(self.interface_label(label))
        };
        let rule = || div().h(px(1.)).bg(t.fg_alpha(0.12));
        let footer = |text| {
            div()
                .mt(px(8.))
                .mx(px(10.))
                .text_size(px(10.))
                .line_height(px(13.))
                .text_color(t.secondary)
                .child(self.tr(text))
        };
        let switch = |key, on, action: AppCommand| {
            self.settings_switch(key, on, true,
                cx.listener(move |this, _, window, cx| this.execute_command(action, window, cx)),
            )
        };
        div().text_size(px(13.)).line_height(px(17.)).flex().flex_col().flex_shrink_0()
            .when(!self.prefs.language.is_chinese(), |d| d.font_family("Segoe UI Variable Small").text_size(px(13.25)))
            .child(self.appearance_controls(cx))
            .child(self.anchor("window",header("Window")))
            .child(card()
                .child(row("Sidebar text size").child(self.tick_slider(Field::Sidebar,cx)))
                .child(rule())
                .child(row("Preserve width when resizing sidebar").child(switch("preserve-width",p.preserve_sidebar_width,AppCommand::TogglePreserveWidth)))
                .child(rule())
                .child(row("Use a gesture to toggle the sidebar").child(self.picker(Picker::Swipe,cx)).when(!p.trackpad_gestures,|d|d.opacity(0.45))))
            .child(footer("Hold the Alt key to scroll content sideways, such as long lines in a terminal."))
            .child(self.anchor("panes",header("Panes").mt(px(30.))))
            .child(card()
                .child(row("Pane style").h(px(45.)).pb(px(4.)).child(self.segments(Segment::Pane,cx)))
                .child(rule())
                .child(row("Show pane headers").child(switch("headers",p.show_pane_headers,AppCommand::TogglePaneHeaders)))
                .child(rule())
                .child(row("Match program backgrounds").child(switch("match-backgrounds",p.match_program_backgrounds,AppCommand::ToggleMatchBackgrounds)))
                .child(rule())
                .child(row("Customize pane behavior").id("pane-behavior").cursor_pointer()
                    .child(div().text_color(t.secondary).child(crate::chrome::chevron("right",10.)))
                    .on_click(cx.listener(|this,_,_,cx|{this.open_settings_page(SettingsTab::PaneBehavior);cx.notify();}))))
            .child(self.anchor("gestures",header("Gestures").mt(px(30.))))
            .child(card().child(div().flex().items_center().justify_between().py(px(10.))
                .child(div().flex_1().min_w_0().child(self.tr("Use trackpad gestures"))
                    .child(div().mt(px(2.)).text_size(px(11.)).line_height(px(14.)).text_color(t.secondary)
                        .child(self.tr("Pinch to zoom panes and swipe to toggle the sidebar"))))
                .child(switch("trackpad",p.trackpad_gestures,AppCommand::ToggleTrackpadGestures))))
            .child(self.anchor("animation",header("Animation").mt(px(30.))))
            .child(card().child(row("Animation style").h(px(46.)).pb(px(4.)).child(self.segments(Segment::Motion,cx))))
            .when(crate::config::reduce_motion(),|d|d.child(footer("Animations are disabled by the Reduce Motion option in System Settings.")))
            .child(self.anchor("app-icon",header("App Icon").mt(px(30.))))
            .child(card()
                .child(div().flex().gap(px(11.5)).pl(px(5.)).py(px(14.))
                    .children(Choice::ALL.into_iter().map(|choice|self.icon_card(choice,cx))))
                .child(rule())
                .child(row("Show app icon").child(self.picker(Picker::IconVisibility,cx))))
            .child(self.anchor("language",header("Language").mt(px(30.))))
            .child(card().child(row("Language").child(self.picker(Picker::Language,cx))))
            .child(footer("Menus, Settings, the command palette and search use this language. System follows the first language in System Settings › General › Language & Region."))
            .child(self.anchor("startup",card().mt(px(30.))
                .child(row("Show window on launch").child(switch("show-window-on-launch",p.show_window_on_launch,AppCommand::ToggleShowWindowOnLaunch)))
                .child(rule())
                .child(row("Keep running after the last window closes").child(switch("keep-running",p.keep_running_after_last_window_closed,AppCommand::ToggleKeepRunning)))))
            .child(self.anchor("updates",header("Updates").mt(px(30.))))
            .child(card()
                .child(row("Automatic updates").child(self.picker(Picker::Updates,cx)))
                .child(rule())
                .child(self.update_status(cx)))
            .child(footer(update_detail(p.update_automation)))
    }

    pub(super) fn appearance_controls(&self, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let section = |text| self.settings_group_title(text).pl(px(10.)).h(px(26.));
        let card = || {
            div().w_full().rounded(px(12.)).px(px(10.)).bg(t.settings_group_fill())
        };
        let heading = |text| {
            div()
                .h(px(25.))
                .text_size(px(12.))
                .font_weight(FontWeight::SEMIBOLD)
                .when(!self.prefs.language.is_chinese(), |d| {
                    d.text_size(px(12.6)).relative().top(px(-1.))
                })
                .text_color(t.secondary)
                .child(self.tr(text))
        };
        let row = |label, phase| {
            div()
                .h(px(38.5))
                .flex()
                .items_center()
                .justify_between()
                .relative()
                .pt(px(1.))
                .child(form_rule(t, false, phase))
                .child(self.interface_label(label))
        };
        let toggle = |label, phase, on, change: fn(&mut FuguePreferences)| {
            row(label, phase).child(
                self.settings_switch(label, on, true, cx.listener(move |this, _, _, cx| {
                    change(&mut this.prefs);
                    this.prefs.save();
                    cx.notify()
                })).h(px(17.)),
            )
        };
        div()
            .pt(px(12.))
            .pb(px(30.))
            .text_size(px(if self.prefs.language.is_chinese() { 13. } else { 13.25 }))
            .line_height(px(17.))
            .flex_shrink_0()
            .child(self.anchor("appearance", section("Appearance")))
            .child(
                card()
                    .mb(px(30.))
                    .child(
                        div()
                            .flex()
                            .pt(px(11.))
                            .pl(px(5.))
                            .gap(px(17.))
                            .h(px(126.))
                            .child(
                                div().child(heading("Color scheme")).child(
                                    div()
                                        .flex()
                                        .gap(px(12.5))
                                        .children((0..3).map(|i| self.choice_tile(i, cx))),
                                ),
                            )
                            .child(div().w(px(1.)).h(px(105.)).bg(t.fg_alpha(0.19)))
                            .child(
                                div().child(heading("Interface style")).child(
                                    div()
                                        .flex()
                                        .gap(px(12.5))
                                        .children((3..5).map(|i| self.choice_tile(i, cx))),
                                ),
                            ),
                    )
                    .child(toggle("Tint with theme", -0.5, self.prefs.tint_with_theme, |p| {
                        p.tint_with_theme = !p.tint_with_theme
                    }))
                    .when(self.prefs.glass, |s| {
                        s.child(toggle("Use glass for panes", 0., self.prefs.pane_glass, |p| {
                            p.pane_glass = !p.pane_glass
                        }))
                    }),
            )
            .child(self.anchor("tabs", section("Tabs")))
            .child(
                card()
                    .child(
                        div()
                            .h(px(45.5))
                            .pb(px(4.))
                            .flex()
                            .items_center()
                            .justify_between()
                            .child(self.interface_label("Tab style"))
                            .child(self.segments(Segment::Tab, cx)),
                    )
                    .when(self.prefs.tab_style == TabStyle::Above, |s| {
                        s.child(toggle("Fill available space", -0.5, self.prefs.fill_tabs, |p| {
                            p.fill_tabs = !p.fill_tabs
                        }))
                    })
                    .child(
                        div().h(px(38.5)).flex().items_center().relative().pt(px(1.))
                            .child(form_rule(t, false, if self.prefs.tab_style == TabStyle::Above { 0.5 } else { -0.5 }))
                            .child(div().id("tab-icon-count-help").flex_1().child(self.interface_label("Show tab icons"))
                                .when(self.interface.drag.is_none(), |d| d.tooltip({
                                    let help = self.tr(if self.prefs.tab_style == TabStyle::Above {
                                        "Show up to five pane icons in horizontal tabs."
                                    } else {
                                        "Show up to three pane icons in vertical tabs."
                                    });
                                    move |_, cx| update_notice::detail(help, t, cx)
                                })))
                            .child(self.tick_slider(Field::Icons, cx)))
                    .child(row("Use color for tab icons", -0.5).child(self.picker(Picker::IconColor, cx)))
                    .child(row("Shell icon theme", 0.).child(self.picker(Picker::Shell, cx))),
            )
    }
}
#[test]
fn sound_picker_retains_each_status_choice_while_controls_are_hidden() {
    for status in Status::ALL {
        let mut p = FuguePreferences::default();
        let initial = p.notifications.clone();
        let picker = Picker::Sound(status);
        assert_eq!(SettingsTab::Activity(status).label(), status.name());
        assert_ne!(Language::SimplifiedChinese.text(status.name()), status.name());
        assert_ne!(Language::SimplifiedChinese.text(status.detail()), status.detail());
        if !p.notifications.policy(status).sound_picker_visible() {
            p.notifications.toggle(Some(status), Some(Channel::Sound));
        }
        for (i, tone) in Tone::ALL.into_iter().enumerate() {
            picker.apply(&mut p, i);
            assert_eq!(picker.active(&p), i);
            assert_eq!(picker.labels()[i], tone.label());
            for channel in [None, Some(Channel::Sound)] {
                p.notifications.toggle(Some(status), channel);
                assert!(!p.notifications.policy(status).sound_picker_visible());
                picker.apply(&mut p, (i + 1) % Tone::ALL.len());
                p.notifications.toggle(Some(status), channel);
                assert_eq!(p.notifications.policy(status).tone, tone);
            }
        }
        for other in Status::ALL {
            if other != status {
                assert_eq!(initial.policy(other), p.notifications.policy(other));
            }
        }
    }
}

#[test]
fn icon_color_policy_and_defaults() {
    let p = FuguePreferences::default();
    assert!(p.tint_with_theme && !p.glass && !p.pane_glass);
    assert_eq!(p.max_tab_icons, 3);
    for (policy, values) in COLORS.into_iter().zip([
        [true; 4],
        [false, false, false, true],
        [false, false, true, true],
        [false; 4],
    ]) {
        for (i, v) in values.into_iter().enumerate() {
            assert_eq!(policy.colored(i >= 2, i % 2 == 1), v);
        }
    }
}

#[test]
fn update_choices_match_mac_and_localize() {
    let mut p = FuguePreferences::default();
    let page = crate::palette_options::Setting::Updates;
    p.language = Language::English;
    assert_eq!(Picker::Updates.active(&p), 1);
    assert_eq!(page.detail(&p), "Download");
    for (i, wire) in ["notify", "download", "install"].iter().enumerate() {
        Picker::Updates.apply(&mut p, i);
        assert_eq!(page.detail(&p), Picker::Updates.labels()[i]);
        assert_eq!(serde_json::to_value(p.update_automation).unwrap(), *wire);
        for text in [Picker::Updates.labels()[i], update_detail(p.update_automation)] {
            assert_ne!(Language::SimplifiedChinese.text(text), text);
        }
    }
    Picker::Updates.apply(&mut p, 3);
    assert_eq!(p.update_automation, UpdateAutomation::Install);
    p.language = Language::SimplifiedChinese;
    assert_eq!(page.detail(&p), "空闲时自动安装");
    let notify = &page.items(&p, "Notify")[0];
    assert!(page.apply(&mut p, "Notify", notify.index));
    assert_eq!(Picker::Updates.active(&p), 0);
    assert!(!page.apply(&mut p, "Download", notify.index));
}

#[test]
fn interface_menu_persistence_and_interrupted_slide() {
    let mut p = FuguePreferences::default();
    for picker in [
        Picker::Swipe,
        Picker::IconVisibility,
        Picker::Language,
        Picker::Updates,
        Picker::Shell,
        Picker::IconColor,
    ] {
        for i in 0..picker.labels().len() {
            picker.apply(&mut p, i);
            let loaded: FuguePreferences =
                serde_json::from_value(serde_json::to_value(&p).unwrap()).unwrap();
            assert_eq!(picker.active(&loaded), i);
        }
    }
    p.trackpad_gestures = false;
    Picker::Swipe.apply(&mut p, 0);
    assert_eq!(p.sidebar_swipe, SidebarSwipe::Off);
    let mut s = Slide {
        kind: Segment::Motion,
        from: (0., 62.),
        started: std::time::Instant::now(),
        progress: 0.5,
    };
    let mid = s.frame((124., 38.));
    assert_eq!(mid, (62., 50.));
    s.from = mid;
    s.progress = 0.;
    assert_eq!(s.frame((0., 62.)), mid);
}

#[test]
fn interface_roles_keep_the_terminal_palette_in_all_material_modes() {
    let mut prefs = FuguePreferences::default();
    for theme in [FugueTheme::default_light(), FugueTheme::default_dark()] {
        let source = theme.colors;
        let color = |light, dark| -> gpui::Hsla {
            rgb(if source.dark { dark } else { light }).into()
        };
        for glass in [false, true] {
            for tint in [false, true] {
                for panes in [false, true] {
                    prefs.glass = glass;
                    prefs.pane_glass = panes;
                    prefs.tint_with_theme = tint;
                    let t = appearance_colors(source, &prefs);
                    assert_eq!(t.accent_solid, source.accent_solid);
                    assert_eq!(t.accent_on_solid, source.accent_on_solid);
                    assert_eq!(t.ansi, source.ansi);
                    assert_eq!(t.cursor, source.cursor);
                    if !glass && tint {
                        assert_eq!(t, source);
                        continue;
                    }
                    assert_eq!(t.chrome, color(0xececee, 0x242426));
                    assert_eq!(t.horizontal_tab_track, color(0xe5e5e7, 0x303032));
                    assert_eq!(t.horizontal_tab_divider, color(0xd4d4d6, 0x48484a));
                    assert_eq!(t.horizontal_tab_stroke_outer, t.horizontal_tab_divider);
                    assert_eq!(t.horizontal_tab_stroke_inner, t.horizontal_tab_divider);
                    assert_eq!(t.selected_tab_surface.a, if glass { 0.82 } else { 1. });
                    if tint {
                        assert_eq!(t.foreground, source.foreground);
                    } else {
                        assert_eq!(t.foreground, color(0x282828, 0xf2f2f2));
                        assert_eq!(t.secondary, color(0x777779, 0xa3a3a5));
                        assert_eq!(t.tertiary, color(0x969698, 0x777779));
                    }
                    if glass {
                        assert_eq!(t.background, color(
                            if tint { 0xf8f8fa } else { 0xfbfbfb },
                            if panes { 0x1b1b1d } else { 0x303033 },
                        ));
                        assert_eq!(t.inactive_surface, t.background);
                        assert_eq!(t.floating_inactive_surface, t.background);
                        assert_eq!(t.compact_inactive_header_surface, t.background);
                        assert_eq!(t.border, color(0xdedee1, 0x424244));
                    } else {
                        assert_eq!(t.background, source.background);
                        assert_eq!(t.border, source.border);
                    }
                }
            }
        }
    }
}
