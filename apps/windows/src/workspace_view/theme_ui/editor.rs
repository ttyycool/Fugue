use super::*;
use crate::theme::hex;
use std::rc::{Rc, Weak};
pub(super) mod chroma;
const BASE: [(&str, &str); 6] = [
    ("background", "Background"),
    ("foreground", "Text"),
    ("cursor", "Cursor"),
    ("cursorText", "Cursor Text"),
    ("selection", "Selection"),
    ("selection_foreground", "Selected Text"),
];
const ANSI: [&str; 8] = [
    "Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White",
];

fn parse_hex(text: &str) -> Option<u32> {
    let digits = text.strip_prefix('#').unwrap_or(text);
    (digits.len() == 6 && digits.bytes().all(|b| b.is_ascii_hexdigit()))
        .then(|| u32::from_str_radix(digits, 16).unwrap())
}

#[derive(Clone)]
struct Swatch {
    // GPUI's drag can outlive the editor or be interrupted by an alert.
    // Only this draft owns the lifetime of the preview and its drop.
    token: Weak<Uuid>,
    index: usize,
    color: Hsla,
}

impl Render for Swatch {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        if self.token.upgrade().is_none() {
            return div();
        }
        div()
            .w(px(42.))
            .h(px(24.))
            .rounded(px(5.))
            .bg(self.color)
            .shadow_md()
    }
}

