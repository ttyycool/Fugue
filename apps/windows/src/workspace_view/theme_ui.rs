use super::*;
use crate::theme::RawTheme;
use std::time::Instant;

// The theme editor and its import alerts slide in and out together with
// their backdrop. A reversal starts at the last painted opacity.
pub(super) fn sheet_progress(opening: bool, from: f32, elapsed: f32, animate: bool) -> (f32, bool) {
    let duration = if opening { 0.18 } else { 0.16 };
    let t = if animate { (elapsed / duration).min(1.) } else { 1. };
    let progress = if opening {
        1. - (1. - from) * (1. - t).powi(3)
    } else {
        from * (1. - t * t * (3. - 2. * t))
    };
    (progress, t < 1. && (opening || from > 0.))
}

#[derive(Default)]
pub(super) struct Picker {
    rows: [Row; 2],
    width: f32,
    menu: Option<card_menu::Menu>,
    draft: Option<Draft>,
    outgoing: Option<Draft>,
    plane: editor::chroma::Plane,
    viewport: gpui::Size<Pixels>,
    window_active: bool,
    progress: f32,
    transition: Option<(Instant, f32)>,
}

impl Picker {
    pub(super) fn sheet_visible(&self) -> bool {
        self.draft.is_some() || self.outgoing.is_some()
    }

    fn present(&mut self, draft: Draft, now: Instant) {
        self.outgoing = None;
        self.draft = Some(draft);
        self.transition = Some((now, self.progress));
    }

    fn dismiss(&mut self, now: Instant) {
        self.interrupt_color_drag();
        if let Some(draft) = self.draft.take() {
            self.outgoing = Some(draft);
            self.transition = Some((now, self.progress));
        }
    }

    // Hold the painted draft for the slide out, but detach its edit handlers
    // immediately. Reversing mid-flight starts from the last displayed frame.
    fn animate_sheet(&mut self, now: Instant, animate: bool) -> bool {
        let Some((start, from)) = self.transition else {
            return false;
        };
        let elapsed = now.saturating_duration_since(start).as_secs_f32();
        let (progress, moving) = sheet_progress(self.draft.is_some(), from, elapsed, animate);
        self.progress = progress;
        if moving {
            return true;
        }
        self.transition = None;
        self.outgoing = None;
        false
    }
}
mod scrollbar;

#[derive(Default, PartialEq)]
pub(super) struct Row {
    compact: bool,
    id: String,
    pub(super) x: f32,
    limit: f32,
    animation: Option<(Instant, f32, f32)>,
    indicator: scrollbar::Indicator,
}
pub(super) fn position(i: usize) -> f32 {
    15. + 120. * i as f32 + if i == 0 { 0. } else { 18. }
}
/// Keep the factory choice first and custom themes in their own trailing
/// section, including custom names that sort ahead of the built-ins.
pub(super) fn choices(custom: &[FugueTheme], dark: bool) -> Vec<FugueTheme> {
    let mut list = FugueWorkspace::matching_themes(custom, dark, "");
    list.sort_by_key(|t| t.id.starts_with("custom-"));
    list
}

impl Row {
    pub(super) fn compact() -> Self {
        Self {
            compact: true,
            ..Self::default()
        }
    }

    fn left(&self, index: usize) -> f32 {
        if self.compact {
            4. + 122. * index as f32 + if index > 0 { 11. } else { 0. }
        } else {
            position(index)
        }
    }

    pub(super) fn card_x(&self, index: usize) -> f32 {
        self.left(index) - self.x
    }

    fn headings(&self, list: &[FugueTheme], width: f32) -> Vec<(&'static str, f32)> {
        let labels = if self.compact {
            ["Default theme", "Built-in themes", "Custom themes"]
        } else {
            ["Default", "Built-in", "Custom"]
        };
        let custom = list.iter().position(|t| t.id.starts_with("custom-"));
        let starts = [Some(0), Some(1), custom];
        let gap = if self.compact { 104. } else { 76. };
        starts
            .into_iter()
            .enumerate()
            .filter_map(|(i, start)| {
                let index = start.filter(|&k| k < list.len())?;
                let next = starts
                    .get(i + 1)
                    .copied()
                    .flatten()
                    .map_or(f32::MAX, |j| self.card_x(j));
                let x = self.card_x(index).max(self.left(0)).min(next - gap);
                (x > -gap && x < width).then_some((labels[i], x))
            })
            .collect()
    }

