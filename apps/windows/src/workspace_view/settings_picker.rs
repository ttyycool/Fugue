//! Tracking shared by Settings pop-up buttons. A click opens the menu;
//! pressing and dragging chooses on mouse-up, including across rows.
use super::*;
use std::time::{Duration, Instant};

type P = gpui::Point<Pixels>;
#[derive(Default)]
pub(super) struct Tracking {
    press: Option<Press>,
    prefix: String,
    typed: Option<Instant>,
}

#[derive(Clone, Copy)]
enum Press {
    Opening(P),
    Selecting,
}

#[derive(Debug, PartialEq)]
pub(super) enum Action {
    Select(usize),
    Accept,
    Cancel,
}

impl Tracking {
    pub fn pressed(&self) -> bool {
        self.press.is_some()
    }

    pub fn open(&mut self, point: P) {
        *self = Self {
            press: Some(Press::Opening(point)),
            ..Default::default()
        };
    }

    pub(super) fn press_row(&mut self) {
        *self = Self { press: Some(Press::Selecting), ..Default::default() };
    }

    pub(super) fn cancel_press(&mut self) {
        self.press = None;
    }

    pub fn track(&mut self, point: P) {
        if let Some(Press::Opening(start)) = self.press {
            let delta = point - start;
            if f32::from(delta.x).hypot(delta.y.into()) >= 3. {
                self.press = Some(Press::Selecting);
            }
        }
    }

    // The first up can arrive before the popup has painted. A release
    // without travel leaves a click-open menu ready for a second press.
    pub fn release(&mut self, point: P) -> bool {
        self.track(point);
        matches!(self.press.take(), Some(Press::Selecting))
    }

    pub fn key(
        &mut self,
        key: &gpui::Keystroke,
        row: usize,
        choices: &[&str],
        now: Instant,
    ) -> Action {
        self.press = None;
        let n = choices.len();
        if n == 0 {
            return Action::Cancel;
        }
        let mods = key.modifiers;
        let action = match key.key.as_str() {
            "down" => Action::Select((row + 1) % n),
            "up" => Action::Select((row + n - 1) % n),
            "home" => Action::Select(0),
            "end" => Action::Select(n - 1),
            "enter" | "space" => Action::Accept,
            _ if !mods.control && !mods.platform && !mods.alt => {
                let input = key.key_char.as_deref().unwrap_or(&key.key);
                if input.chars().count() == 1 && !input.chars().any(char::is_control) {
                    return Action::Select(self.find(input, row, choices, now));
                }
                Action::Cancel
            }
            _ => Action::Cancel,
        };
        self.prefix.clear();
        action
    }

    fn find(&mut self, input: &str, row: usize, choices: &[&str], now: Instant) -> usize {
        self.select_prefix(input, Some(row), choices, now).unwrap_or(row)
    }

    // Context menus may start without a highlighted row. Empty labels keep
    // disabled commands and separators in the geometry but out of search.
    pub(super) fn select_prefix(
        &mut self, input: &str, row: Option<usize>, choices: &[&str], now: Instant,
    ) -> Option<usize> {
        if choices.is_empty() || input.trim().is_empty() || input.chars().any(char::is_control) {
            return None;
        }
        if self
            .typed
            .is_none_or(|t| now.saturating_duration_since(t) > Duration::from_millis(850))
        {
            self.prefix.clear();
        }
        self.typed = Some(now);
        let letter = crate::language::search_key(input);
        let restart = self.prefix.is_empty() || self.prefix == letter;
        if restart {
            self.prefix.clear();
        }
        self.prefix.push_str(&letter);
        let find = |prefix: &str, next: bool| {
            let start = row.map_or(0, |i| i + usize::from(next));
            (0..choices.len())
                .map(|i| (start + i) % choices.len())
                .find(|&i| crate::language::search_key(choices[i]).starts_with(prefix))
        };
        if let Some(i) = find(&self.prefix, restart) {
            return Some(i);
        }
        self.prefix = letter;
        let result = find(&self.prefix, true);
        if result.is_none() {
            self.prefix.clear();
        }
        result
    }
}

pub(super) fn button(t: crate::theme::ThemeColors) -> gpui::Div {
    div()
        .flex()
        .items_center()
        .gap(px(12.))
        .pr(px(4.))
        .flex_shrink_0()
        .text_color(gpui::hsla(
            0.,
            0.,
            if t.dark { 1. } else { 0. },
            if t.dark { 0.91 } else { 0.85 },
        ))
}

