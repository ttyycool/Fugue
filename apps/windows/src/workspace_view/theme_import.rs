//! Shared import lifecycle for Settings, the shortcut and direct Ghostty migration.
//! An import outlives the Settings window but never owns the workspace.
use super::*;
use crate::theme::{ghostty, RawTheme};
use std::{path::PathBuf, time::Instant};

#[derive(Default)]
pub(super) struct Imports {
    cache: Arc<Mutex<ghostty::Cache>>,
    scan: Option<gpui::Task<()>>,
    pub(super) source: Option<PathBuf>,
    pub(super) prompt_pending: bool,
    pub(super) loading_since: Option<Instant>,
    error: Option<Alert>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(super) fixture_file: Option<Option<PathBuf>>,
}

struct Alert {
    id: Uuid,
    settings: bool,
    title: &'static str,
    message: String,
    buttons: settings_switch::Buttons,
    start: Instant,
    progress: f32,
    closing_from: Option<f32>,
}

impl Alert {
    fn new(settings: bool, title: &'static str, message: String) -> Self {
        Self {
            id: Uuid::new_v4(),
            settings,
            title,
            message,
            buttons: Default::default(),
            start: Instant::now(),
            progress: 0.,
            closing_from: None,
        }
    }

    fn advance(&mut self, now: Instant, animate: bool) -> bool {
        let elapsed = now.saturating_duration_since(self.start).as_secs_f32();
        let (progress, moving) = theme_ui::sheet_progress(
            self.closing_from.is_none(), self.closing_from.unwrap_or(0.), elapsed, animate,
        );
        self.progress = progress;
        moving
    }
}

fn dismiss_key(key: &gpui::Keystroke, held: bool) -> bool {
    !held && (key.key == "escape"
        || (!key.modifiers.modified() && matches!(key.key.as_str(), "enter" | "return" | "space")))
}

impl Imports {
    fn start(&mut self) -> bool {
        if self.loading_since.is_some() {
            return false;
        }
        self.loading_since = Some(Instant::now());
        self.error = None;
        true
    }

    pub(super) fn alert(&self, settings: bool) -> bool {
        self.error
            .as_ref()
            .is_some_and(|error| error.settings == settings)
    }
    pub(super) fn save_error(&mut self, settings: bool, language: Language, message: &str) {
        self.error = Some(Alert::new(settings, "Unable to save theme changes", error_text(language, message)));
    }
    fn dismiss(&mut self, id: Uuid, now: Instant) {
        let Some(alert) = self.error.as_mut().filter(|a| a.id == id && a.closing_from.is_none()) else {
            return;
        };
        alert.buttons.cancel();
        alert.start = now;
        alert.closing_from = Some(alert.progress);
    }
    // The workspace and Settings share this model. Only the host window
    // advances the animation and releases its input barrier on the last frame.
    pub(super) fn animate_alert(&mut self, settings: bool, window: &Window, motion: Motion) {
        let Some(alert) = self.error.as_mut().filter(|a| a.settings == settings) else { return };
        if alert.closing_from.is_none() && alert.progress == 1. {
            return;
        }
        if alert.advance(Instant::now(), motion != Motion::Off && !crate::config::reduce_motion()) {
            window.request_animation_frame();
        } else if alert.closing_from.is_some() {
            self.error = None;
        }
    }
    pub(super) fn close_settings(&mut self) {
        self.prompt_pending = false;
        if self.alert(true) {
            self.error = None;
        }
    }
}
fn error_text(language: Language, text: &str) -> String {
    let prefix = "The theme is missing valid colors for: ";
    if let Some(details) = text.strip_prefix(prefix) {
        return format!("{}{details}", language.text(prefix));
    }
    language.text(text).to_string()
}

