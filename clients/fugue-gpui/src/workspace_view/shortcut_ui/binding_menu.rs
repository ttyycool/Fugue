use super::*;
use gpui::{Bounds, Pixels, Point};
use std::{cell::Cell, rc::Rc, time::Instant};

type P = Point<Pixels>;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Item {
    Change,
    Add,
    Reset,
    CopyPath,
    CopyLua,
    ResetAll,
}

impl Item {
    fn label(self) -> &'static str {
        match self {
            Self::Change => "Change Shortcut…",
            Self::Add => "Add Shortcut…",
            Self::Reset => "Reset to Default",
            Self::CopyPath => "Copy Configuration File Path",
            Self::CopyLua => "Copy Shortcuts as Lua",
            Self::ResetAll => "Reset All…",
        }
    }
}

#[derive(Debug, PartialEq)]
enum Outcome {
    Stay,
    Dismiss,
    Choose(Item),
}

struct Press {
    button: MouseButton,
    opening: bool,
    live: Option<Rc<Cell<bool>>>,
}

pub(super) struct Menu {
    at: P,
    target: Option<(Recording, Option<usize>)>,
    baseline: Bindings,
    help: Option<String>,
    selected: Option<Item>,
    pointer: P,
    press: Option<Press>,
    search: settings_picker::Tracking,
    // Row 3 is the panel, including disabled rows, help and separators.
    bounds: Rc<Cell<[Option<Bounds<Pixels>>; 4]>>,
    deferred_up: Option<P>,
    deferred_hover: bool,
    fade: menu_motion::Fade,
    pub(super) closing: bool,
}

pub(super) const MAX_RECORDED: usize = 16;

pub(super) fn can_add(action: Recording, bindings: &Bindings) -> bool {
    action.can_record(bindings)
        && action.recorded_count(bindings) < MAX_RECORDED
        && (!matches!(action, Recording::BuiltIn(a) if a.command == AppCommand::ToggleVisibility)
            || action.keys(bindings).is_empty())
}

fn reset_help(action: Recording, b: &Bindings, lang: Language) -> String {
    let defaults = b.reset_all();
    let title = action.title(b, lang);
    let current = action.keys(b);
    let keys = |target: Recording, transferred: bool| {
        let remaining = target.keys(b);
        target
            .keys(&defaults)
            .into_iter()
            .filter(|key| !remaining.contains(key) && (!transferred || current.contains(key)))
            .map(label)
            .collect::<Vec<_>>()
            .join(", ")
    };
    let mut result = if lang.is_chinese() {
        format!("移除为“{title}”录制的快捷键。")
    } else {
        format!("Remove the shortcuts recorded here for {title}.")
    };
    let restored = keys(action, false);
    if !restored.is_empty() {
        if lang.is_chinese() {
            result.push_str(&format!("恢复 {restored}。"));
        } else {
            result.push_str(&format!(" Restore {restored}."));
        }
    }
    // Resetting one action leaves keys taken from a different action unbound.
    for other in b.settings_actions("", lang) {
        if other == action || !other.custom(b) {
            continue;
        }
        let lost = keys(other, true);
        if lost.is_empty() {
            continue;
        }
        let name = other.title(b, lang);
        if lang.is_chinese() {
            result.push_str(&format!("要让“{name}”重新使用 {lost}，还需重置该命令。"));
        } else {
            result.push_str(&format!(" Reset {name} separately to restore {lost}."));
        }
    }
    result
}

impl Menu {
    fn new(
        at: P,
        target: Option<(Recording, Option<usize>)>,
        baseline: Bindings,
        lang: Language,
    ) -> Self {
        let help = target.and_then(|(action, _)| {
            action.custom(&baseline).then(|| reset_help(action, &baseline, lang))
        });
        let mut fade = menu_motion::Fade::default();
        fade.transition(Instant::now());
        Self {
            at, target, baseline, help, selected: None, pointer: at,
            press: None, search: Default::default(), bounds: Default::default(),
            deferred_up: None, deferred_hover: false, fade, closing: false,
        }
    }

    fn items(&self) -> [Item; 3] {
        if self.target.is_some() {
            [Item::Change, Item::Add, Item::Reset]
        } else {
            [Item::CopyPath, Item::CopyLua, Item::ResetAll]
        }
    }

