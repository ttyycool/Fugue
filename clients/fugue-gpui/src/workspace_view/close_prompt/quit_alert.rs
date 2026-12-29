//! App-wide QuitConfirmation. This is a top-level alert so it can appear when
//! every terminal is hidden, and can be reached from the taskbar.
use super::*;
use crate::theme::ThemeColors;
use gpui::{AnyWindowHandle, App, WindowHandle};

const LISTED: usize = 6;
const WIDTH: f32 = 324.;
const ROW: f32 = 17.;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum AlertKey {
    Cancel,
    Toggle,
    Activate,
}

pub(super) fn alert_key(key: &gpui::Keystroke) -> Option<AlertKey> {
    let modifiers = key.modifiers;
    match key.key.as_str() {
        "escape" => Some(AlertKey::Cancel),
        "tab" if !modifiers.control && !modifiers.alt && !modifiers.platform && !modifiers.function =>
            Some(AlertKey::Toggle),
        "left" | "right" if !modifiers.modified() => Some(AlertKey::Toggle),
        // IME changes and desktop shortcuts must not confirm a quit.
        "enter" | "space" if !modifiers.modified() => Some(AlertKey::Activate),
        _ => None,
    }
}

#[test]
fn only_plain_confirmation_keys_can_quit() {
    let action = |s: &str| alert_key(&gpui::Keystroke::parse(s).unwrap());
    for key in ["ctrl-space", "ctrl-enter", "alt-enter", "shift-enter", "ctrl-tab", "alt-left"] {
        assert_eq!(action(key), None, "{key}");
    }
    assert_eq!(action("escape"), Some(AlertKey::Cancel));
    for key in ["left", "right", "tab", "shift-tab"] {
        assert_eq!(action(key), Some(AlertKey::Toggle));
    }
    for key in ["enter", "space"] {
        assert_eq!(action(key), Some(AlertKey::Activate));
    }
}

fn height(n: usize) -> f32 {
    180. + ROW * n as f32
}

pub(super) fn details(busy: &[Program], language: Language) -> Vec<String> {
    let mut lines = busy
        .iter()
        .take(LISTED)
        .map(|p| format!("{} {}", p.name, language.text(p.reason)))
        .collect::<Vec<_>>();
    if busy.len() > LISTED {
        lines.push(
            language
                .text("and %d more")
                .replace("%d", &(busy.len() - LISTED).to_string()),
        );
    }
    lines
}

pub(in crate::workspace_view) struct Alert {
    owner: WindowHandle<FugueWorkspace>,
    previous: Option<AnyWindowHandle>,
    disabled: Vec<AnyWindowHandle>,
    focus: FocusHandle,
    theme: ThemeColors,
    language: Language,
    lines: Vec<String>,
    cancel_selected: bool,
    finishing: bool,
    buttons: settings_switch::Buttons,
    icon: crate::app_icon::WindowIcon,
    frame: crate::chrome::WindowFrame,
}

pub(in crate::workspace_view) fn handle(cx: &App) -> Option<WindowHandle<Alert>> {
    cx.windows().into_iter().find_map(|w| w.downcast::<Alert>())
}

pub(in crate::workspace_view) fn bring_forward(cx: &mut App) -> bool {
    let Some(alert) = handle(cx) else {
        return false;
    };
    cx.defer(move |cx| {
        let _ = alert.update(cx, |_, w, cx| hotkey::show(w, cx));
    });
    true
}

// EnableWindow sends synchronous activation and focus messages. Call it only
// between GPUI updates and resolve each live GPUI handle immediately before use.
#[cfg(windows)]
fn enable(window: AnyWindowHandle, enabled: bool, cx: &mut gpui::AsyncApp) -> bool {
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{EnableWindow, IsWindowEnabled};
    let Ok(Some(hwnd)) = window.update(cx, |_, w, _| crate::app_icon::native::hwnd(w)) else {
        return false;
    };
    unsafe {
        let hwnd = hwnd as _;
        if (IsWindowEnabled(hwnd) != 0) == enabled {
            return false;
        }
        EnableWindow(hwnd, enabled as i32);
        (IsWindowEnabled(hwnd) != 0) == enabled
    }
}
#[cfg(not(windows))]
fn enable(_: AnyWindowHandle, _: bool, _: &mut gpui::AsyncApp) -> bool {
    false
}

