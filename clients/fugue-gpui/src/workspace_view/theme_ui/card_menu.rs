//! Single-command context menu shared by built-in and imported theme cards.
use super::*;
use std::{cell::Cell, rc::Rc};

const WIDTH: f32 = 132.;
const HEIGHT: f32 = 38.;
const PAD: f32 = 6.;
type P = Point<Pixels>;

struct Press {
    button: MouseButton,
    opening: bool,
    live: Option<Rc<Cell<bool>>>,
}

pub(super) struct Menu {
    theme: FugueTheme,
    anchor: P,
    pointer: P,
    selected: bool,
    press: Option<Press>,
    search: settings_picker::Tracking,
    fade: menu_motion::Fade,
    closing: bool,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Action {
    Stay,
    Dismiss,
    Edit,
}

impl Menu {
    pub(super) fn new(theme: FugueTheme, anchor: P, now: Instant) -> Self {
        let mut fade = menu_motion::Fade::default();
        fade.transition(now);
        Self {
            theme,
            anchor,
            pointer: anchor,
            selected: false,
            press: None,
            search: Default::default(),
            fade,
            closing: false,
        }
    }

    fn title(&self) -> &'static str {
        if self.theme.id.starts_with("custom-") { "Edit…" } else { "Customize…" }
    }

    fn current(&self, custom: &[FugueTheme]) -> bool {
        !self.theme.id.starts_with("custom-")
            || custom.iter().any(|v| v.id == self.theme.id && v.raw == self.theme.raw)
    }

    fn origin(&self, limit: P) -> P {
        gpui::point(self.anchor.x.min(limit.x).max(px(6.)), self.anchor.y.min(limit.y).max(px(6.)))
    }

    fn inside(&self, point: P, limit: P) -> bool {
        let p = point - self.origin(limit);
        p.x >= px(PAD) && p.x < px(WIDTH - PAD) && p.y >= px(PAD) && p.y < px(HEIGHT - PAD)
    }

    fn cancelled(&self) -> bool {
        self.press.as_ref().and_then(|p| p.live.as_ref()).is_some_and(|live| !live.get())
    }

    fn arm(&mut self, button: MouseButton, opening: bool, w: &Window, cx: &mut gpui::App) {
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

    fn release(&mut self, button: MouseButton, point: P, limit: P) -> Action {
        if self.cancelled() {
            return Action::Dismiss;
        }
        let Some(press) = self.press.take_if(|p| p.button == button) else {
            return Action::Stay;
        };
        let delta = point - self.anchor;
        if press.opening && f32::from(delta.x).hypot(f32::from(delta.y)) <= 4. {
            return Action::Stay;
        }
        if self.inside(point, limit) { Action::Edit } else { Action::Dismiss }
    }

    fn key(&mut self, key: &gpui::Keystroke, title: &str, now: Instant) -> Action {
        if self.cancelled() { return Action::Dismiss; }
        self.press = None;
        match key.key.as_str() {
            "escape" => return Action::Dismiss,
            "up" | "down" | "home" | "end" => self.selected = true,
            "enter" | "return" | "space" if !key.modifiers.modified() => {
                if self.selected { return Action::Edit; }
            }
            _ if !key.modifiers.control && !key.modifiers.alt && !key.modifiers.platform => {
                let s = key.key_char.as_deref().unwrap_or(&key.key);
                if s.chars().count() == 1 && self.search.select_prefix(s, None, &[title], now).is_some() {
                    self.selected = true;
                }
            }
            _ => {}
        }
        Action::Stay
    }
}

impl Picker {
    pub(in crate::workspace_view) fn menu_visible(&self) -> bool {
        self.menu.as_ref().is_some_and(|m| !m.closing)
    }

    pub(in crate::workspace_view) fn cancel_menu(&mut self) {
        self.menu = None;
    }
}

impl FugueWorkspace {
    pub(super) fn open_theme_menu(&mut self, theme: FugueTheme, at: P, w: &Window, cx: &mut Context<Self>) {
        let mut menu = Menu::new(theme, at, Instant::now());
        menu.arm(MouseButton::Right, true, w, cx);
        self.themes.menu = Some(menu);
    }