    pub(super) fn decorations(
        &self,
        list: &[FugueTheme],
        width: f32,
        owner: &FugueWorkspace,
    ) -> Vec<gpui::Div> {
        let t = owner.theme();
        let mut parts = self
            .headings(list, width)
            .into_iter()
            .map(|(label, x)| {
                div()
                    .absolute()
                    .left(px(x))
                    .top(px(if self.compact { 4. } else { 11. }))
                    .text_size(px(if self.compact { 11. } else { 12. }))
                    .line_height(px(if self.compact { 13. } else { 15. }))
                    .font_weight(if !self.compact && !owner.prefs.language.is_chinese() {
                        FontWeight::BOLD
                    } else {
                        FontWeight::SEMIBOLD
                    })
                    .text_color(t.secondary)
                    .child(owner.tr(label))
            })
            .collect::<Vec<_>>();
        parts.push(
            div()
                .absolute()
                .left(px(if self.compact { 126. } else { 139. } - self.x))
                .top(px(if self.compact { 28. } else { 35. }))
                .w(px(1.))
                .h(px(70.))
                .bg(t.fg_alpha(0.13)),
        );
        parts
    }

    pub(super) fn update(
        &mut self,
        choices: &[FugueTheme],
        id: &str,
        width: f32,
        animate: bool,
        now: Instant,
    ) -> bool {
        // Sample first so a second choice can reverse between paints.
        if let Some((start, from, to)) = self.animation {
            let t = now.saturating_duration_since(start).as_secs_f32() / 0.15;
            if !animate || t >= 1. {
                self.x = to;
                self.animation = None;
            } else {
                self.x = from + (to - from) * settings_switch::ease_out(t);
            }
        }
        let last = self.left(choices.len().saturating_sub(1));
        let limit = (last + 112. + self.left(0) - width).max(0.);
        let changed = self.id != id;
        if changed || self.limit != limit {
            self.cancel_scroll();
            // WorkspaceThemePicker scrolls to the selection on appearance
            // and on a new selection. Resizing the split or importing an
            // unrelated theme must not undo a manual scroll.
            self.x = self.x.clamp(0., limit);
            self.limit = limit;
            if !changed && self.animation.is_none() {
                return self.indicator.advance(now, animate, false);
            }
            let i = choices.iter().position(|v| v.id == id).unwrap_or_default();
            // The initial SwiftUI scroll has a trailing partial card. Subsequent taps center the new selection.
            let center = if self.id.is_empty() && !self.compact {
                width * 0.392
            } else {
                width / 2.
            };
            let target = (self.left(i) + 56. - center).clamp(0., limit);
            if animate && !self.id.is_empty() && self.x != target {
                self.animation = Some((now, self.x, target))
            } else {
                self.x = target;
                self.animation = None
            }
            self.id = id.to_owned();
        }
        let centering = self.animation.is_some();
        self.indicator.advance(now, animate, centering) || centering
    }
    pub(super) fn scroll(&mut self, delta: f32) -> bool {
        if !delta.is_finite() || delta == 0. || self.indicator.held() {
            return false;
        }
        // Even a wheel at the edge takes over from auto-centering.
        self.animation = None;
        let x = (self.x - delta).clamp(0., self.limit);
        if x == self.x {
            return false;
        }
        self.x = x;
        self.indicator.moved(Instant::now());
        true
    }
}
pub(super) fn pill(
    label: &'static str,
    id: impl Into<gpui::ElementId>,
    t: crate::theme::ThemeColors,
) -> gpui::Stateful<gpui::Div> {
    div()
        .id(id)
        .px(px(11.))
        .h(px(24.))
        .flex_shrink_0()
        .flex()
        .items_center()
        .rounded_full()
        .bg(t.capsule_fill())
        .hover(move |s| s.bg(t.fg_alpha(0.12)))
        .active(move |s| s.bg(t.fg_alpha(0.19)))
        .cursor_pointer()
        .child(label)
}
impl FugueWorkspace {
    pub(super) fn prepare_themes(&mut self, win: &mut Window, cx: &mut Context<Self>) {
        self.themes.viewport = win.viewport_size();
        self.themes.window_active = win.is_window_active();
        self.themes.prepare_plane(win, cx);
        if self.settings_page != SettingsTab::Themes {
            self.themes.rows = Default::default();
            self.themes.menu = None;
            return;
        }
        let width = self.settings_split.content();
        self.themes.width = width;
        let now = Instant::now();
        let animate = self.prefs.motion != Motion::Off && !crate::config::reduce_motion();
        self.prepare_theme_menu(win, now, animate);
        if self.themes.animate_sheet(now, animate) {
            win.request_animation_frame();
        }
        if !win.is_window_active() || self.themes.menu_visible() || self.settings_sheet_visible() {
            for row in &mut self.themes.rows {
                row.cancel_scroll();
            }
        }
        for dark in [false, true] {
            let list = choices(&self.prefs.custom_themes, dark);
            let selected = self.prefs.selected_theme(dark);
            if self.themes.rows[dark as usize].update(
                &list,
                &selected.id,
                width,
                animate,
                now,
            ) {
                win.request_animation_frame();
            }
        }
    }
    // Use the same font for measuring and rendering. Long imported names
    // often differ only in the suffix, which ThemeCard preserves on macOS.
    pub(super) fn theme_card_label(window: &Window, name: &str, selected: bool) -> (String, gpui::Font, f32) {
        let mut font = window.text_style().font();
        let size = if caption::latin(name) {
            font.family = caption::LATIN_FACE.into();
            11.5
        } else {
            11.
        };
        font.weight = if selected { FontWeight::SEMIBOLD } else { FontWeight::NORMAL };
        let label = caption::middle_with_font(window, name, size, 112., font.clone());
        (label, font, size)
    }