fn unlock(windows: Vec<AnyWindowHandle>, cx: &mut gpui::AsyncApp) {
    for h in windows {
        enable(h, true, cx);
    }
}

pub(super) fn show(
    ws: &FugueWorkspace,
    req: &Request,
    w: &mut Window,
    cx: &mut Context<FugueWorkspace>,
) {
    let Some(owner) = Window::window_handle(w).downcast::<FugueWorkspace>() else {
        return;
    };
    let theme = ws.theme();
    let language = ws.prefs.language;
    let lines = details(&req.busy, language);
    let previous = cx.active_window();
    let display = w.display(cx);
    let bounds = gpui::Bounds::centered(
        display.as_ref().map(|d| d.id()),
        gpui::size(px(WIDTH), px(height(lines.len()))),
        cx,
    );
    cx.defer(move |cx| {
        if bring_forward(cx) {
            return;
        }
        let Ok(entity) = owner.entity(cx) else {
            return;
        };
        if !entity
            .read(cx)
            .close_prompt
            .as_ref()
            .is_some_and(|r| r.scope == Quit)
        {
            return;
        }
        let peers = cx.windows();
        let options = gpui::WindowOptions {
            window_bounds: Some(gpui::WindowBounds::Windowed(bounds)),
            display_id: display.map(|d| d.id()),
            window_min_size: Some(gpui::size(px(WIDTH), px(height(1)))),
            titlebar: Some(gpui::TitlebarOptions {
                title: Some(language.text("Quit Fugue").to_string().into()),
                appears_transparent: true,
                ..Default::default()
            }),
            is_resizable: false,
            is_minimizable: false,
            focus: true,
            ..Default::default()
        };
        let result = cx.open_window(options, |w, cx| {
            cx.new(|cx| {
                let focus = cx.focus_handle();
                focus.focus(w);
                cx.observe_window_activation(w, |v: &mut Alert, w, cx| {
                    if !w.is_window_active() {
                        v.buttons.cancel();
                        cx.notify();
                    }
                })
                .detach();
                let weak = cx.weak_entity();
                w.on_window_should_close(cx, move |_, cx| {
                    let _ = weak.update(cx, |v: &mut Alert, cx| v.finish(false, cx));
                    false
                });
                cx.on_release(move |v: &mut Alert, cx| {
                    let windows = std::mem::take(&mut v.disabled);
                    if !windows.is_empty() {
                        cx.spawn(async move |cx| unlock(windows, cx)).detach();
                    }
                    if !v.finishing {
                        cx.defer(move |cx| {
                            let _ = owner.update(cx, |v, _, cx| {
                                v.close_prompt = None;
                                cx.notify();
                            });
                        });
                    }
                })
                .detach();
                Alert {
                    owner,
                    previous,
                    disabled: vec![],
                    focus,
                    theme,
                    language,
                    lines,
                    cancel_selected: false,
                    finishing: false,
                    buttons: Default::default(),
                    icon: Default::default(),
                    frame: Default::default(),
                }
            })
        });
        match result {
            Ok(alert) => {
                cx.spawn(async move |cx| {
                    let locked = peers
                        .into_iter()
                        .filter(|h| enable(*h, false, cx))
                        .collect::<Vec<_>>();
                    let mut locked = Some(locked);
                    let _ = alert.update(cx, |a, w, cx| {
                        if !a.finishing {
                            a.disabled = locked.take().unwrap();
                            hotkey::show(w, cx);
                        }
                    });
                    if let Some(windows) = locked {
                        unlock(windows, cx);
                    }
                })
                .detach();
            }
            Err(error) => {
                tracing::warn!("Unable to display Quit alert: {error}");
                // Keep the existing in-window confirmation available on failure.
                let _ = owner.update(cx, |ws, w, cx| {
                    if let Some(r) = ws.close_prompt.as_mut().filter(|r| r.scope == Quit) {
                        r.fallback = true;
                        hotkey::show(w, cx);
                        cx.notify();
                    }
                });
            }
        }
    });
}