impl FugueWorkspace {
    pub(super) fn scan_ghostty(&mut self, w: &mut Window, cx: &mut Context<Self>) {
        let cache = self.imports.cache.clone();
        self.imports.scan = Some(cx.spawn_in(w, async move |view, cx| {
            let source = cx
                .background_executor()
                .spawn(async move { cache.lock().ok()?.discover() })
                .await;
            let _ = view.update_in(cx, |this, w, cx| {
                if this.imports.source == source {
                    return;
                }
                this.refresh_palette_entries(w, cx, |v| v.imports.source = source);
                cx.notify();
            });
        }));
    }

    pub(super) fn migrate_ghostty(&mut self, cx: &mut Context<Self>) {
        if let Some(file) = self.imports.source.clone() {
            self.begin_import(Some(file), cx);
        }
    }
    pub(super) fn import_theme(&mut self, cx: &mut Context<Self>) {
        self.imports.prompt_pending = false;
        self.begin_import(None, cx);
    }
    fn begin_import(&mut self, file: Option<PathBuf>, cx: &mut Context<Self>) {
        if !self.imports.start() {
            return;
        }
        let from_settings = file.is_none();
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        let file = if from_settings && std::env::var_os("FUGUE_GPUI_CAPTURE").is_some() {
            let Some(choice) = self
                .imports
                .fixture_file
                .take()
                .expect("isolated file picker response")
            else {
                self.imports.loading_since = None;
                cx.notify();
                return;
            };
            Some(choice)
        } else {
            file
        };
        let paths = file.is_none().then(|| {
            cx.prompt_for_paths(gpui::PathPromptOptions {
                files: true,
                directories: false,
                multiple: false,
                prompt: Some(self.tr("Import").into()),
            })
        });
        cx.spawn(async move |view, cx| {
            let selection = match paths {
                Some(picker) => match picker.await {
                    Ok(Ok(Some(files))) => Ok(files.into_iter().next()),
                    Ok(Err(e)) => Err(e),
                    _ => Ok(None),
                },
                None => Ok(file),
            };
            let result = match selection {
                Ok(Some(path)) => {
                    cx.background_executor()
                        .spawn(async move { RawTheme::import(&path).map(Some) })
                        .await
                }
                Ok(None) => Ok(None),
                Err(e) => Err(e),
            };
            let _ = view.update(cx, |this, cx| {
                this.imports.loading_since = None;
                let failure = match result {
                    Ok(Some(raw)) => this.apply_theme(raw).err().map(str::to_owned),
                    Err(err) => Some(err.to_string()),
                    Ok(None) => None,
                };
                if let Some(message) = failure {
                    let sheet = from_settings && this.settings_window.is_some();
                    this.imports.error = Some(Alert::new(
                        sheet, "Unable to import theme", error_text(this.prefs.language, &message),
                    ));
                    if !sheet {
                        this.ime_preedit = None;
                    }
                }
                cx.notify();
            });
        })
        .detach();
        cx.notify();
    }
    pub(super) fn import_key(
        &mut self,
        settings: bool,
        event: &KeyDownEvent,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(alert) = self.imports.error.as_ref().filter(|a| a.settings == settings) else {
            return false;
        };
        if dismiss_key(&event.keystroke, event.is_held) {
            let id = alert.id;
            self.imports.dismiss(id, Instant::now());
            cx.notify();
        }
        cx.stop_propagation();
        true
    }
    pub(super) fn import_alert(
        &self,
        settings: bool,
        cx: &Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let alert = self.imports.error.as_ref().filter(|a| a.settings == settings)?;
        let id = alert.id;
        let t = self.theme();
        let card = div()
            .relative()
            .bottom(px(18. * (1. - alert.progress)))
            .opacity(alert.progress)
            .w(px(302.))
            .p(px(20.))
            .flex()
            .flex_col()
            .items_center()
            .gap(px(10.))
            .rounded(px(16.))
            .border_1()
            .border_color(t.fg_alpha(0.13))
            .bg(t.raised_surface)
            .shadow_lg()
            .text_color(t.foreground)
            .child(gpui::img(crate::app_icon::preview(t.dark as usize)).size(px(60.)))
            .child(
                div()
                    .text_center()
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_size(px(14.))
                    .child(self.tr(alert.title)),
            )
            .child(
                div()
                    .id("theme-import-message")
                    .max_h(px(124.))
                    .overflow_y_scroll()
                    .w_full()
                    .text_center()
                    .text_size(px(12.))
                    .line_height(px(16.))
                    .child(alert.message.clone()),
            )
            .child(
                alert.buttons.target(
                    "theme-alert-ok".into(),
                    alert.closing_from.is_none(),
                    settings_switch::ButtonShape::Rounded(7.),
                    cx.listener(move |this, _, _, cx| {
                        cx.stop_propagation();
                        this.imports.dismiss(id, Instant::now());
                        cx.notify();
                    }),
                )
                    .mt(px(6.))
                    .w_full()
                    .h(px(28.))
                    .flex()
                    .items_center()
                    .justify_center()
                    .bg(t.accent_solid)
                    .text_color(t.accent_on_solid)
                    .text_size(px(13.))
                    .when(alert.buttons.held("theme-alert-ok") == Some(true), |d| d.opacity(0.72))
                    .child(self.tr("OK")),
            );
        Some(
            div()
                // A replacement error starts with its own scroll position.
                .id(id)
                .absolute()
                .inset_0()
                .occlude()
                .bg(gpui::black().opacity(0.19 * alert.progress))
                .flex()
                .items_center()
                .justify_center()
                .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                .child(card)
                .into_any_element(),
        )
    }
}
#[test]
fn import_alert_ignores_ime_shortcuts_and_key_repeats() {
    for key in ["ctrl-space", "ctrl-enter", "alt-enter", "shift-enter", "ctrl-w", "tab"] {
        assert!(!dismiss_key(&gpui::Keystroke::parse(key).unwrap(), false), "{key}");
    }
    for key in ["enter", "space", "escape"] {
        let stroke = gpui::Keystroke::parse(key).unwrap();
        assert!(dismiss_key(&stroke, false));
        assert!(!dismiss_key(&stroke, true));
    }
}