    pub(super) fn theme_card(
        &self,
        t: FugueTheme,
        selected: bool,
        x: f32,
        guide: Option<&settings_switch::Buttons>,
        window: &Window,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        let compact = guide.is_some();
        let buttons = guide.unwrap_or(&self.switches.pressed);
        let selected_theme = t.clone();
        let copy = t.clone();
        let (label, font, size) = Self::theme_card_label(window, &t.name, selected);
        let full_name = t.name.clone();
        let chrome = self.theme();
        buttons
            .card(
                format!("theme-card-{}", t.id),
                0.65,
                cx.listener(move |this, _, _, cx| {
                    this.set_theme_selection(&selected_theme);
                    cx.notify()
                }),
            )
            .absolute()
            .left(px(x))
            .top(px(if compact { 24. } else { 36. }))
            .w(px(112.))
            .h(px(90.))
            .tooltip(move |_, cx| update_notice::detail(full_name.clone(), chrome, cx))
            .when(!compact, |d| {
                d.on_mouse_down(
                    MouseButton::Right,
                    cx.listener(move |this, e: &MouseDownEvent, w, cx| {
                        if this.settings_page != SettingsTab::Themes || this.settings_sheet_visible() {
                            return;
                        }
                        this.switches.pressed.cancel();
                        this.open_theme_menu(copy.clone(), e.position, w, cx);
                        cx.stop_propagation();
                        cx.notify();
                    }),
                )
            })
            .child(
                div()
                    .w_full()
                    .h(px(70.))
                    .rounded(px(17.))
                    .bg(t.background)
                    .border(px(if selected { 2.5 } else { 1. }))
                    .border_color(if selected { t.accent_solid } else { t.border })
                    .flex()
                    .flex_col()
                    .items_center()
                    .justify_center()
                    .gap(px(10.))
                    .child(
                        div()
                            .w(px(84.))
                            .flex()
                            .items_center()
                            .gap(px(6.))
                            .h(px(24.))
                            .text_color(t.foreground)
                            .child(
                                div()
                                    .w(px(24.))
                                    .whitespace_nowrap()
                                    .text_size(px(20.))
                                    .line_height(px(24.))
                                    .font_weight(FontWeight(500.))
                                    .child("Aa"),
                            )
                            .child(
                                div()
                                    .flex()
                                    .items_center()
                                    .justify_center()
                                    .w(px(29.))
                                    .h(px(24.))
                                    .rounded(px(5.))
                                    .bg(t.selection)
                                    .text_color(t.selection_foreground)
                                    .font_family("Cascadia Mono")
                                    .text_size(px(15.))
                                    .child("~/"),
                            )
                            .child(
                                div()
                                    .flex()
                                    .justify_center()
                                    .items_end()
                                    .w(px(12.))
                                    .h(px(24.))
                                    .rounded(px(4.))
                                    .bg(t.cursor)
                                    .pb(px(2.))
                                    .child(div().w(px(6.5)).h(px(1.5)).bg(t.background)),
                            ),
                    )
                    .child(
                        div()
                            .w(px(84.))
                            .h(px(14.))
                            .relative()
                            .children((0..8).map(|i| {
                                div()
                                    .absolute()
                                    .left(px(i as f32 * 10.))
                                    .size(px(14.))
                                    .rounded_full()
                                    .bg(t.ansi[i])
                            })),
                    ),
            )
            .child(
                div()
                    .w_full()
                    .pt(px(5.))
                    .text_center()
                    .text_size(px(size))
                    .line_height(px(14.))
                    .font_family(font.family)
                    .font_weight(font.weight)
                    .whitespace_nowrap()
                    .overflow_hidden()
                    .child(label),
            )
    }
    fn theme_section(&self, dark: bool, window: &Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let i = dark as usize;
        let row = &self.themes.rows[i];
        let list = choices(&self.prefs.custom_themes, dark);
        let current = self.prefs.selected_theme(dark);
        let width = self.themes.width;
        let heading = if dark { "Dark Mode" } else { "Light Mode" };
        let toggle = if dark {
            "theme-dark-extended"
        } else {
            "theme-light-extended"
        };
        div()
            .w_full()
            .flex_shrink_0()
            .h(px(198.))
            .child(
                div()
                    .w_full()
                    .px(px(10.))
                    .h(px(26.))
                    .flex()
                    .items_start()
                    .justify_between()
                    .child(
                        div()
                            .flex()
                            .gap(px(4.))
                            .child(self.settings_group_title(heading))
                            .when(t.dark == dark, |s| {
                                s.child(div().text_color(t.tertiary).child(self.tr("— Active")))
                            }),
                    )
                    .child(
                        self.settings_action(
                            if dark { "new-dark-theme" } else { "new-light-theme" },
                            self.tr(if dark { "New Dark Theme" } else { "New Light Theme" }).into(),
                            cx.listener(move |this, _, _, cx| {
                                let seed = FugueTheme::by_id(if dark {"merino-dark"} else {"merino-light"}).unwrap();
                                this.edit_theme(seed, true);
                                cx.notify()
                            }))
                            .flex()
                            .gap(px(8.))
                            .items_center()
                            .child(
                                div()
                                    .size(px(13.))
                                    .rounded_full()
                                    .border_1()
                                    .border_color(t.foreground)
                                    .flex()
                                    .items_center()
                                    .justify_center()
                                    .text_size(px(11.))
                                    .line_height(px(11.))
                                    .child("+"),
                            )
                            .child(self.tr("New")),
                    ),
            )
            .child(
                div()
                    .w_full()
                    .rounded(px(12.))
                    .bg(t.settings_group_fill())
                    .overflow_hidden()
                    .child(
                        div()
                            .id(("theme-row", i))
                            .w_full()
                            .h(px(130.))
                            .relative()
                            .overflow_hidden()
                            .child(pane_header::hover_region(row.hovered(), cx.listener(move |this, hover: &bool, _, cx| {
                                this.themes.rows[i].set_hover(*hover);
                                cx.notify()
                            })))
                            .on_scroll_wheel(cx.listener(
                                move |this, e: &ScrollWheelEvent, _, cx| {
                                    let delta = e.delta.pixel_delta(px(40.));
                                    let d = if delta.x.abs() > delta.y.abs() {
                                        delta.x
                                    } else {
                                        delta.y
                                    };
                                    this.switches.pressed.cancel();
                                    if this.themes.rows[i].scroll(d.into()) {
                                        cx.stop_propagation();
                                        cx.notify()
                                    }
                                },
                            ))
                            .children(row.decorations(&list, width, self))
                            .children(list.into_iter().enumerate().filter_map(|(j, v)| {
                                let x = row.card_x(j);
                                let selected = v.id == current.id;
                                (x > -112. && x < width)
                                    .then(|| self.theme_card(v, selected, x, None, window, cx))
                            }))
                            .children(row.scrollbar(width, None, dark, self, cx)),
                    )
                    .child(
                        div().mx(px(10.)).h(px(42.)).border_t_1()
                            .border_color(t.fg_alpha(0.07)).flex().items_center().justify_between()
                            .child(self.settings_row_title("Use extended theme palette"))
                            .child(self.settings_switch(
                                toggle,
                                if dark { self.prefs.dark_extended_palette } else { self.prefs.light_extended_palette },
                                true,
                                cx.listener(move |this, _, _, cx| {
                                    this.toggle_extended(dark);
                                    cx.notify();
                                }),
                            ).tooltip({
                                let help = self.tr("Disable this option to use a standard set of extended colors.");
                                move |_, cx| update_notice::detail(help, t, cx)
                            })),
                    ),
            )
    }
    fn toggle_extended(&mut self, dark: bool) {
        if let Err(error) = self.prefs.commit_theme_change(|prefs| {
            let flag = if dark {
                &mut prefs.dark_extended_palette
            } else {
                &mut prefs.light_extended_palette
            };
            *flag = !*flag;
            Ok(())
        }) {
            self.imports.save_error(true, self.prefs.language, error);
        }
    }
    pub(super) fn render_settings_themes(
        &self,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let t = self.theme();
        let buttons = &self.switches.pressed;
        let loading = self.imports.loading_since;
        let import = div()
            .flex()
            .min_h(px(54.))
            .py(px(7.))
            .gap(px(10.))
            .items_center()
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .child(self.settings_row_title("Import a Ghostty or iTerm theme file"))
                    .child(
                        div()
                            .text_size(px(11.))
                            .line_height(px(14.))
                            .text_color(t.secondary)
                            .child(self.tr("Themes are matched to an appearance based on their background color.")),
                    ),
            )
            .when_some(loading, |row, start| {
                let animate = self.prefs.motion != Motion::Off && !crate::config::reduce_motion();
                row.child(settings_switch::applying_indicator(start, t.secondary, animate))
            })
            .child(
                buttons.form_button(
                    "theme-import",
                    loading.is_none(),
                    t.foreground,
                    cx.listener(|this, _, _, cx| this.import_theme(cx)),
                ).child(self.tr("Import")),
            );
        let custom = self.prefs.custom_themes.iter().map(|theme| {
            let item = theme.clone();
            let id = theme.id.clone();
            div()
                .flex()
                .items_center()
                .gap(px(8.))
                .border_t_1()
                .border_color(t.fg_alpha(0.08))
                .h(px(44.))
                .child(div().flex_1().truncate().child(theme.name.clone()))
                .child(
                    buttons.form_button(
                        format!("theme-edit-{id}"),
                        true,
                        t.foreground,
                        cx.listener(move |this, _, _, cx| {
                            this.edit_theme(&item, false);
                            cx.notify();
                        }),
                    ).child(self.tr("Edit…")),
                )
                .child(
                    buttons.form_button(
                        format!("theme-remove-{id}"),
                        true,
                        t.foreground,
                        cx.listener(move |this, _, _, cx| {
                            this.remove_theme(&id);
                            cx.notify();
                        }),
                    ).child("−"),
                )
        });
        let import_group = self.anchor("import-theme", div())
            .child(self.settings_group_title("Import Theme").pl(px(10.)).h(px(26.)))
            .child(
                div()
                    .w_full()
                    .rounded(px(12.))
                    .bg(t.settings_group_fill())
                    .px(px(10.))
                    .child(import)
                    .children(custom),
            );
        div()
            .pt(px(12.))
            .flex()
            .flex_col()
            .gap(px(28.))
            .text_size(px(13.))
            .line_height(px(17.))
            .when(!self.prefs.language.is_chinese(), |d| {
                d.font_family("Segoe UI Variable Small").text_size(px(13.25))
            })
            .child(self.theme_menu_events(cx))
            .child(self.anchor("light-themes", div().child(self.theme_section(false, window, cx))))
            .child(self.anchor("dark-themes", div().child(self.theme_section(true, window, cx))))
            .child(import_group)
    }
}