pub(super) struct Draft {
    // Preserve the actual record, before filling cursor or palette defaults.
    original: Option<FugueTheme>,
    initial: RawTheme,
    value: RawTheme,
    save_error: Option<&'static str>,
    preview: bool,
    expanded: bool,
    field: usize,
    input: String,
    lines: Vec<settings_line::Line>,
    scroll: gpui::ScrollHandle,
    reveal: std::rc::Rc<std::cell::Cell<Option<usize>>>,
    token: Rc<Uuid>,
    chooser: Option<chroma::Chooser>,
    pending: HashMap<usize, String>,
}
impl Draft {
    pub(super) fn new(item: &FugueTheme, new: bool) -> Self {
        let mut value = item.raw.clone();
        let original = (!new && item.id.starts_with("custom-")).then(|| item.clone());
        if original.is_none() {
            value.source_file_name = None;
            value.id = format!("custom-{}", Uuid::new_v4());
            value.name = if new {
                if item.dark {
                    "Untitled Dark Theme"
                } else {
                    "Untitled Light Theme"
                }
                .into()
            } else {
                format!("{} Copy", item.name)
            };
        }
        value.cursor_text.get_or_insert(value.colors["background"]);
        value.palette_enabled.get_or_insert(true);
        if value.palette_base.is_some() {
            value.palette_generate = false;
        } else if !value.palette_generate {
            // Like ThemeEditorDraft, freeze the resolved base before overrides.
            // Standard palettes start with all 240 colors, even when hidden.
            let mut base = value.clone();
            base.palette_enabled = Some(true);
            base.palette_overrides.clear();
            value.palette_base = Some(Self::palette_base(base));
        }
        let mut lines: Vec<settings_line::Line> = (0..23).map(|_| Default::default()).collect();
        lines[0].start_edit(&value.name);
        Self {
            input: value.name.clone(),
            original,
            save_error: None,
            initial: value.clone(),
            value,
            preview: true,
            expanded: false,
            field: 0,
            lines,
            scroll: Default::default(),
            reveal: Default::default(),
            token: Rc::new(Uuid::new_v4()),
            chooser: None,
            pending: Default::default(),
        }
    }
    fn validation(&self, prefs: &FuguePreferences) -> Option<&'static str> {
        let name = self.value.name.trim();
        if !self.pending.is_empty() {
            return Some("Use six-digit hex colors, for example #AABBCC.");
        }
        if name.is_empty() {
            return Some("Give your theme a name.");
        }
        use unicode_segmentation::UnicodeSegmentation;
        if name.graphemes(true).count() > 255 || name.chars().any(char::is_control) {
            return Some("Use a single-line theme name of at most 255 characters.");
        }
        let key = crate::language::search_key(name);
        static BUILTIN_NAMES: std::sync::OnceLock<std::collections::HashSet<String>> =
            std::sync::OnceLock::new();
        let names = BUILTIN_NAMES.get_or_init(|| {
            FugueTheme::catalog()
                .iter()
                .map(|t| crate::language::search_key(&t.name))
                .collect()
        });
        if names.contains(&key)
            || prefs
                .custom_themes
                .iter()
                .any(|t| t.id != self.value.id && crate::language::search_key(&t.name) == key)
        {
            return Some("A theme with this name already exists.");
        }
        if let Some(original) = &self.original {
            let current = prefs.custom_themes.iter().find(|t| t.id == original.id);
            if current.map(|t| &t.raw) != Some(&original.raw) {
                return Some(
                    "This theme changed or was removed in another window. Reopen it before saving.",
                );
            }
        } else if prefs.custom_themes.len() >= 256 {
            return Some("Remove a custom theme before adding another.");
        }
        if !self.value.valid_custom() {
            return Some("The theme contains an invalid color or palette.");
        }
        None
    }
    fn text(&self, i: usize, preview: &FugueTheme) -> String {
        if i == 0 {
            return self.value.name.clone();
        }
        if let Some(v) = self.pending.get(&i) {
            return v.clone();
        }
        format!("#{:06X}", self.color(i, preview))
    }
    fn color(&self, i: usize, preview: &FugueTheme) -> u32 {
        match i {
            4 => self.value.cursor_text.unwrap(),
            1..=6 => self.value.colors[BASE[i - 1].0],
            _ => hex(preview.ansi_256((i - 7) as u8)),
        }
    }
    fn set(&mut self, i: usize, v: u32) {
        self.save_error = None;
        match i {
            4 => self.value.cursor_text = Some(v),
            1..=6 => {
                self.value.colors.insert(BASE[i - 1].0.into(), v);
                if i <= 3 {
                    if BASE[..3]
                        .iter()
                        .all(|(key, _)| self.initial.colors[*key] == self.value.colors[*key])
                    {
                        let selection = self.value.colors["selection"];
                        let fg = self.value.colors["selection_foreground"];
                        self.value.colors.clone_from(&self.initial.colors);
                        self.value.appearance.clone_from(&self.initial.appearance);
                        self.value.colors.insert("selection".into(), selection);
                        self.value.colors.insert("selection_foreground".into(), fg);
                    } else {
                        self.value.derive_roles()
                    }
                }
            }
            7..=22 => self.value.ansi[i - 7] = v,
            _ => {
                self.value.palette_overrides.insert((i - 7) as u8, v);
            }
        }
    }
    fn focus(&mut self, index: usize, reveal: bool) {
        self.chooser = None;
        self.lines[self.field].blur();
        self.field = index;
        self.input = self.text(index, &self.value.clone().into());
        self.lines[index].start_edit(&self.input);
        self.reveal.set((reveal && index != 0).then_some(index));
    }

    fn changed(&mut self) {
        self.save_error = None;
        if self.field == 0 {
            self.value.name.clone_from(&self.input);
        } else if let Some(rgb) = parse_hex(&self.input) {
            if let Some(p) = &mut self.chooser {
                p.accept(rgb);
            }
            self.set(self.field, rgb);
            self.pending.remove(&self.field);
        } else if self.chooser.is_none() {
            self.pending.insert(self.field, self.input.clone());
        }
    }

    pub(super) fn insert(&mut self, text: &str) {
        if self.chooser.as_ref().is_some_and(|p| !p.typing()) {
            return;
        }
        self.lines[self.field].commit(&mut self.input, None, text, false);
        self.changed();
    }

    fn advance(&mut self, backwards: bool) {
        let n = self.lines.len();
        self.focus((self.field + if backwards { n - 1 } else { 1 }) % n, true);
    }

    fn swap(&mut self, from: &Swatch, to: usize) -> bool {
        if !from.token.ptr_eq(&Rc::downgrade(&self.token))
            || from.index == to
            || ![from.index, to]
                .iter()
                .all(|&i| (1..self.lines.len()).contains(&i))
        {
            return false;
        }
        // Resolve both colors against one palette. Applying a base color can
        // regenerate every extended color before the second assignment.
        let preview = FugueTheme::from(self.value.clone());
        let (first, second) = (self.color(from.index, &preview), self.color(to, &preview));
        self.set(from.index, second);
        self.set(to, first);
        self.pending.remove(&from.index);
        self.pending.remove(&to);
        if self.field == from.index || self.field == to || self.field >= 23 {
            self.focus(self.field, false);
        }
        true
    }

    fn palette_base(raw: RawTheme) -> HashMap<u8, u32> {
        let palette = FugueTheme::from(raw);
        (16..=255).map(|i| (i, hex(palette.ansi_256(i)))).collect()
    }
    fn regenerate(&mut self) {
        let mut raw = self.value.clone();
        raw.palette_base = None;
        raw.palette_overrides.clear();
        raw.palette_generate = true;
        raw.palette_enabled = Some(true);
        self.value.palette_base = Some(Self::palette_base(raw));
    }
    fn action(&mut self, action: &str) {
        self.save_error = None;
        match action {
            "Preview" => self.preview = !self.preview,
            "Extended Palette" => {
                self.value.palette_enabled = Some(self.value.palette_enabled == Some(false))
            }
            "Automatically regenerate palette" => {
                if self.value.palette_generate {
                    self.regenerate()
                } else {
                    self.value.palette_base = None
                }
                self.value.palette_generate = !self.value.palette_generate;
            }
            "Reverse palette" => self.value.palette_harmonious = !self.value.palette_harmonious,
            "Regenerate Palette" => self.regenerate(),
            "Reset Overrides" => {
                self.value.palette_overrides.clear();
                self.pending.retain(|&i, _| i < 23);
            }
            "Revert…" => {
                self.value = self.initial.clone();
                self.pending.clear();
                self.focus(0, false);
            }
            "Show extended palette" | "Hide extended palette" => self.expanded = !self.expanded,
            _ => {}
        }
        if !self.expanded || self.value.palette_enabled == Some(false) {
            self.pending.retain(|&i, _| i < 23);
            if self.field >= 23 {
                self.focus(0, false);
            }
            self.lines.truncate(23);
        } else {
            self.lines.resize_with(263, Default::default);
            if self.field >= 23 && !matches!(action, "Preview" | "Show extended palette") {
                self.focus(self.field, false);
            }
        }
    }
}