    fn enabled(&self, item: Item) -> bool {
        match item {
            Item::Change => self.target.is_some_and(|(a, _)| a.can_record(&self.baseline)),
            Item::Add => self.target.is_some_and(|(a, _)| can_add(a, &self.baseline)),
            Item::Reset => self.help.is_some(),
            Item::CopyPath => true,
            Item::CopyLua | Item::ResetAll => self.baseline.changes() > 0,
        }
    }

    fn step(&mut self, backwards: bool) {
        let items = self.items();
        let n = items.len();
        let start = items.iter().position(|&item| Some(item) == self.selected)
            .unwrap_or(if backwards { 0 } else { n - 1 });
        self.selected = (1..=n).map(|i| {
            items[if backwards { start + n - i } else { start + i } % n]
        }).find(|&item| self.enabled(item));
    }

    fn key(&mut self, key: &gpui::Keystroke, held: bool, lang: Language, now: Instant) -> Outcome {
        self.press = None;
        self.deferred_up = None;
        self.deferred_hover = false;
        if key.modifiers.control || key.modifiers.alt || key.modifiers.platform {
            return Outcome::Stay;
        }
        match key.key.as_str() {
            "escape" => return Outcome::Dismiss,
            "home" | "end" | "up" | "down" => {
                self.search = Default::default();
                if matches!(key.key.as_str(), "home" | "end") {
                    self.selected = None;
                }
                self.step(matches!(key.key.as_str(), "up" | "end"));
            }
            "enter" | "return" | "space" => {
                if !held && !key.modifiers.modified() {
                    return self.selected.map_or(Outcome::Stay, Outcome::Choose);
                }
            }
            _ => {
                let text = key.key_char.as_deref().unwrap_or(&key.key);
                if text.chars().count() == 1 {
                    let rows = self.items();
                    let names = rows.map(|item| if self.enabled(item) { lang.text(item.label()) } else { "" });
                    let from = rows.iter().position(|&item| Some(item) == self.selected);
                    if let Some(i) = self.search.select_prefix(text, from, &names, now) {
                        self.selected = Some(rows[i]);
                    }
                }
            }
        }
        Outcome::Stay
    }

    // Measure the anchored panel, not the original click. A wrapped reset
    // explanation changes the height and can shift the whole menu upward.
    fn measure(&self, index: usize) -> impl IntoElement {
        let bounds = self.bounds.clone();
        gpui::canvas(move |rect, _, _| {
            let mut rows = bounds.get();
            rows[index] = Some(rect);
            bounds.set(rows);
        }, |_, _, _, _| {}).absolute().inset_0()
    }

    fn hit(&self, at: P) -> Option<Item> {
        let bounds = self.bounds.get();
        let i = bounds[..3].iter().position(|rect| rect.is_some_and(|r| r.contains(&at)))?;
        let item = self.items()[i];
        self.enabled(item).then_some(item)
    }

    fn inside(&self, at: P) -> bool {
        self.bounds.get()[3].is_some_and(|b| b.contains(&at))
    }

    fn cancelled(&self) -> bool {
        self.press.as_ref().and_then(|p| p.live.as_ref()).is_some_and(|live| !live.get())
    }

    fn arm(&mut self, button: MouseButton, opening: bool, w: &Window, cx: &mut gpui::App) {
        self.deferred_up = None;
        self.deferred_hover = false;
        self.search = Default::default();
        let mut press = Press { button, opening, live: None };
        #[cfg(windows)]
        if let Some(hwnd) = crate::app_icon::native::hwnd(w) {
            if let Some(cancelled) = crate::chrome::capture_buttons(hwnd, button, &mut press.live) {
                let handle = w.window_handle();
                cx.spawn(async move |cx| {
                    if cancelled.await.is_ok() {
                        let _ = handle.update(cx, |_, w, _| w.refresh());
                    }
                }).detach();
            }
        }
        self.press = Some(press);
    }