mod card_menu;
mod editor;
use editor::Draft;

impl FugueWorkspace {
    fn edit_theme(&mut self, item: &FugueTheme, new: bool) {
        self.themes.menu = None;
        self.search.blur();
        self.themes.present(Draft::new(item, new), Instant::now());
    }
    fn remove_theme(&mut self, id: &str) {
        if let Err(error) = self.prefs.commit_theme_change(|prefs| {
            prefs.custom_themes.retain(|t| t.id != id);
            Ok(())
        }) {
            self.imports.save_error(true, self.prefs.language, error);
        }
    }
    pub(super) fn apply_theme(&mut self, raw: RawTheme) -> Result<(), &'static str> {
        self.prefs.commit_theme_change(|prefs| prefs.store_theme(raw).map(|_| ()))
    }
    pub(super) fn theme_popover(&self, cx: &mut Context<Self>) -> Option<gpui::AnyElement> {
        if let Some(d) = self.themes.draft.as_ref().or(self.themes.outgoing.as_ref()) {
            return Some(self.theme_editor(d, cx));
        }
        self.theme_card_menu()
    }
    pub(super) fn insert_theme_text(&mut self, text: &str) -> bool {
        if let Some(d) = &mut self.themes.draft {
            d.insert(text);
        }
        self.themes.sheet_visible()
    }
}

