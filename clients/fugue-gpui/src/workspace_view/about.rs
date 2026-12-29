//! Fixed-size, non-modal About window. See AboutWindow.swift.
use super::*;
use gpui::{point, WindowHandle};

const SIZE: (f32, f32) = (300., 282.);
const FEEDBACK: Duration = Duration::from_millis(1500);
pub(super) fn version() -> String {
    format!(
        "Fugue {} ({})",
        env!("CARGO_PKG_VERSION"),
        std::env::consts::ARCH
    )
}

fn os_version() -> String {
    #[cfg(windows)]
    {
        use windows_sys::{
            Wdk::System::SystemServices::RtlGetVersion,
            Win32::System::SystemInformation::OSVERSIONINFOW,
        };
        let mut v: OSVERSIONINFOW = unsafe { std::mem::zeroed() };
        v.dwOSVersionInfoSize = std::mem::size_of_val(&v) as _;
        if unsafe { RtlGetVersion(&mut v) } == 0 {
            return format!(
                "Windows {}.{} (Build {})",
                v.dwMajorVersion, v.dwMinorVersion, v.dwBuildNumber
            );
        }
    }
    std::env::consts::OS.to_owned()
}
pub(super) fn debug_info(workspace: &FugueWorkspace) -> String {
    let exe = std::env::current_exe().unwrap_or_else(|_| "Fugue.exe".into());
    let endpoint = if workspace
        .local_server
        .as_ref()
        .is_some_and(|c| c.is_connected())
    {
        crate::remote::local_endpoint()
    } else {
        String::new()
    };
    let tools = developer_ui::Installation::inspect(&exe, endpoint);
    let sessions = workspace
        .sessions
        .iter()
        .map(|s| {
            format!(
                "{} (tabs={}, panes={})",
                s.name,
                s.tabs.len(),
                s.panes.len()
            )
        })
        .collect::<Vec<_>>()
        .join(", ");
    format!(
        "{}\n{}\nSessions: {}",
        tools.details,
        os_version(),
        if sessions.is_empty() {
            "none"
        } else {
            &sessions
        }
    )
}

pub(super) struct About {
    focus: FocusHandle,
    lights: TrafficLights,
    icon: crate::app_icon::WindowIcon,
    app_icon: crate::app_icon::Choice,
    theme: crate::theme::ThemeColors,
    language: Language,
    observer: gpui::Subscription,
    label: String,
    selection: settings_line::Line,
    feedback: Option<gpui::Task<()>>,
    #[cfg(all(debug_assertions, feature = "visual-tests"))]
    pub(super) copied_text: Option<String>,
}

pub(super) fn handle(cx: &gpui::App) -> Option<WindowHandle<About>> {
    cx.windows().into_iter().find_map(|h| h.downcast::<About>())
}
pub(super) fn show(
    owner: gpui::Entity<FugueWorkspace>,
    win: &mut Window,
    cx: &mut Context<FugueWorkspace>,
) {
    win.defer(cx, move |_, cx| {
        if let Some(h) = handle(cx) {
            if h.update(cx, |v, w, cx| {
                v.observer = cx.observe(&owner, About::sync);
                v.sync(owner.clone(), cx);
                hotkey::show(w, cx);
            })
            .is_ok()
            {
                return;
            }
        }
        let bounds = gpui::Bounds::centered(None, gpui::size(px(SIZE.0), px(SIZE.1)), cx);
        let result = cx.open_window(
            gpui::WindowOptions {
                window_bounds: Some(gpui::WindowBounds::Windowed(bounds)),
                titlebar: Some(gpui::TitlebarOptions {
                    title: Some(owner.read(cx).tr("About Fugue").into()),
                    appears_transparent: true,
                    traffic_light_position: Some(point(px(13.), px(13.))),
                }),
                is_resizable: false,
                is_minimizable: false,
                window_min_size: Some(bounds.size),
                ..Default::default()
            },
            |w, cx| cx.new(|cx| About::new(&owner, w, cx)),
        );
        if let Err(e) = result {
            tracing::error!("Opening About: {e}");
        }
    });
}