    fn resolve(&mut self, at: P) -> Outcome {
        if self.bounds.get()[3].is_none() {
            // Right-down, a drag and right-up can all precede first paint.
            self.deferred_up = Some(at);
            return Outcome::Stay;
        }
        self.selected = self.hit(at);
        if let Some(item) = self.selected {
            Outcome::Choose(item)
        } else if self.inside(at) {
            Outcome::Stay
        } else {
            Outcome::Dismiss
        }
    }

    fn release(&mut self, button: MouseButton, at: P) -> Outcome {
        if self.cancelled() {
            return Outcome::Dismiss;
        }
        let Some(press) = self.press.take_if(|p| p.button == button) else {
            return Outcome::Stay;
        };
        self.pointer = at;
        self.deferred_hover = false;
        let delta = at - self.at;
        if press.opening && f32::from(delta.x).hypot(f32::from(delta.y)) <= 4. {
            return Outcome::Stay;
        }
        self.resolve(at)
    }
}

impl Editor {
    pub(in crate::workspace_view) fn menu_visible(&self) -> bool {
        self.menu.as_ref().is_some_and(|m| !m.closing)
    }

    pub(super) fn configuration_open(&self) -> bool {
        self.menu.as_ref().is_some_and(|m| !m.closing && m.target.is_none())
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn selected_option(&self) -> Option<usize> {
        let menu = self.menu.as_ref().filter(|m| !m.closing && m.target.is_none())?;
        menu.items().iter().position(|&item| Some(item) == menu.selected)
    }
}

impl FugueWorkspace {
    pub(super) fn open_shortcut_menu(
        &mut self, target: Option<(Recording, Option<usize>)>, e: &MouseDownEvent,
        w: &Window, cx: &mut Context<Self>,
    ) {
        cx.stop_propagation();
        if self.settings_page != SettingsTab::Shortcuts || self.settings_sheet_visible() {
            return;
        }
        self.settings_editor.cancel();
        self.switches.pressed.cancel();
        let mut menu = Menu::new(e.position, target, self.prefs.shortcuts.clone(), self.prefs.language);
        menu.arm(e.button, true, w, cx);
        self.settings_editor.menu = Some(menu);
        cx.notify();
    }

    fn handle_shortcut_menu(&mut self, outcome: Outcome, cx: &mut Context<Self>) {
        cx.notify();
        if outcome == Outcome::Stay {
            return;
        }
        let Some(mut menu) = self.settings_editor.menu.take() else { return };
        menu.press = None;
        menu.deferred_up = None;
        if self.settings_page != SettingsTab::Shortcuts || self.settings_sheet_visible()
            || menu.baseline != self.prefs.shortcuts
        {
            return;
        }
        menu.closing = true;
        menu.fade.transition(Instant::now());
        if let Outcome::Choose(item) = outcome {
            if !menu.enabled(item) { return; }
            if let Some((action, index)) = menu.target {
                self.begin_binding(false, action, if item == Item::Add { None } else { index });
                if item == Item::Reset {
                    self.edit_binding(false, Edit::Reset, false, cx);
                }
            } else {
                match item {
                    Item::CopyPath => self.copy_config_path(cx),
                    Item::CopyLua => cx.write_to_clipboard(ClipboardItem::new_string(menu.baseline.export_lua())),
                    Item::ResetAll => {
                        self.settings_editor.reset = true;
                        self.show_shortcut_alert();
                    }
                    _ => return,
                }
            }
        }
        if !self.shortcut_alert_visible() {
            self.settings_editor.menu = Some(menu);
        }
    }

    pub(super) fn binding_menu_key(&mut self, ev: &KeyDownEvent, cx: &mut Context<Self>) {
        let Some(menu) = self.settings_editor.menu.as_mut().filter(|m| !m.closing) else { return };
        let outcome = if menu.cancelled() {
            Outcome::Dismiss
        } else {
            menu.key(&ev.keystroke, ev.is_held, self.prefs.language, Instant::now())
        };
        self.handle_shortcut_menu(outcome, cx);
    }