    pub(super) fn prepare_theme_menu(&mut self, w: &Window, now: Instant, motion: bool) {
        let Some(menu) = &mut self.themes.menu else { return };
        if !w.is_window_active() || self.imports.alert(true) || !menu.current(&self.prefs.custom_themes) {
            self.themes.menu = None;
            return;
        }
        if menu.cancelled() {
            menu.press = None;
            menu.closing = true;
            menu.fade.transition(now);
        }
        if menu.fade.tick(now, !menu.closing, motion) {
            w.request_animation_frame();
        } else if menu.closing {
            self.themes.menu = None;
        }
    }

    fn apply_theme_menu(&mut self, action: Action, cx: &mut Context<Self>) {
        let Some(menu) = self.themes.menu.as_mut().filter(|m| !m.closing) else { return };
        match action {
            Action::Stay => {}
            Action::Edit if !self.imports.alert(true) && self.settings_page == SettingsTab::Themes
                && menu.current(&self.prefs.custom_themes) => {
                let theme = menu.theme.clone();
                self.edit_theme(&theme, false);
            }
            _ => {
                menu.press = None;
                menu.closing = true;
                menu.fade.transition(Instant::now());
            }
        }
        cx.notify();
    }

    pub(super) fn theme_menu_key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        let Some(menu) = self.themes.menu.as_mut().filter(|m| !m.closing) else { return false };
        let label = self.prefs.language.text(menu.title());
        let action = menu.key(key, label, Instant::now());
        self.apply_theme_menu(action, cx);
        true
    }