#[test]
fn import_alert_reverses_from_paint_and_a_late_release_cannot_dismiss_its_replacement() {
    let mut imports = Imports::default();
    imports.save_error(false, Language::English, "first");
    let first = imports.error.as_mut().unwrap();
    let id = first.id;
    let at = first.start + Duration::from_millis(90);
    assert!(first.advance(at, true));
    let shown = first.progress;
    assert!((shown - 0.875).abs() < 0.001);
    imports.dismiss(id, at);
    assert!(imports.alert(false));
    imports.dismiss(id, at + Duration::from_millis(50));
    let first = imports.error.as_mut().unwrap();
    assert!(first.advance(at + Duration::from_millis(80), true));
    assert!((first.progress - shown / 2.).abs() < 0.001);
    assert!(!first.advance(at + Duration::from_millis(160), true));
    assert_eq!(first.progress, 0.);

    imports.save_error(true, Language::English, "second");
    imports.dismiss(id, at);
    let second = imports.error.as_mut().unwrap();
    assert!(second.closing_from.is_none());
    assert!(!second.advance(at, false));
    assert_eq!(second.progress, 1.);
    let next_id = second.id;
    imports.dismiss(next_id, at);
    let second = imports.error.as_mut().unwrap();
    assert!(!second.advance(at, false));
    assert_eq!(second.progress, 0.);
}

#[test]
fn an_import_survives_settings_close_and_ignores_repeated_requests() {
    let mut imports = Imports::default();
    imports.save_error(true, Language::SimplifiedChinese, "error");
    assert!(imports.start());
    assert!(!imports.alert(true));
    let start = imports.loading_since.unwrap();
    imports.close_settings();
    assert!(!imports.start());
    assert_eq!(imports.loading_since, Some(start));
    imports.loading_since = None;
    assert!(imports.start());
}

#[test]
fn localized_missing_colors_keep_the_named_slots() {
    let text = error_text(
        Language::SimplifiedChinese,
        "The theme is missing valid colors for: palette 3, palette 12.",
    );
    assert_eq!(text, "该主题缺少以下有效颜色：palette 3, palette 12.");
}