    pub(in crate::workspace_view) fn prepare_shortcut_menu(&mut self, w: &Window, cx: &mut Context<Self>) {
        let editor = &mut self.settings_editor;
        let Some(m) = editor.menu.as_mut() else { return };
        if !w.is_window_active() || self.settings_page != SettingsTab::Shortcuts || self.imports.alert(true)
            || (!m.closing && m.baseline != self.prefs.shortcuts)
        {
            editor.menu = None;
            return;
        }
        if m.cancelled() {
            m.closing = true;
            m.press = None;
            m.fade.transition(Instant::now());
        }
        if !m.closing {
            if m.deferred_hover {
                if m.bounds.get()[3].is_some() {
                    m.selected = m.hit(m.pointer);
                    m.deferred_hover = false;
                } else {
                    w.request_animation_frame();
                }
            }
            if let Some(at) = m.deferred_up.take() {
                if m.bounds.get()[3].is_none() {
                    w.request_animation_frame();
                    m.deferred_up = Some(at);
                } else {
                    let result = m.resolve(at);
                    self.handle_shortcut_menu(result, cx);
                    return;
                }
            }
        }
        let motion = self.prefs.motion != Motion::Off && !crate::config::reduce_motion();
        if m.fade.tick(Instant::now(), !m.closing, motion) {
            w.request_animation_frame();
        } else if m.closing {
            editor.menu = None;
        }
    }

    // Registered before an opening press so mouse-up is observed even when
    // the popup has not painted or the pointer leaves the Settings HWND.
    pub(in crate::workspace_view) fn shortcut_menu_events(&self, cx: &Context<Self>) -> impl IntoElement {
        let down = cx.listener(|v, e: &MouseDownEvent, w, cx| {
            let Some(m) = v.settings_editor.menu.as_mut().filter(|m| !m.closing) else { return };
            cx.stop_propagation();
            if m.cancelled() || !m.inside(e.position) || !matches!(e.button, MouseButton::Left | MouseButton::Right) {
                v.handle_shortcut_menu(Outcome::Dismiss, cx);
            } else {
                m.pointer = e.position;
                m.selected = m.hit(e.position);
                m.arm(e.button, false, w, cx);
                cx.notify();
            }
        });
        let moved = cx.listener(|v, e: &MouseMoveEvent, _, cx| {
            let Some(m) = v.settings_editor.menu.as_mut().filter(|m| !m.closing) else { return };
            cx.stop_propagation();
            if m.pointer == e.position { return; }
            m.pointer = e.position;
            m.search = Default::default();
            if m.bounds.get()[3].is_none() {
                m.deferred_hover = true;
                cx.notify();
                return;
            }
            let selected = m.hit(e.position);
            if selected != m.selected {
                m.selected = selected;
                cx.notify();
            }
        });
        let up = cx.listener(|v, e: &MouseUpEvent, w, cx| {
            let Some(m) = v.settings_editor.menu.as_mut().filter(|m| !m.closing) else { return };
            cx.stop_propagation();
            let result = if w.is_window_active() { m.release(e.button, e.position) } else { Outcome::Dismiss };
            v.handle_shortcut_menu(result, cx);
        });
        gpui::canvas(|_, _, _| (), move |_, _, w, _| {
            w.on_mouse_event(move |e: &MouseDownEvent, phase, w, cx| {
                if phase.capture() { down(e, w, cx); }
            });
            w.on_mouse_event(move |e: &MouseMoveEvent, phase, w, cx| {
                if phase.capture() { moved(e, w, cx); }
            });
            w.on_mouse_event(move |e: &MouseUpEvent, phase, w, cx| {
                if phase.capture() { up(e, w, cx); }
            });
        }).absolute().inset_0()
    }