    // Register on the page before the opening click so a quick right-up
    // or drag ending before the first popup paint still belongs to it.
    pub(super) fn theme_menu_events(&self, cx: &Context<Self>) -> impl IntoElement {
        let down = cx.listener(|v, e: &MouseDownEvent, w, cx| {
            let limit = v.settings_split.popover_limit(WIDTH, HEIGHT);
            let Some(m) = v.themes.menu.as_mut().filter(|m| !m.closing) else { return };
            cx.stop_propagation();
            if m.cancelled() || !m.inside(e.position, limit) || !matches!(e.button, MouseButton::Left | MouseButton::Right) {
                v.apply_theme_menu(Action::Dismiss, cx);
            } else {
                m.pointer = e.position;
                m.selected = true;
                m.arm(e.button, false, w, cx);
                cx.notify();
            }
        });
        let moved = cx.listener(|v, e: &MouseMoveEvent, _, cx| {
            let limit = v.settings_split.popover_limit(WIDTH, HEIGHT);
            let Some(m) = v.themes.menu.as_mut().filter(|m| !m.closing) else { return };
            cx.stop_propagation();
            if m.pointer == e.position { return; }
            m.pointer = e.position;
            m.search = Default::default();
            let selected = m.inside(e.position, limit);
            if m.selected != selected {
                m.selected = selected;
                cx.notify();
            }
        });
        let up = cx.listener(|v, e: &MouseUpEvent, w, cx| {
            let limit = v.settings_split.popover_limit(WIDTH, HEIGHT);
            let Some(m) = v.themes.menu.as_mut().filter(|m| !m.closing) else { return };
            cx.stop_propagation();
            let action = if w.is_window_active() { m.release(e.button, e.position, limit) } else { Action::Dismiss };
            v.apply_theme_menu(action, cx);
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

    pub(super) fn theme_card_menu(&self) -> Option<gpui::AnyElement> {
        let menu = self.themes.menu.as_ref()?;
        let origin = menu.origin(self.settings_split.popover_limit(WIDTH, HEIGHT));
        let t = self.theme();
        Some(div().absolute().inset_0().when(!menu.closing, |d| d.occlude()).child(
            div().id("theme-customize").absolute().left(origin.x).top(origin.y)
                .w(px(WIDTH)).h(px(HEIGHT)).border_1().p(px(PAD - 1.))
                .rounded(px(12.)).border_color(t.fg_alpha(0.12))
                .bg(t.palette_surface()).shadow(t.palette_shadow()).opacity(menu.fade.alpha)
                .child(div().size_full().flex().items_center().px(px(9.)).rounded(px(6.))
                    .text_size(px(13.)).text_color(t.foreground)
                    .when(menu.selected, |d| d.bg(t.accent_solid).text_color(t.accent_on_solid))
                    .child(self.tr(menu.title())))
        ).into_any_element())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    fn at(x: f32, y: f32) -> P {
        gpui::point(px(x), px(y))
    }

    fn menu() -> Menu {
        Menu::new(FugueTheme::default_light().clone(), at(405., 164.), Instant::now())
    }

    fn press(menu: &mut Menu, button: MouseButton, opening: bool) -> Rc<Cell<bool>> {
        let live = Rc::new(Cell::new(true));
        menu.press = Some(Press { button, opening, live: Some(live.clone()) });
        live
    }

    #[test]
    fn right_click_opens_and_only_a_matching_drag_release_can_select() {
        let mut m = menu();
        let limit = at(598., 524.);
        let row = at(462., 182.);
        press(&mut m, MouseButton::Right, true);
        assert_eq!(m.release(MouseButton::Left, row, limit), Action::Stay);
        assert_eq!(m.release(MouseButton::Right, at(406., 166.), limit), Action::Stay);
        assert_eq!(m.release(MouseButton::Right, row, limit), Action::Stay);
        press(&mut m, MouseButton::Right, true);
        assert_eq!(m.release(MouseButton::Right, row, limit), Action::Edit);
        press(&mut m, MouseButton::Left, false);
        assert_eq!(m.release(MouseButton::Left, at(407., 172.), limit), Action::Dismiss);
        press(&mut m, MouseButton::Left, false);
        assert_eq!(m.release(MouseButton::Left, row, limit), Action::Edit);
    }

    #[test]
    fn menu_clamped_near_edges_does_not_consume_a_stationary_right_up() {
        let mut m = menu();
        let limit = at(598., 524.);
        let point = at(683., 545.);
        m.anchor = point;
        assert!(m.inside(point, limit));
        press(&mut m, MouseButton::Right, true);
        assert_eq!(m.release(MouseButton::Right, point, limit), Action::Stay);
        let live = press(&mut m, MouseButton::Left, false);
        live.set(false);
        assert_eq!(m.release(MouseButton::Left, point, limit), Action::Dismiss);
    }

    #[test]
    fn menu_keyboard_and_release_do_not_both_open_the_editor() {
        let mut m = menu();
        let now = Instant::now();
        let key = |m: &mut Menu, s| m.key(&gpui::Keystroke::parse(s).unwrap(), "Customize…", now);
        assert_eq!(key(&mut m, "enter"), Action::Stay);
        press(&mut m, MouseButton::Right, true);
        assert_eq!(key(&mut m, "down"), Action::Stay);
        assert!(m.selected);
        assert_eq!(m.release(MouseButton::Right, at(444., 178.), at(598., 524.)), Action::Stay);
        assert_eq!(key(&mut m, "ctrl-w"), Action::Stay);
        assert_eq!(key(&mut m, "ctrl-enter"), Action::Stay);
        assert_eq!(key(&mut m, "enter"), Action::Edit);
        m.selected = false;
        assert_eq!(key(&mut m, "c"), Action::Stay);
        assert!(m.selected);
        assert_eq!(key(&mut m, "escape"), Action::Dismiss);
    }

    #[test]
    fn custom_menu_requires_the_same_saved_theme() {
        let mut m = menu();
        assert_eq!(m.title(), "Customize…");
        let mut raw = m.theme.raw.clone();
        raw.id = "custom-imported".into();
        m.theme = raw.clone().into();
        assert_eq!(m.title(), "Edit…");
        assert!(m.current(&[raw.clone().into()]));
        assert!(!m.current(&[]));
        raw.name.push('2');
        assert!(!m.current(&[raw.into()]));
    }

    #[test]
    fn dismissing_mid_fade_keeps_the_painted_alpha_and_off_finishes_immediately() {
        let now = Instant::now();
        let mut m = Menu::new(FugueTheme::default_light().clone(), at(0., 0.), now);
        let halfway = now + Duration::from_millis(50);
        assert!(m.fade.tick(halfway, true, true));
        let alpha = m.fade.alpha;
        assert!(alpha > 0. && alpha < 1.);
        m.fade.transition(halfway);
        assert!(m.fade.tick(halfway, false, true));
        assert_eq!(m.fade.alpha, alpha);
        assert!(!m.fade.tick(halfway, false, false));
        assert_eq!(m.fade.alpha, 0.);
    }
}