impl About {
    fn new(owner: &gpui::Entity<FugueWorkspace>, w: &mut Window, cx: &mut Context<Self>) -> Self {
        install_close_handler(w, cx);
        let focus = cx.focus_handle();
        focus.focus(w);
        update_notice::observe(cx);
        cx.observe_window_activation(w, |v, w, cx| {
            if !w.is_window_active() {
                v.lights.reset();
                v.selection.release();
            }
            cx.notify();
        })
        .detach();
        let observer = cx.observe(owner, Self::sync);
        let workspace = owner.read(cx);
        Self {
            focus,
            lights: Default::default(),
            icon: Default::default(),
            app_icon: workspace.prefs.app_icon,
            observer,
            theme: workspace.theme(),
            language: workspace.prefs.language,
            label: format!(
                "Version {} ({})",
                env!("CARGO_PKG_VERSION"),
                std::env::consts::ARCH
            ),
            selection: Default::default(),
            feedback: None,
            #[cfg(all(debug_assertions, feature = "visual-tests"))]
            copied_text: None,
        }
    }
    fn sync(&mut self, owner: gpui::Entity<FugueWorkspace>, cx: &mut Context<Self>) {
        let owner = owner.read(cx);
        let state = (owner.prefs.language, owner.prefs.app_icon, owner.theme());
        if (self.language, self.app_icon, self.theme) != state {
            (self.language, self.app_icon, self.theme) = state;
            cx.notify();
        }
    }
    fn write(&mut self, text: String, cx: &mut Context<Self>) {
        // Do not replace a user's clipboard while driving the isolated window.
        #[cfg(all(debug_assertions, feature = "visual-tests"))]
        if std::env::var_os("FUGUE_GPUI_CAPTURE").is_some() {
            self.copied_text = Some(text);
            return;
        }
        cx.write_to_clipboard(ClipboardItem::new_string(text));
    }
    fn copy(&mut self, cx: &mut Context<Self>) {
        self.write(format!("{}\n{}", version(), os_version()), cx);
        self.feedback = Some(cx.spawn(async move |weak, cx| {
            cx.background_executor().timer(FEEDBACK).await;
            let _ = weak.update(cx, |v, cx| {
                v.feedback = None;
                cx.notify()
            });
        }));
        cx.notify();
    }
    pub(super) fn copied(&self) -> bool {
        self.feedback.is_some()
    }
    pub(super) fn selected(&self) -> &str {
        &self.label[self.selection.selected(&self.label)]
    }
    fn key(&mut self, e: &KeyDownEvent, w: &mut Window, cx: &mut Context<Self>) {
        if self.lights.key(e, w, cx) {
            return;
        }
        let k = &e.keystroke;
        match k.key.as_str() {
            "escape" => close_native(w, cx),
            "w" if k.modifiers.control => close_native(w, cx),
            "a" if k.modifiers.control => {
                self.selection.focus(&self.label, true);
                cx.notify();
            }
            "c" if k.modifiers.control && !self.selected().is_empty() => {
                self.write(self.selected().to_owned(), cx)
            }
            "." if k.modifiers.control && k.modifiers.shift => {
                update_notice::dismiss(cx);
            }
            _ => return,
        }
        cx.stop_propagation();
    }
}