impl Picker {
    pub(in super::super) fn blocks_text_input(&self) -> bool {
        self.menu_visible() || self.sheet_visible() && self.draft.as_ref().is_none_or(|d| {
            d.chooser.as_ref().is_some_and(|p| !p.typing())
        })
    }

    pub(in super::super) fn active_line(
        &mut self,
    ) -> Option<(&mut settings_line::Line, &mut String, bool)> {
        if self.blocks_text_input() {
            return None;
        }
        let draft = self.draft.as_mut()?;
        Some((&mut draft.lines[draft.field], &mut draft.input, false))
    }

    pub(in super::super) fn line_edited(&mut self) {
        if let Some(draft) = self.draft.as_mut() {
            draft.changed();
        }
    }
}

impl FugueWorkspace {
    fn editor_action(&mut self, action: &str) {
        let Some(d) = &mut self.themes.draft else {
            return;
        };
        match action {
            "Cancel" => self.themes.dismiss(Instant::now()),
            "Save & Apply" => {
                if d.save_error.is_some() || d.validation(&self.prefs).is_some() {
                    return;
                }
                let mut raw = d.value.clone();
                raw.name = raw.name.trim().into();
                match self.apply_theme(raw) {
                    Ok(()) => self.themes.dismiss(Instant::now()),
                    Err(message) => {
                        if let Some(draft) = &mut self.themes.draft {
                            draft.save_error = Some(message);
                        }
                    }
                }
            }
            _ => d.action(action),
        }
    }
    pub(in super::super) fn theme_key(
        &mut self,
        key: &gpui::Keystroke,
        cx: &mut Context<Self>,
    ) -> bool {
        if self.settings_page != SettingsTab::Themes {
            return false;
        }
        if self.theme_menu_key(key, cx) {
            return true;
        }
        let Some(d) = &mut self.themes.draft else {
            return self.themes.outgoing.is_some();
        };
        // ThemeEditorKeyScope handles the close equivalent ahead of the
        // private text editor, even while an input method owns Escape.
        if key.key == "w" && key.modifiers == gpui::Modifiers::control() {
            self.editor_action("Cancel");
            cx.notify();
            return true;
        }
        let line = &mut d.lines[d.field];
        if line.marked(&d.input).is_some() {
            if key.key == "escape" {
                line.blur();
                cx.notify();
            }
            return true;
        }
        if key.key == "escape" {
            self.editor_action("Cancel");
            cx.notify();
            return true;
        }
        if d.picker_key(key) {
            cx.notify();
            return true;
        }
        if let Some(changed) = d.lines[d.field].key(&mut d.input, key, false, cx) {
            if changed {
                d.changed();
            }
        } else {
            match key.key.as_str() {
                "enter" => self.editor_action("Save & Apply"),
                "tab" => d.advance(key.modifiers.shift),
                _ if !key.modifiers.control && !key.modifiers.alt && !key.modifiers.platform => {
                    if let Some(ch) = &key.key_char {
                        d.insert(ch);
                    }
                }
                _ => {}
            }
        }
        cx.notify();
        true
    }
    pub(super) fn theme_editor(&self, d: &Draft, cx: &mut Context<Self>) -> gpui::AnyElement {
        let preview = FugueTheme::from(d.value.clone());
        let t = if d.preview {
            preview.colors
        } else {
            self.theme()
        };
        let validation = d.save_error.or_else(|| d.validation(&self.prefs));
        let extended = d.value.palette_enabled != Some(false);
        let field = |i: usize| {
            let active = self.themes.draft.is_some() && d.field == i && d.chooser.is_none();
            let text = if active {
                d.input.clone()
            } else {
                d.text(i, &preview)
            };
            // When a swatch owns the focus its popover draws the editable
            // line. Do not let the card overwrite the IME anchor beneath it.
            let placeholder = settings_line::Line::default();
            let line = if d.chooser.is_some() && d.field == i {
                &placeholder
            } else {
                &d.lines[i]
            };
            div()
                .id(("theme-field", i))
                .relative()
                .flex()
                .items_center()
                .min_w_0()
                .px(px(if i == 0 { 6. } else { 1. }))
                .h(px(match i { 0 => 28., 1..=6 => 22., _ => 21. }))
                .bg(t.background)
                .cursor_text()
                .when_else(
                    i == 0,
                    |b| {
                        b.rounded(px(5.))
                            .border_1()
                            .border_color(if active { t.accent_solid } else { t.border })
                            .font_weight(FontWeight::SEMIBOLD)
                            .child(line.field(
                                &text,
                                self.tr("Theme name"),
                                active,
                                false,
                                false,
                                16.,
                                t,
                            ))
                    },
                    |b| {
                        let help = self.tr("Six-digit sRGB hex color, for example #AABBCC");
                        b.tooltip(move |_, cx| update_notice::detail(help, t, cx))
                            .font_family("Consolas").child(line.hex_field(
                            &text,
                            active,
                            if i <= 6 { 10. } else { 9. },
                            t,
                        ))
                    },
                )
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(move |this, event, _, cx| {
                        if let Some(d) = &mut this.themes.draft {
                            if d.field != i {
                                d.focus(i, false);
                            }
                            d.lines[i].down(&d.input, event);
                            cx.notify();
                        }
                    }),
                )
                .when(d.reveal.get() == Some(i), |b| {
                    let scroll = d.scroll.clone();
                    let reveal = d.reveal.clone();
                    b.child(
                        gpui::canvas(
                            |_, _, _| (),
                            move |rect, _, window, _| {
                                if reveal.take() != Some(i) {
                                    return;
                                }
                                let view = scroll.bounds();
                                let mut offset = scroll.offset();
                                let top = rect.top() - px(48.);
                                if top < view.top() {
                                    offset.y += view.top() - top;
                                } else if rect.bottom() + px(5.) > view.bottom() {
                                    offset.y += view.bottom() - rect.bottom() - px(5.);
                                } else {
                                    return;
                                }
                                scroll.set_offset(offset);
                                window.request_animation_frame();
                            },
                        )
                        .absolute()
                        .inset_0(),
                    )
                })
        };
        let token = *d.token;
        let button = |action: &'static str| {
            let live = self.themes.draft.is_some()
                && !(action == "Save & Apply" && validation.is_some())
                && !(action == "Revert…" && d.initial == d.value);
            let label = if action == "Reset Overrides" {
                self.tr("Reset Overrides (%lld)")
                    .replace("%lld", &d.value.palette_overrides.len().to_string())
            } else {
                self.tr(action).to_owned()
            };
            let key = format!("theme-editor-{token}-{action}");
            let buttons = &self.switches.pressed;
            let held = live && buttons.held(&key) == Some(true);
            buttons.form_button(
                key, live, t.foreground,
                cx.listener(move |this, _, _, cx| {
                    if !this.imports.alert(true)
                        && this.themes.draft.as_ref().is_some_and(|draft| *draft.token == token) {
                        this.editor_action(action);
                        cx.notify();
                    }
                }),
            )
            .when(action == "Save & Apply", |b| {
                b.bg(t.accent_solid).text_color(t.accent_on_solid)
                    .when(held, |b| b.opacity(0.75))
            })
            .child(label)
        };
        let toggle = |label: &'static str, on: bool, detail: Option<&'static str>| {
            let accent = if d.preview { preview.settings_tint() } else { self.settings_tint(&t) };
            div()
                .flex()
                .gap(px(8.))
                .items_center()
                .justify_between()
                .child(
                    div()
                        .min_w_0()
                        .flex()
                        .flex_col()
                        .gap(px(3.))
                        .when(label == "Extended Palette", |v| v.font_weight(FontWeight::SEMIBOLD))
                        .child(self.tr(label))
                        .when_some(detail, |v, text| {
                            v.child(div().text_size(px(11.)).line_height(px(14.))
                                .text_color(t.secondary).child(self.tr(text)))
                        }),
                )
                .child(self.tinted_switch(
                    label, on, true, t.dark, accent,
                    cx.listener(move |this, _, _, cx| {
                    if !this.imports.alert(true)
                        && this.themes.draft.as_ref().is_some_and(|draft| *draft.token == token) {
                            this.editor_action(label);
                            cx.notify();
                        }
                    }),
                ))
        };
        let title = |label| div().font_weight(FontWeight::SEMIBOLD).child(self.tr(label));
        let row = |start: usize, n: usize| {
            div()
                .w_full()
                .flex()
                .gap(px(match n { 6 => 7., 12 => 5., _ => 6. }))
                .children((start..start + n).map(|i| {
                    let (label, c) = match i {
                        1..=6 => (
                            self.tr(BASE[i - 1].1).to_string(),
                            if i == 4 {
                                preview.cursor_text
                            } else {
                                rgb(d.value.colors[BASE[i - 1].0]).into()
                            },
                        ),
                        _ => (
                            if i < 23 {
                                self.tr(ANSI[(i - 7) % 8]).into()
                            } else {
                                (i - 7).to_string()
                            },
                            preview.ansi_256((i - 7) as u8),
                        ),
                    };
                    let bounds = chroma::SwatchBounds::track(d, i);
                    let drag = Swatch {
                        token: Rc::downgrade(&d.token),
                        index: i,
                        color: c,
                    };
                    div()
                        .flex_1()
                        .min_w_0()
                        .flex()
                        .flex_col()
                        .gap(px(5.))
                        .text_size(px(if i <= 6 { 11. } else { 10. }))
                        .line_height(px(if i <= 6 { 14. } else { 12. }))
                        .text_color(t.secondary)
                        .child(div().truncate().child(label))
                        .child(
                            div()
                                .on_children_prepainted(bounds.clone().measure())
                                .rounded(px(5.))
                                .overflow_hidden()
                                .border_1()
                                .border_color(if d.pending.contains_key(&i) {
                                    rgb(0xe34239).into()
                                } else {
                                    t.fg_alpha(0.12)
                                })
                                .child(
                                    div()
                                        .id(("theme-swatch", i))
                                        .h(px(if i <= 6 { 26. } else { 23. }))
                                        .bg(c)
                                        .cursor_pointer()
                                        .on_drag(drag, |source, _, _, cx| {
                                            cx.new(|_| source.clone())
                                        })
                                        .drag_over::<Swatch>(move |style, source, _, _| {
                                            if source.token.upgrade().as_deref() == Some(&token) && source.index != i {
                                                style.border_2().border_color(t.accent_solid)
                                            } else {
                                                style
                                            }
                                        })
                                        .on_drop(cx.listener(
                                            move |this, source: &Swatch, _, cx| {
                                                if this.imports.alert(true) { return; }
                                                if let Some(d) = &mut this.themes.draft {
                                                    if d.swap(source, i) {
                                                        cx.notify();
                                                    }
                                                }
                                            },
                                        ))
                                        .on_click(cx.listener(
                                            move |this, event: &gpui::ClickEvent, _, cx| {
                                                if this.imports.alert(true) { return; }
                                                if matches!(event, gpui::ClickEvent::Mouse(click)
                                                    if click.down.button != MouseButton::Left || click.up.button != MouseButton::Left)
                                                {
                                                    return;
                                                }
                                                if let Some(d) = this.themes.draft.as_mut().filter(|d| *d.token == token) {
                                                    d.open_color(i, bounds.clone());
                                                }
                                                cx.notify()
                                            },
                                        )),
                                )
                                .child(field(i)),
                        )
                }))
        };
        let card = || {
            div()
                .bg(t.settings_group_fill())
                .rounded(px(12.))
                .p(px(12.))
                .flex()
                .flex_col()
                .gap(px(12.))
                .flex_shrink_0()
        };
        let palette_controls = || {
            card()
                .child(toggle(
                    "Automatically regenerate palette",
                    d.value.palette_generate,
                    Some("Changes to base colors and ANSI colors update the extended palette."),
                ))
                .child(div().w_full().h(px(1.)).bg(t.border))
                .child(toggle(
                    "Reverse palette",
                    d.value.palette_harmonious,
                    Some("Orders generated colors from the background to the text."),
                ))
                .when(!d.value.palette_generate, |panel| {
                    panel.child(div().flex().justify_center().child(button("Regenerate Palette")))
                })
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(8.))
                        .when(!d.value.palette_overrides.is_empty(), |bar| {
                            bar.child(button("Reset Overrides"))
                        })
                        .child(div().flex_1())
                        .child(button(if d.expanded {
                            "Hide extended palette"
                        } else {
                            "Show extended palette"
                        }))
                        .child(div().flex_1()),
                )
                .when(d.expanded, |panel| {
                    panel.child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(10.))
                            .flex_shrink_0()
                            .children((23..263).step_by(12).map(|i| row(i, 12))),
                    )
                })
        };
        div()
            .id(token)
            .absolute()
            .inset_0()
            .pt(px(42.))
            .pb(px(10.))
            .occlude()
            .bg(hsla(0., 0., 0., 0.22 * self.themes.progress))
            .flex()
            .items_center()
            .justify_center()
            .child(
                div()
                    .relative()
                    .bottom(px(18. * (1. - self.themes.progress)))
                    .opacity(self.themes.progress)
                    .w(px(614.))
                    .max_w_full()
                    .h(px(704.))
                    .max_h_full()
                    .rounded(px(16.))
                    .shadow_lg()
                    .flex()
                    .flex_col()
                    .bg(t.chrome)
                    .text_color(t.foreground)
                    .text_size(px(13.))
                    .line_height(px(17.))
                    .child(
                        div()
                            .flex()
                            .px(px(20.))
                            .h(px(64.))
                            .flex_shrink_0()
                            .items_center()
                            .gap(px(12.))
                            .border_b_1()
                            .border_color(t.border)
                            .child(notification_ui::sized_icon(SettingsTab::Themes, t.dark, 25.))
                            .child(div().flex_1().child(field(0)))
                            .child(
                                div()
                                    .rounded_full()
                                    .bg(t.capsule_fill())
                                    .p(px(7.))
                                    .flex()
                                    .items_center()
                                    .gap(px(4.))
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .text_size(px(10.))
                                    .line_height(px(13.))
                                    .child(div().font_family("Segoe UI Symbol").text_size(px(12.))
                                        .child(if preview.dark { "☾" } else { "☀" }))
                                    .child(self.tr(if preview.dark {
                                        "Dark Theme"
                                    } else {
                                        "Light Theme"
                                    })),
                            ),
                    )
                    .child(
                        div()
                            .id("theme-editor-scroll")
                            .track_scroll(&d.scroll)
                            .flex_1()
                            .min_h_0()
                            .overflow_y_scroll()
                            .p(px(20.))
                            .child(
                                div()
                                    .flex()
                                    .flex_col()
                                    .gap(px(22.))
                                    .child(
                                        div()
                                            .flex()
                                            .items_center()
                                            .justify_between()
                                            .child(title("Colors"))
                                            .child(toggle("Preview", d.preview, None)),
                                    )
                                    .child(
                                        card()
                                            .gap(px(16.))
                                            .child(title("Terminal"))
                                            .child(row(1, 6))
                                            .child(title("ANSI Standard"))
                                            .child(row(7, 8))
                                            .child(title("ANSI Bright"))
                                            .child(row(15, 8)),
                                    )
                                    .child(
                                        div()
                                            .flex()
                                            .flex_col()
                                            .gap(px(10.))
                                            .flex_shrink_0()
                                            .child(toggle("Extended Palette", extended, None))
                                            .when(extended, |s| s.child(palette_controls())),
                                    ),
                            ),
                    )
                    .child(
                        div()
                            .h(px(56.))
                            .flex_shrink_0()
                            .flex()
                            .items_center()
                            .px(px(16.))
                            .gap(px(8.))
                            .border_t_1()
                            .border_color(t.border)
                            .child(button("Revert…"))
                            .child(div().flex_1())
                            .child(
                                div()
                                    .min_w_0()
                                    .text_size(px(11.))
                                    .text_color(rgb(0xe04237))
                                    .line_height(px(14.))
                                    .max_w(px(230.))
                                    .children(validation.map(|s| self.tr(s))),
                            )
                            .child(button("Cancel"))
                            .child(button("Save & Apply")),
                    ),
            )
            .when(self.themes.draft.is_some(), |view| {
                view.children(self.color_popover(d, t, cx))
            })
            .when(self.themes.outgoing.is_some(), |d| {
                d.child(div().absolute().inset_0().occlude())
            })
            .into_any_element()
    }
}
#[cfg(all(target_os = "windows", feature = "visual-tests"))]
impl FugueWorkspace {
    pub(in super::super) fn cursor_swatch_center(&self) -> (f32, f32) {
        let d = self.themes.draft.as_ref().unwrap();
        assert!(d.chooser.is_none());
        let text = d.text(3, &d.value.clone().into());
        let label = d.lines[3].platform_bounds(&text, 0..text.len()).unwrap();
        (label.center().x.into(), f32::from(label.center().y) - 24.)
    }