#[test]
fn theme_sheet_reverses_without_a_jump_and_keeps_its_input_barrier() {
    let mut picker = Picker::default();
    let start = Instant::now();
    let at = |ms| start + std::time::Duration::from_millis(ms);
    let draft = || Draft::new(FugueTheme::default_light(), true);
    picker.present(draft(), start);
    assert!(picker.sheet_visible());
    assert!(picker.animate_sheet(at(90), true));
    let opening = picker.progress;
    assert!((opening - 0.875).abs() < 0.001);
    picker.dismiss(at(90));
    assert!(picker.draft.is_none() && picker.sheet_visible());
    assert!(picker.animate_sheet(at(90), true));
    assert_eq!(picker.progress, opening);
    assert!(picker.animate_sheet(at(170), true));
    let closing = picker.progress;
    assert!((closing - opening / 2.).abs() < 0.001);
    picker.present(draft(), at(170));
    assert!(picker.animate_sheet(at(170), true));
    assert_eq!(picker.progress, closing);
    assert!(!picker.animate_sheet(at(360), true));
    assert_eq!(picker.progress, 1.);
    picker.dismiss(at(360));
    assert!(picker.animate_sheet(at(480), true));
    assert!(picker.sheet_visible());
    assert!(!picker.animate_sheet(at(530), true));
    assert!(!picker.sheet_visible());
    assert_eq!(picker.progress, 0.);
}