pub(super) fn indicator(t: crate::theme::ThemeColors) -> impl IntoElement {
    div()
        .size(px(20.))
        .rounded_full()
        .bg(t.fg_alpha(0.10))
        .flex()
        .items_center()
        .justify_center()
        .child(crate::chrome::toolbar::glyph(
            "settings-picker",
            gpui::hsla(0., 0., if t.dark { 1. } else { 0. }, if t.dark { 0.91 } else { 0.85 }),
            true,
        ))
}

impl FugueWorkspace {
    pub(super) fn track_option(
        &self,
        d: gpui::Stateful<gpui::Div>,
        row: usize,
        cx: &Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        d.on_mouse_move(cx.listener(move |this, e: &MouseMoveEvent, _, cx| {
            this.interface.tracking.track(e.position);
            let changed = if let Some((_, selected, _)) = &mut this.interface.menu {
                let old = *selected;
                *selected = row;
                old != row
            } else if let Some((_, selected, _)) = &mut this.font_ui.menu {
                let old = *selected;
                *selected = row;
                old != row
            } else {
                false
            };
            if changed {
                cx.notify();
            }
        }))
        .on_mouse_down(
            MouseButton::Left,
            cx.listener(move |this, _, _, cx| {
                this.interface.tracking.press_row();
                cx.stop_propagation();
            }),
        )
        .on_mouse_up(
            MouseButton::Left,
            cx.listener(move |this, e: &MouseUpEvent, window, cx| {
                if this.interface.tracking.release(e.position) {
                    if let Some((kind, _, _)) = this.interface.menu {
                        this.set_choice(kind, row, cx);
                    } else if let Some((kind, _, _)) = this.font_ui.menu {
                        this.choose_option(kind, row, window);
                    }
                    cx.notify();
                }
                cx.stop_propagation();
            }),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn click_opens_drag_commits_and_release_is_consumed_once() {
        let p = |x, y| gpui::point(px(x), px(y));
        let mut track = Tracking::default();
        track.open(p(16., 40.));
        assert!(!track.release(p(18., 41.)));
        track.open(p(16., 40.));
        track.track(p(16., 66.));
        assert!(track.release(p(16., 40.)));
        assert!(!track.release(p(16., 40.)));
        track.open(p(16., 40.));
        assert!(track.release(p(16., 90.)));
    }
    #[test]
    fn keyboard_selection_cycles_prefixes_and_times_out() {
        let now = Instant::now();
        let labels = ["System", "Slow", "Standard", "同步", "Fast"];
        let mut x = Tracking::default();
        assert_eq!(x.find("s", 0, &labels, now), 1);
        assert_eq!(x.find("s", 1, &labels, now), 2);
        assert_eq!(x.find("Y", 2, &labels, now), 0);
        assert_eq!(x.find("同", 0, &labels, now + Duration::from_secs(1)), 3);
        assert_eq!(x.find("z", 3, &labels, now), 3);
    }
    #[test]
    fn context_menu_selects_only_live_rows_and_accepts_committed_text() {
        let mut x = Tracking::default();
        let now = Instant::now();
        let rows = ["", "Rename", "", "Reset", "Rename Again", "新建标签页", "Cafe\u{301}"];
        assert_eq!(x.select_prefix("r", None, &rows, now), Some(1));
        assert_eq!(x.select_prefix("r", Some(1), &rows, now), Some(3));
        assert_eq!(x.select_prefix("e", Some(3), &rows, now), Some(3));
        assert_eq!(x.select_prefix("n", Some(3), &rows, now), Some(4));
        assert_eq!(x.select_prefix("新建", Some(4), &rows, now), Some(5));
        assert_eq!(x.select_prefix("CAFÉ", Some(5), &rows, now), Some(6));
        assert_eq!(x.select_prefix("no match", None, &rows, now), None);
        assert_eq!(x.select_prefix("r", None, &["", ""], now), None);
        assert_eq!(x.select_prefix("r", None, &[], now), None);
    }

    #[test]
    fn keyboard_navigation_never_activates_on_mouse_release() {
        let mut x = Tracking::default();
        x.open(P::default());
        for (key, action) in [
            ("end", Action::Select(2)),
            ("home", Action::Select(0)),
            ("up", Action::Select(2)),
            ("escape", Action::Cancel),
            ("space", Action::Accept),
        ] {
            assert_eq!(
                x.key(
                    &gpui::Keystroke::parse(key).unwrap(),
                    0,
                    &["One", "Two", "Three"],
                    Instant::now()
                ),
                action
            );
            assert!(!x.release(gpui::point(px(12.), px(12.))));
        }
    }
}