impl Alert {
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn test_lines(&self) -> Vec<String> {
        self.lines.clone()
    }
    fn finish(&mut self, confirm: bool, cx: &mut Context<Self>) {
        if self.finishing {
            return;
        }
        self.buttons.cancel();
        self.finishing = true;
        let owner = self.owner;
        let Some(alert) = handle(cx) else {
            return;
        };
        let previous = self.previous;
        cx.spawn(async move |_, cx| {
            let mut accepted = false;
            let pending = owner
                .update(cx, |ws, w, cx| {
                    if !ws.close_prompt.as_ref().is_some_and(|r| r.scope == Quit) {
                        return None;
                    }
                    if confirm {
                        ws.confirm_close(w, cx);
                        accepted = ws.close_prompt.is_none();
                    } else {
                        ws.close_prompt = None;
                        cx.notify();
                    }
                    ws.close_prompt
                        .as_ref()
                        .filter(|r| r.scope == Quit)
                        .map(|r| details(&r.busy, ws.prefs.language))
                })
                .ok()
                .flatten();
            if accepted {
                return;
            }
            if let Some(lines) = pending {
                let _ = alert.update(cx, |v, w, cx| {
                    if v.lines.len() != lines.len() {
                        w.resize(gpui::size(px(WIDTH), px(height(lines.len()))));
                    }
                    v.lines = lines;
                    v.finishing = false;
                    v.cancel_selected = true;
                    cx.notify();
                });
                return;
            }
            let Ok(locked) = alert.update(cx, |v, _, _| std::mem::take(&mut v.disabled)) else {
                return;
            };
            unlock(locked, cx);
            if let Some(previous) = previous {
                let _ = previous.update(cx, |_, w, _| {
                    #[cfg(windows)]
                    if !crate::app_icon::native::hwnd(w).is_some_and(terminal_window_visible) {
                        return;
                    }
                    w.activate_window();
                });
            }
            let _ = alert.update(cx, |_, w, cx| close_native(w, cx));
        })
        .detach();
    }
    fn key(&mut self, event: &KeyDownEvent, _: &mut Window, cx: &mut Context<Self>) {
        cx.stop_propagation();
        if event.is_held || self.finishing {
            return;
        }
        self.buttons.cancel();
        cx.notify();
        match alert_key(&event.keystroke) {
            Some(AlertKey::Cancel) => self.finish(false, cx),
            Some(AlertKey::Toggle) => self.cancel_selected = !self.cancel_selected,
            Some(AlertKey::Activate) => self.finish(!self.cancel_selected, cx),
            None => {}
        }
    }
}

pub(in crate::workspace_view) fn warning() -> impl IntoElement {
    div()
        .relative()
        .size(px(64.))
        .flex_shrink_0()
        .child(
            gpui::canvas(
                |_, _, _| (),
                |r, _, w, _| {
                    let p = |x, y| r.origin + gpui::point(px(x), px(y));
                    let mut triangle = gpui::PathBuilder::fill();
                    triangle.move_to(p(26., 6.));
                    triangle.curve_to(p(36., 6.), p(31., -2.));
                    triangle.line_to(p(61., 50.));
                    triangle.curve_to(p(56., 58.), p(65., 58.));
                    triangle.line_to(p(6., 58.));
                    triangle.curve_to(p(1., 50.), p(-3., 58.));
                    triangle.close();
                    if let Ok(path) = triangle.build() {
                        w.paint_path(path, rgb(0xffbb1e));
                    }
                    for (y, h) in [(19., 20.), (43., 5.5)] {
                        w.paint_quad(
                            gpui::fill(
                                gpui::Bounds::new(p(28.25, y), gpui::size(px(5.5), px(h))),
                                rgb(0x533400),
                            )
                            .corner_radii(px(2.75)),
                        );
                    }
                },
            )
            .size_full(),
        )
        .child(
            div()
                .absolute()
                .right(px(-3.))
                .bottom(px(-2.))
                .child(gpui::img(crate::app_icon::about()).size(px(30.))),
        )
}