    pub(in crate::workspace_view) fn shortcut_popover(&self) -> Option<gpui::AnyElement> {
        let menu = self.settings_editor.menu.as_ref()?;
        let t = self.theme();
        let options = menu.target.is_none();
        let separator = || div().mx(px(8.)).my(px(4.)).h(px(1.)).bg(t.fg_alpha(0.12));
        let mut panel = div().relative()
            .w(px(if options { 254. } else if menu.help.is_some() { 284. } else { 203. }))
            .p(px(5.)).rounded(px(12.)).border_1().border_color(t.fg_alpha(0.12))
            .bg(t.palette_surface()).shadow(t.palette_shadow()).text_size(px(13.))
            .text_color(t.foreground).opacity(menu.fade.alpha)
            .child(menu.measure(3));
        if options {
            let summary = match menu.baseline.changes() {
                0 => self.tr("No GUI Overrides Yet").to_owned(),
                1 => self.tr("1 GUI Override").to_owned(),
                n => format!("{n} {}", self.tr("GUI Overrides")),
            };
            panel = panel.child(div().px(px(9.)).py(px(4.)).text_color(t.secondary)
                .text_size(px(12.)).child(summary));
        }
        for (i, item) in menu.items().into_iter().enumerate() {
            if item == Item::Reset && menu.help.is_none() {
                continue;
            }
            if matches!(item, Item::CopyPath | Item::ResetAll | Item::Add | Item::Reset) {
                panel = panel.child(separator());
            }
            let row = div().relative().h(px(26.)).px(px(9.)).flex().items_center().rounded(px(6.))
                .text_color(if menu.enabled(item) { t.foreground } else { t.tertiary })
                .when(menu.selected == Some(item), |d| d.bg(t.accent_solid).text_color(t.accent_on_solid))
                .child(menu.measure(i)).child(self.tr(item.label()));
            panel = if item == Item::Reset && !menu.closing {
                let tip = menu.help.clone().unwrap_or_default();
                panel.child(row.id("shortcut-reset-default").tooltip(move |_, cx| {
                    update_notice::detail(tip.clone(), t, cx)
                }))
            } else {
                panel.child(row)
            };
            if item == Item::Change {
                if let Some(text) = &menu.help {
                    panel = panel.child(
                        div().px(px(9.)).py(px(4.)).text_color(t.secondary)
                            .line_height(px(16.)).text_size(px(12.)).line_clamp(5)
                            .child(text.clone()).id("shortcut-reset-help")
                            .when(!menu.closing, |d| {
                                let help = text.clone();
                                d.tooltip(move |_, cx| update_notice::detail(help.clone(), t, cx))
                            }),
                    );
                }
            }
        }
        let root = div().absolute().inset_0().when(!menu.closing, |d| d.occlude());
        Some(if options {
            root.child(panel.absolute().top(px(62.)).right(px(26.)))
        } else {
            root.child(gpui::anchored().position(menu.at)
                .snap_to_window_with_margin(px(8.)).child(panel))
        }.into_any_element())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn point_at(x: f32, y: f32) -> P {
        gpui::point(px(x), px(y))
    }

    fn recorded_menu() -> Menu {
        let b = Bindings::default();
        let action = Recording::from(b.lookup("ctrl-n").unwrap());
        let moved = b.edit_recording(action, Edit::Bind(Some(0), "ctrl-t".into()));
        Menu::new(point_at(704., 533.), Some((action, Some(0))), moved, Language::English)
    }

    fn measure(menu: &Menu) {
        let rect = |x, y, w, h| Some(Bounds::new(point_at(x, y), gpui::size(px(w), px(h))));
        menu.bounds.set([
            rect(454., 384., 272., 26.),
            rect(454., 494., 272., 26.),
            rect(454., 529., 272., 26.),
            rect(448., 378., 284., 183.),
        ]);
    }

    fn press(menu: &mut Menu, button: MouseButton, opening: bool) -> Rc<Cell<bool>> {
        let live = Rc::new(Cell::new(true));
        menu.press = Some(Press { button, opening, live: Some(live.clone()) });
        live
    }

    #[test]
    fn snapped_menu_distinguishes_a_stationary_click_from_a_drag_across_the_help() {
        let mut m = recorded_menu();
        measure(&m);
        let opening = m.at;
        assert_eq!(m.hit(opening), Some(Item::Reset));
        press(&mut m, MouseButton::Right, true);
        assert_eq!(m.release(MouseButton::Right, opening), Outcome::Stay);
        assert_eq!(m.selected, None);
        press(&mut m, MouseButton::Left, false);
        assert_eq!(m.release(MouseButton::Left, point_at(503., 455.)), Outcome::Stay);
        press(&mut m, MouseButton::Right, true);
        assert_eq!(m.release(MouseButton::Left, opening), Outcome::Stay);
        assert_eq!(m.release(MouseButton::Right, point_at(510., 506.)), Outcome::Choose(Item::Add));
        press(&mut m, MouseButton::Left, false);
        assert_eq!(m.release(MouseButton::Left, point_at(340., 534.)), Outcome::Dismiss);
    }

    #[test]
    fn early_release_waits_for_layout_and_a_cancelled_capture_cannot_select() {
        let mut m = recorded_menu();
        let item = point_at(510., 398.);
        press(&mut m, MouseButton::Right, true);
        assert_eq!(m.release(MouseButton::Right, item), Outcome::Stay);
        assert_eq!(m.deferred_up, Some(item));
        measure(&m);
        let deferred = m.deferred_up.take().unwrap();
        assert_eq!(m.resolve(deferred), Outcome::Choose(Item::Change));
        let live = press(&mut m, MouseButton::Left, false);
        live.set(false);
        assert_eq!(m.release(MouseButton::Left, item), Outcome::Dismiss);
    }

    #[test]
    fn keyboard_takes_over_tracking_and_skips_disabled_configuration_commands() {
        let now = Instant::now();
        let key = |menu: &mut Menu, name: &str, held| {
            menu.key(&gpui::Keystroke::parse(name).unwrap(), held, Language::English, now)
        };
        let mut m = Menu::new(point_at(714., 26.), None, Bindings::default(), Language::English);
        assert_eq!(key(&mut m, "end", false), Outcome::Stay);
        assert_eq!(m.selected, Some(Item::CopyPath));
        key(&mut m, "r", false);
        assert_eq!(m.selected, Some(Item::CopyPath));
        m = recorded_menu();
        measure(&m);
        press(&mut m, MouseButton::Right, true);
        key(&mut m, "a", false);
        assert_eq!(m.selected, Some(Item::Add));
        assert_eq!(m.release(MouseButton::Right, point_at(510., 398.)), Outcome::Stay);
        assert_eq!(key(&mut m, "ctrl-enter", false), Outcome::Stay);
        assert_eq!(key(&mut m, "enter", true), Outcome::Stay);
        assert_eq!(key(&mut m, "space", false), Outcome::Choose(Item::Add));
    }

    #[test]
    fn reset_explains_moved_bindings_without_reassigning_them() {
        let b = Bindings::default();
        let window = Recording::from(b.lookup("ctrl-n").unwrap());
        let moved = b.edit_recording(window, Edit::Bind(Some(0), "ctrl-t".into()));
        for lang in [Language::English, Language::SimplifiedChinese] {
            let help = reset_help(window, &moved, lang);
            assert!(help.contains("Ctrl+N") && help.contains("Ctrl+T"));
            assert!(help.contains(&window.title(&b, lang)));
            assert!(help.contains(&Recording::from(b.lookup("ctrl-t").unwrap()).title(&b, lang)));
        }
        let reset = moved.edit_recording(window, Edit::Reset);
        assert_eq!(window.keys(&reset), ["ctrl-n"]);
        assert!(reset.lookup("ctrl-t").is_none());
    }

    #[test]
    fn navigation_wraps_and_skips_unavailable_actions() {
        let baseline = Bindings::default();
        let action = Recording::from(baseline.lookup("ctrl-n").unwrap());
        let mut menu = Menu::new(Default::default(), Some((action, Some(0))), baseline, Language::English);
        menu.step(true);
        assert_eq!(menu.selected, Some(Item::Add));
        menu.step(false);
        assert_eq!(menu.selected, Some(Item::Change));
        for i in 1..=MAX_RECORDED {
            assert!(can_add(action, &menu.baseline));
            menu.baseline = menu
                .baseline
                .edit_recording(action, Edit::Bind(None, format!("ctrl-alt-f{i}")));
        }
        assert_eq!(action.keys(&menu.baseline).len(), MAX_RECORDED + 1);
        assert!(!can_add(action, &menu.baseline));
        menu.help = Some(reset_help(action, &menu.baseline, Language::English));
        menu.step(false);
        assert_eq!(menu.selected, Some(Item::Reset));
        menu.step(false);
        assert_eq!(menu.selected, Some(Item::Change));
        menu.baseline = menu.baseline.edit_recording(action, Edit::Remove(0));
        assert!(!can_add(action, &menu.baseline));
        menu.baseline = menu.baseline.edit_recording(action, Edit::Remove(0));
        assert!(can_add(action, &menu.baseline));
    }
}