    pub(in super::super) fn picker_hex_origin(&self) -> Point<Pixels> {
        let d = self.themes.draft.as_ref().unwrap();
        assert_eq!(d.field, 3);
        assert!(d.chooser.as_ref().is_some_and(|p| p.typing()));
        d.lines[3].platform_bounds(&d.input, 0..0).unwrap().origin
    }

    pub(in super::super) fn check_picker_hex(&self, text: &str, rgb: u32) {
        let d = self.themes.draft.as_ref().unwrap();
        assert!(d.chooser.is_some());
        assert_eq!(d.input, text);
        assert_eq!(d.value.colors["cursor"], rgb);
    }

    pub(in super::super) fn fixture_theme(&mut self, name: &str) {
        match name {
            "settings-themes-dark" => {
                self.toggle_extended(false);
                self.choose_theme(FugueTheme::by_id("merino-light").unwrap());
                assert!(self.theme().dark);
                assert!(self.selected_theme().extended);
                let persisted = FuguePreferences::load();
                assert!(!persisted.selected_theme(false).extended);
                assert_eq!(persisted.light_theme_id, "merino-light");
            }
            "settings-themes-menu" => {
                self.themes.menu = Some(card_menu::Menu::new(
                    FugueTheme::default_light().clone(),
                    gpui::point(px(405.), px(164.)),
                    Instant::now(),
                ));
            }
            "settings-themes-chroma" | "scheme-editor-picker" => {
                self.edit_theme(FugueTheme::default_light(), true);
                let d = self.themes.draft.as_mut().unwrap();
                d.set(3, 0x0969da);
                d.open_color(3, gpui::point(px(370.), px(135.)));
                assert_eq!(d.lines[3].selected(&d.input), 0..0);
            }
            "scheme-editor-standard" => {
                self.edit_theme(FugueTheme::default_dark(), true);
                let draft = self.themes.draft.as_ref().unwrap();
                assert!(draft.preview && draft.field == 0 && !draft.expanded);
                assert!(draft.validation(&self.prefs).is_none());
            }
            "scheme-editor-extended" => {
                let draft = self.themes.draft.as_mut().unwrap();
                assert!(!draft.preview);
                if draft.value.palette_enabled == Some(false) {
                    draft.action("Extended Palette");
                }
                if draft.value.palette_generate {
                    draft.action("Automatically regenerate palette");
                }
                draft.action("Show extended palette");
                draft.set(23, 0x2468ab);
                draft.focus(23, true);
            }
            "scheme-editor-name" => {
                let d = self.themes.draft.as_mut().unwrap();
                assert!(d.pending.is_empty());
                d.focus(0, false);
            }
            "scheme-editor-last" => {
                let d = self.themes.draft.as_ref().unwrap();
                assert_eq!(d.field, 262);
                assert_eq!(d.lines.len(), 263);
            }
            "settings-themes-editor" => {
                self.edit_theme(FugueTheme::default_dark(), true);
                assert!(self.settings_sheet_visible());
                self.editor_action("Cancel");
                assert!(self.themes.draft.is_none() && self.prefs.custom_themes.is_empty());
                let query = self.search.query.clone();
                assert!(self.insert_theme_text("late"));
                assert_eq!(self.search.query, query);
                self.edit_theme(FugueTheme::default_light(), false);
            }
            "settings-themes-invalid" => {
                let d = self.themes.draft.as_ref().unwrap();
                assert_eq!(
                    d.validation(&self.prefs),
                    Some("A theme with this name already exists.")
                );
                self.editor_action("Save & Apply");
                assert!(self.prefs.custom_themes.is_empty());
            }
            "settings-themes-custom" => {
                assert!(self.themes.draft.is_none());
                assert!(!self.settings_sheet_visible());
                let custom = &self.prefs.custom_themes[0];
                assert_eq!(custom.name, "Mint");
                assert_eq!(custom.raw.colors["background"], 0xe0ffec);
                assert_eq!(self.prefs.light_theme_id, custom.id);
                assert_eq!(FuguePreferences::load().light_theme_id, custom.id);
            }
            "settings-themes-conflict" => {
                let original = self.prefs.custom_themes[0].clone();
                self.edit_theme(&original, false);
                self.insert_theme_text("Mint local");
                // Publish the record that a second editor just saved.
                let mut newer = original.raw.clone();
                newer.name = "Mint revised".into();
                self.apply_theme(newer.clone()).unwrap();
                self.editor_action("Save & Apply");
                let d = self
                    .themes
                    .draft
                    .as_ref()
                    .expect("conflicting draft stays open");
                assert_eq!(d.value.name, "Mint local");
                assert_eq!(d.validation(&self.prefs), Some("This theme changed or was removed in another window. Reopen it before saving."));
                assert_eq!(FuguePreferences::load().custom_themes[0].raw, newer);
            }
            "settings-terminal" => {
                if let Some(custom) = self.prefs.custom_themes.first().cloned() {
                    self.remove_theme(&custom.id);
                    assert_eq!(self.prefs.light_theme_id, "lavender-postcard");
                    self.toggle_extended(false);
                    assert!(self.selected_theme().extended);
                }
            }
            _ => {}
        }
    }
}
#[test]
fn standard_palette_is_frozen_without_overrides_and_survives_visibility_changes() {
    let mut raw = FugueTheme::default_light().raw.clone();
    raw.palette_enabled = None;
    raw.palette_generate = false;
    raw.palette_base = None;
    raw.palette_overrides.clear();
    let standard = FugueTheme::from(raw.clone());
    let color = hex(standard.ansi_256(16));
    let override_color = color ^ 0xffffff;
    raw.palette_overrides.insert(16, override_color);
    let mut d = Draft::new(&FugueTheme::from(raw), true);
    assert_eq!(d.value.palette_enabled, Some(true));
    let base = d.value.palette_base.as_ref().unwrap();
    assert_eq!(base.len(), 240);
    for i in 16..=255 {
        assert_eq!(base[&i], hex(standard.ansi_256(i)));
    }
    let first = |d: &Draft| d.color(23, &FugueTheme::from(d.value.clone()));
    assert_eq!(first(&d), override_color);
    d.action("Extended Palette");
    d.action("Extended Palette");
    assert_eq!(d.value, d.initial);
    d.action("Reset Overrides");
    assert_eq!(first(&d), color);
    d.action("Revert…");
    assert_eq!(first(&d), override_color);
}