#[test]
fn theme_sheet_skips_motion_and_a_cancel_before_first_paint() {
    let mut picker = Picker::default();
    let now = Instant::now();
    for animate in [true, false] {
        picker.present(Draft::new(FugueTheme::default_dark(), true), now);
        if !animate {
            assert!(!picker.animate_sheet(now, false));
            assert_eq!(picker.progress, 1.);
        }
        picker.dismiss(now);
        assert!(!picker.animate_sheet(now, animate));
        assert!(!picker.sheet_visible());
        assert_eq!(picker.progress, 0.);
    }
}

#[test]
fn theme_row_position_animation_and_wheel() {
    let list = FugueWorkspace::matching_themes(&[], false, "");
    let mut row = Row::default();
    let now = Instant::now();
    assert!(!row.update(&list, "merino-light", 485., true, now));
    assert_eq!(row.x, 0.);
    assert!(row.update(&list, &list[4].id, 485., true, now));
    assert!(row.update(
        &list,
        &list[4].id,
        485.,
        true,
        now + Duration::from_millis(75)
    ));
    let target = position(4) + 56. - 485. / 2.;
    assert!((row.x - target * 0.68464).abs() < 0.01);
    // Centering is over at 150 ms, but the indicator still needs frames
    // for its independent fade. The cards must not drift during it.
    assert!(row.update(
        &list,
        &list[4].id,
        485.,
        true,
        now + Duration::from_millis(150)
    ));
    assert!(row.animation.is_none());
    assert_eq!(row.x, target);
    assert!(!row.update(&list, &list[4].id, 485., true, now + Duration::from_millis(350)));
    assert_eq!(row.x, target);
    assert!(row.scroll(-2000.));
    assert_eq!(row.x, row.limit);
    assert!(!row.scroll(-10.));
    assert!(!row.update(&list, "merino-light", 485., false, now));
    assert_eq!(row.x, 0.);
}