pub(super) fn copy_symbol(copied: bool, ink: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let mut path = gpui::PathBuilder::stroke(px(if copied { 1.6 } else { 1.15 }));
            let mut draw = |points: &[(f32, f32)]| {
                for (i, &(x, y)) in points.iter().enumerate() {
                    let p = b.origin + point(px(x), px(y));
                    if i == 0 {
                        path.move_to(p)
                    } else {
                        path.line_to(p)
                    }
                }
            };
            if copied {
                draw(&[(1., 6.), (4., 9.), (11., 1.5)])
            } else {
                draw(&[(3.5, 8.5), (1., 8.5), (1., 1.), (8., 1.), (8., 3.5)]);
                draw(&[(4., 4.), (11., 4.), (11., 11.), (4., 11.), (4., 4.)]);
            }
            if let Ok(p) = path.build() {
                w.paint_path(p, ink);
            }
        },
    )
    .size(px(12.))
}
impl Render for About {
    fn render(&mut self, w: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        self.icon.sync(self.app_icon, w, cx);
        let t = self.theme;
        let tr = |label: &'static str| self.language.text(label);
        let copied = self.copied();
        let failed = update_notice::visible(cx);
        let ink: Hsla = if t.dark { rgb(0xf2f2f2) } else { rgb(0x1d1d1f) }.into();
        let secondary: Hsla = if t.dark { rgb(0xa5a5aa) } else { rgb(0x68686c) }.into();
        let artwork =
            div()
                .relative()
                .size(px(76.))
                .child(div().absolute().inset(px(7.)).rounded(px(14.)).shadow(vec![
                    gpui::BoxShadow {
                        color: hsla(0., 0., 0., 0.16),
                        offset: point(px(0.), px(3.)),
                        blur_radius: px(8.),
                        spread_radius: px(0.),
                    },
                ]))
                .child(gpui::img(crate::app_icon::about()).size(px(76.)));
        let label = div()
            .id("about-version")
            .occlude()
            .w(px(264.))
            .h(px(16.))
            .mt(px(4.))
            .flex_shrink_0()
            .cursor(gpui::CursorStyle::IBeam)
            .child(
                self.selection
                    .label(&self.label, 12., secondary, t.accent_solid.opacity(0.32)),
            )
            .on_mouse_move(cx.listener(|v, e, _, cx| {
                if v.selection.drag(&v.label, e) {
                    cx.notify();
                }
            }))
            .on_mouse_up(
                MouseButton::Left,
                cx.listener(|v, _, _, _| v.selection.release()),
            )
            .on_mouse_up_out(
                MouseButton::Left,
                cx.listener(|v, _, _, _| v.selection.release()),
            )
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|v, e, w, cx| {
                    v.focus.focus(w);
                    v.selection.down(&v.label, e);
                    cx.notify();
                    cx.stop_propagation();
                }),
            );
        let copy = div()
            .id("fugue-about-copy-version")
            .occlude()
            .flex()
            .items_center()
            .justify_center()
            .gap(px(6.))
            .mt(px(12.))
            .h(px(27.))
            .px(px(12.))
            .rounded(px(6.))
            .bg(ink.opacity(0.08))
            .text_size(px(12.))
            .font_weight(FontWeight::MEDIUM)
            .line_height(px(15.))
            .hover(move |d| d.bg(ink.opacity(0.11)))
            .active(|d| d.opacity(0.65))
            .child(copy_symbol(copied, ink))
            .child(tr(if copied {
                "Copied Version Info"
            } else {
                "Copy Version Info"
            }))
            .on_click(cx.listener(|v, _, _, cx| v.copy(cx)));
        let update = div()
            .id("fugue-about-check-updates")
            .occlude()
            .mt(px(12.))
            .h(px(15.))
            .max_w(px(260.))
            .truncate()
            .text_size(px(11.))
            .line_height(px(14.))
            .cursor_pointer()
            .text_color(if failed {
                rgb(if t.dark { 0xff9f0a } else { 0xd66c00 })
            } else {
                rgb(if t.dark { 0x409cff } else { 0x007aff })
            })
            .active(|d| d.opacity(0.55))
            .child(tr(if failed {
                update_notice::MESSAGE
            } else {
                "Check for Updates..."
            }))
            .when(failed, |d| {
                let message = tr(update_notice::MESSAGE);
                d.tooltip(move |_, cx| update_notice::detail(message, t, cx))
            })
            .on_click(|_, _, cx| update_notice::check(cx));
        div()
            .relative()
            .size_full()
            .track_focus(&self.focus)
            .bg(rgb(if t.dark { 0x28282a } else { 0xf6f6f6 }))
            .text_color(ink)
            .flex()
            .flex_col()
            .items_center()
            .pt(px(40.))
            .on_key_down(cx.listener(Self::key))
            .child(
                div()
                    .absolute()
                    .inset_0()
                    .map(crate::chrome::draggable)
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(|v, _, _, cx| {
                            v.selection.focus(&v.label, false);
                            cx.notify();
                        }),
                    ),
            )
            .child(artwork)
            .child(
                div()
                    .mt(px(12.))
                    .h(px(24.))
                    .font_weight(FontWeight::BOLD)
                    .text_size(px(20.))
                    .line_height(px(24.))
                    .child("Fugue"),
            )
            .child(label)
            .child(copy)
            .child(update)
            .when(!cfg!(target_os = "macos"), |d| {
                d.child(
                    div()
                        .absolute()
                        .left(px(13.))
                        .top(px(13.))
                        .child(render_traffic_lights(
                            w,
                            &self.lights,
                            crate::chrome::WindowControls::CloseOnly,
                            &t,
                            |_, w, cx| close_native(w, cx),
                        )),
                )
            })
    }
}

#[test]
fn about_and_menu_version_info() {
    assert_eq!(
        version(),
        format!(
            "Fugue {} ({})",
            env!("CARGO_PKG_VERSION"),
            std::env::consts::ARCH
        )
    );
    #[cfg(windows)]
    assert!(os_version().starts_with("Windows ") && os_version().contains("Build "));
}