#[test]
fn theme_draft_validation_overrides_freeze_and_revert() {
    let mut d = Draft::new(FugueTheme::default_light(), false);
    let prefs = FuguePreferences::default();
    d.focus(1, false);
    d.insert("#12");
    assert!(d.validation(&prefs).is_some());
    d.insert("3456");
    assert_eq!(d.value.appearance, "dark");
    assert!(d.validation(&prefs).is_none());
    d.action("Revert…");
    assert_eq!(d.value.appearance, "light");
    d.value.palette_generate = true;
    d.action("Automatically regenerate palette");
    let frozen = d.value.palette_base.clone().unwrap();
    assert_eq!(frozen.len(), 240);
    d.set(1, 0x000000);
    assert_eq!(d.value.palette_base.as_ref().unwrap(), &frozen);
    d.action("Regenerate Palette");
    assert_ne!(d.value.palette_base.as_ref().unwrap(), &frozen);
    d.set(23, 0x0000ff);
    assert_eq!(
        hex(FugueTheme::from(d.value.clone()).ansi_256(16)),
        0x0000ff
    );
    d.action("Reset Overrides");
    assert!(d.value.palette_overrides.is_empty());
    d.action("Revert…");
    assert_eq!(d.initial, d.value);
}

#[test]
fn stale_edits_are_rejected_after_a_change_or_removal_but_not_a_selection_change() {
    let mut prefs = FuguePreferences::default();
    let mut first = Draft::new(FugueTheme::default_light(), true);
    first.insert("Local theme");
    let stored = prefs.store_theme(first.value).unwrap();
    let mut second = Draft::new(&stored, false);
    second.insert("My draft");
    prefs.light_extended_palette = !prefs.light_extended_palette;
    assert_eq!(second.validation(&prefs), None);
    let mut revised = stored.raw.clone();
    revised.ansi[4] ^= 1;
    prefs.store_theme(revised.clone()).unwrap();
    let conflict =
        Some("This theme changed or was removed in another window. Reopen it before saving.");
    assert_eq!(second.validation(&prefs), conflict);
    second.action("Revert…");
    assert_eq!(second.validation(&prefs), conflict);
    assert_eq!(prefs.custom_themes[0].raw, revised);
    let fresh = Draft::new(&prefs.custom_themes[0], false);
    assert_eq!(fresh.validation(&prefs), None);
    prefs.custom_themes.clear();
    assert_eq!(fresh.validation(&prefs), conflict);
}