#[test]
fn resizing_and_catalog_changes_preserve_manual_theme_browsing() {
    let mut list = choices(&[], false);
    let selected = list[0].id.clone();
    let mut row = Row::default();
    let now = Instant::now();
    row.update(&list, &selected, 485., false, now);
    assert!(row.scroll(-200.));
    let manual = row.x;
    row.update(&list, &selected, 420., false, now);
    assert_eq!(row.x, manual);
    list.pop();
    row.update(&list, &selected, 440., false, now);
    assert_eq!(row.x, manual);
    assert!(row.scroll(-100_000.));
    let end = row.x;
    row.update(&list, &selected, 485., false, now);
    assert!(row.x < end && row.x == row.limit);
    row.update(&list, &list[2].id, 485., false, now);
    assert_eq!(row.card_x(2) + 56., 242.5);
}

#[test]
fn rapid_choices_retarget_between_frames_and_wheel_cancels_at_edge() {
    let list = FugueWorkspace::matching_themes(&[], false, "");
    let mut row = Row::default();
    let now = Instant::now();
    let mid = now + Duration::from_millis(75);
    let end = mid + Duration::from_millis(150);
    let at = |i: usize| &list[i].id;
    assert!(!row.update(&list, at(0), 485., true, now));
    assert!(row.update(&list, at(4), 485., true, now));
    assert!(row.update(&list, at(0), 485., true, mid));
    assert!((row.x - (position(4) + 56. - 242.5) * 0.68464).abs() < 0.01);
    assert!(row.update(&list, at(0), 485., true, end));
    assert!(row.animation.is_none());
    assert_eq!(row.x, 0.);
    assert!(row.update(&list, at(4), 485., true, end));
    assert!(!row.scroll(1.));
    assert!(!row.update(&list, at(4), 485., true, end + Duration::from_secs(1)));
    assert_eq!(row.x, 0.);
}

#[test]
fn compact_picker_centers_selection_and_keeps_custom_group_after_builtins() {
    let mut item = FugueTheme::default_light().raw.clone();
    item.id = "custom-a".into();
    item.name = "AAA".into();
    let list = choices(&[item.into()], false);
    assert_eq!(list.first().unwrap().id, "merino-light");
    assert_eq!(list.last().unwrap().id, "custom-a");
    let now = Instant::now();
    let mut row = Row::compact();
    row.update(&list, &list[4].id, 444., false, now);
    assert_eq!(row.card_x(4) + 56., 222.);
    assert_eq!(row.headings(&list, 444.), vec![("Built-in themes", 4.)]);
    assert!(row.scroll(10000.));
    assert_eq!(
        row.headings(&list, 444.),
        vec![("Default theme", 4.), ("Built-in themes", 137.)]
    );
    assert_eq!(row.card_x(2) - row.card_x(1), 122.);
    row.update(&list, "custom-a", 444., false, now);
    assert_eq!(row.card_x(list.len() - 1) + 112., 440.);
    assert_eq!(
        row.headings(&list, 444.).last(),
        Some(&("Custom themes", 328.))
    );
    assert!(choices(&list[list.len() - 1..], true)
        .iter()
        .all(|t| t.dark));
}