impl Render for Alert {
    fn render(&mut self, w: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        self.frame.sync(w, self.theme.dark);
        self.icon.sync(crate::app_icon::Choice::Bright, w, cx);
        let t = self.theme;
        let lang = self.language;
        let mut buttons = div().w_full().mt(px(18.)).flex().gap(px(10.));
        for (title, cancel) in [("Cancel", true), ("Quit Fugue", false)] {
            let selected = cancel == self.cancel_selected;
            let bg = if selected {
                rgb(if t.dark { 0x0a84ff } else { 0x007aff }).into()
            } else {
                t.fg_alpha(0.09)
            };
            let ink = if selected {
                rgb(0xffffff).into()
            } else {
                t.foreground
            };
            let held = self.buttons.held(title) == Some(true);
            buttons = buttons.child(
                self.buttons
                    .capsule(
                        title,
                        !self.finishing,
                        cx.listener(move |v, _, _, cx| {
                            cx.stop_propagation();
                            v.finish(!cancel, cx);
                        }),
                    )
                    .flex_1()
                    .h(px(29.))
                    .rounded_full()
                    .bg(bg)
                    .text_color(ink)
                    .text_size(px(13.))
                    .flex()
                    .justify_center()
                    .items_center()
                    .when_else(
                        held,
                        |d| {
                            d.bg(if selected {
                                hsla(0.58, 0.94, 0.38, 1.)
                            } else {
                                t.fg_alpha(0.2)
                            })
                        },
                        |d| {
                            d.hover(move |s| {
                                s.bg(if selected {
                                    hsla(0.58, 0.87, 0.46, 1.)
                                } else {
                                    t.fg_alpha(0.14)
                                })
                            })
                        },
                    )
                    .child(lang.text(title).to_owned()),
            );
        }
        div()
            .size_full()
            .track_focus(&self.focus)
            .on_key_down(cx.listener(Self::key))
            .bg(t.palette_surface())
            .text_color(t.foreground)
            .pt(px(19.))
            .px(px(20.))
            .flex()
            .flex_col()
            .items_center()
            .child(warning())
            .child(
                div()
                    .mt(px(9.))
                    .text_size(px(13.))
                    .line_height(px(18.))
                    .font_weight(FontWeight::BOLD)
                    .child(lang.text("Did you mean to quit Fugue?").to_owned()),
            )
            .child(
                div()
                    .w_full()
                    .mt(px(6.))
                    .flex()
                    .flex_col()
                    .items_center()
                    .text_size(px(11.))
                    .line_height(px(ROW))
                    .children(
                        self.lines
                            .iter()
                            .map(|line| div().max_w_full().truncate().child(line.clone())),
                    ),
            )
            .child(buttons)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn six_programs_then_localized_remainder() {
        let mut programs = vec![];
        for i in 0..8 {
            programs.push(Program {
                session: Uuid::new_v4(),
                tab: Uuid::new_v4(),
                pane: Uuid::new_v4(),
                name: format!("Job {i}"),
                icon: 0,
                reason: "is still working",
            });
        }
        let lines = details(&programs, Language::English);
        assert_eq!(lines.len(), 7);
        assert_eq!(lines[5], "Job 5 is still working");
        assert_eq!(lines[6], "and 2 more");
        let zh = details(&programs, Language::SimplifiedChinese);
        assert_ne!(zh, lines);
        assert!(zh[6].contains('2') && !zh[6].contains("%d"));
        assert_eq!(details(&programs[..6], Language::English).len(), 6);
    }
}