#[test]
fn theme_names_compare_unicode_equivalents_and_limit_grapheme_clusters() {
    let mut prefs = FuguePreferences::default();
    let mut original = Draft::new(FugueTheme::default_light(), true);
    original.insert("Café extra");
    prefs.store_theme(original.value).unwrap();
    let mut copy = Draft::new(FugueTheme::default_dark(), true);
    copy.insert("  CAFE\u{301} EXTRA  ");
    assert_eq!(
        copy.validation(&prefs),
        Some("A theme with this name already exists.")
    );
    copy.focus(0, false);
    copy.insert(&"e\u{301}".repeat(255));
    assert_eq!(copy.validation(&prefs), None);
    copy.insert("x");
    assert_eq!(
        copy.validation(&prefs),
        Some("Use a single-line theme name of at most 255 characters.")
    );
}

#[test]
fn theme_line_selection_composition_and_palette_focus() {
    let mut d = Draft::new(FugueTheme::default_light(), false);
    d.insert("Mint茶");
    d.lines[0].move_key(&d.input, "left", false, false);
    d.insert("色");
    assert_eq!(d.value.name, "Mint色茶");
    d.lines[0].mark(&d.input, None, "拼", Some(1..1));
    assert_eq!(d.lines[0].marked(&d.input), Some(5..6));
    assert_eq!(d.value.name, "Mint色茶");
    d.lines[0].blur();
    d.advance(false);
    d.insert(" 123456");
    assert!(d.pending.contains_key(&1));
    d.lines[1].move_key(&d.input, "home", false, false);
    d.lines[1].delete(&mut d.input, false, false, false);
    d.changed();
    assert_eq!(d.value.colors["background"], 0x123456);
    assert!(d.pending.is_empty());
    d.value.palette_enabled = Some(true);
    d.action("Show extended palette");
    d.focus(0, false);
    d.advance(true);
    assert_eq!(d.field, 262);
    d.insert("?");
    d.action("Hide extended palette");
    assert_eq!(d.field, 0);
    assert!(d.pending.is_empty());
    assert_eq!(d.lines.len(), 23);
}

#[test]
fn swatch_swaps_use_the_original_palette_and_stay_inside_one_editor() {
    let mut d = Draft::new(FugueTheme::default_light(), false);
    let mut other = Draft::new(FugueTheme::default_light(), false);
    d.value.palette_enabled = Some(true);
    d.action("Show extended palette");
    let original = d.value.colors["background"];
    let before = d.color(23, &d.value.clone().into());
    let swatch = Swatch {
        token: Rc::downgrade(&d.token),
        index: 1,
        color: rgb(original).into(),
    };
    assert!(!d.swap(&swatch, 1));
    assert!(!other.swap(&swatch, 2));
    assert!(d.swap(&swatch, 23));
    assert_eq!(d.value.colors["background"], before);
    assert_eq!(d.value.palette_overrides[&16], original);
}

#[test]
fn interrupted_swatch_cannot_swap_after_the_alert_closes() {
    let draft = Draft::new(FugueTheme::default_dark(), true);
    let source = Swatch {
        token: Rc::downgrade(&draft.token),
        index: 1,
        color: rgb(draft.value.colors["background"]).into(),
    };
    let mut picker = Picker::default();
    picker.present(draft, Instant::now());
    picker.interrupt_color_drag();
    assert!(source.token.upgrade().is_none());
    let draft = picker.draft.as_mut().unwrap();
    let before = draft.value.clone();
    assert!(!draft.swap(&source, 2));
    assert!(draft.value == before);
    let fresh = Swatch { token: Rc::downgrade(&draft.token), ..source };
    assert!(draft.swap(&fresh, 2));
}
