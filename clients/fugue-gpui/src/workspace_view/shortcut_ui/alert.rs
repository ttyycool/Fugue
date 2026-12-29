//! The Settings conflict and reset alerts own the whole window, including
//! its title bar. A recorded change is only committed by its own alert.
use super::*;
use std::time::Instant;

pub(super) struct Alert {
    id: Uuid,
    baseline: Bindings,
    title: String,
    message: String,
    confirm: String,
    reset: bool,
    buttons: settings_switch::Buttons,
    start: Instant,
    progress: f32,
    closing_from: Option<f32>,
}

impl Proposal {
    pub(super) fn description(&self, capture: &Capture, lang: Language) -> (String, String, String) {
        let title = capture.action.title(&capture.baseline, lang);
        let lines = self.sources.iter().map(|source| {
            let sequence = label(&source.sequence);
            let owner = source.owner.title(&capture.baseline, lang);
            let origin = lang.text(source.origin);
            if lang.is_chinese() {
                format!("“{sequence}”已用于“{owner}”（{origin}）。")
            } else {
                format!("{sequence} is {owner}, from {origin}.")
            }
        }).collect::<Vec<_>>().join("\n");
        if lang.is_chinese() {
            (lines, format!("改为用于“{title}”？"), format!("用于“{title}”"))
        } else {
            (lines, format!("Use it for {title} instead?"), format!("Use for {title}"))
        }
    }
}

impl FugueWorkspace {
    pub(super) fn show_shortcut_alert(&mut self) {
        let editor = &self.settings_editor;
        let (title, message, confirm) = if editor.reset {
            (
                self.tr("Reset all shortcuts recorded here?").to_owned(),
                self.tr("Every shortcut you recorded or removed in this app goes back to its default. Shortcuts from your configuration file are not affected.").to_owned(),
                self.tr("Reset All").to_owned(),
            )
        } else {
            let Some(capture) = editor.capture.as_ref() else { return };
            let Some(proposal) = capture.conflict.as_ref() else { return };
            proposal.description(capture, self.prefs.language)
        };
        self.settings_editor.alert = Some(Alert {
            id: Uuid::new_v4(),
            baseline: self.prefs.shortcuts.clone(),
            title,
            message,
            confirm,
            reset: editor.reset,
            buttons: Default::default(),
            start: Instant::now(),
            progress: 0.,
            closing_from: None,
        });
    }

    pub(in crate::workspace_view) fn shortcut_alert_visible(&self) -> bool {
        self.settings_page == SettingsTab::Shortcuts && self.settings_editor.alert.is_some()
    }

    pub(in crate::workspace_view) fn animate_shortcut_alert(&mut self, window: &Window) {
        let editor = &mut self.settings_editor;
        if self.settings_page != SettingsTab::Shortcuts
            || editor.capture.as_ref().is_some_and(|c| c.baseline != self.prefs.shortcuts)
        {
            if editor.busy() || editor.alert.is_some() {
                editor.cancel();
            }
            return;
        }
        let Some(alert) = editor.alert.as_mut() else { return };
        if alert.closing_from.is_none() && alert.baseline != self.prefs.shortcuts {
            editor.cancel();
            return;
        }
        if alert.progress == 1. && alert.closing_from.is_none() {
            return;
        }
        let (progress, moving) = theme_ui::sheet_progress(
            alert.closing_from.is_none(),
            alert.closing_from.unwrap_or(0.),
            alert.start.elapsed().as_secs_f32(),
            self.prefs.motion != Motion::Off && !crate::config::reduce_motion(),
        );
        alert.progress = progress;
        if moving {
            window.request_animation_frame();
        } else if alert.closing_from.is_some() {
            editor.alert = None;
        }
    }

    fn resolve_shortcut_alert(&mut self, id: Uuid, confirm: bool, cx: &mut Context<Self>) {
        if self.imports.alert(true) || !self.shortcut_alert_visible() {
            return;
        }
        let slot = &mut self.settings_editor.alert;
        if !slot.as_ref().is_some_and(|a| a.id == id && a.closing_from.is_none()) {
            return;
        }
        let mut alert = slot.take().unwrap();
        alert.buttons.cancel();
        if !confirm || alert.baseline != self.prefs.shortcuts {
            self.settings_editor.cancel();
        } else if alert.reset {
            if self.save_bindings(self.prefs.shortcuts.reset_all(), cx).is_err() {
                self.settings_editor.alert = Some(alert);
                cx.notify();
                return;
            }
            self.settings_editor.cancel();
        } else {
            self.confirm_binding(false, cx);
        }
        alert.start = Instant::now();
        alert.closing_from = Some(alert.progress);
        self.settings_editor.alert = Some(alert);
        cx.notify();
    }

    pub(in crate::workspace_view) fn shortcut_alert_key(
        &mut self,
        event: &KeyDownEvent,
        cx: &mut Context<Self>,
    ) -> bool {
        if !self.shortcut_alert_visible() {
            return false;
        }
        cx.stop_propagation();
        let alert = self.settings_editor.alert.as_ref().unwrap();
        if !event.is_held && !event.keystroke.modifiers.modified() {
            match event.keystroke.key.as_str() {
                "escape" => self.resolve_shortcut_alert(alert.id, false, cx),
                "enter" | "return" => self.resolve_shortcut_alert(alert.id, !alert.reset, cx),
                _ => {}
            }
        }
        true
    }

    pub(in crate::workspace_view) fn shortcut_alert(&self, cx: &Context<Self>) -> Option<gpui::AnyElement> {
        let a = self.settings_editor.alert.as_ref()?;
        let t = self.theme();
        let id = a.id;
        let button = |confirm: bool| {
            let key = if confirm { "accept-shortcut" } else { "cancel-shortcut" };
            let fill = if !confirm { t.capsule_fill() }
                else if a.reset { gpui::rgb(0xd64036).into() }
                else { t.accent_solid };
            a.buttons.target(
                key.into(), a.closing_from.is_none() && !self.imports.alert(true),
                settings_switch::ButtonShape::Rounded(7.),
                cx.listener(move |this, _, _, cx| {
                    cx.stop_propagation();
                    this.resolve_shortcut_alert(id, confirm, cx);
                }),
            )
            .flex_1().min_w_0().h(px(28.)).flex().justify_center().items_center()
            .px(px(7.)).bg(fill)
            .text_color(if !confirm { t.foreground } else if a.reset { gpui::white() } else { t.accent_on_solid })
            .when(a.buttons.held(key) == Some(true), |d| d.opacity(0.72))
            .child(div().truncate().child(if confirm { a.confirm.clone() } else { self.tr("Cancel").to_owned() }))
        };
        let vertical = !a.reset && a.confirm.chars().count() > 19;
        let card = div()
            .relative().bottom(px(18. * (1. - a.progress))).opacity(a.progress)
            .w(px(320.)).p(px(16.)).rounded(px(16.)).border_1()
            .border_color(t.fg_alpha(0.13)).bg(t.raised_surface).shadow_lg()
            .flex().flex_col().gap(px(10.)).text_color(t.foreground).text_size(px(13.))
            .child(div().id("shortcut-sources").max_h(px(130.)).overflow_y_scroll()
                .text_center().font_weight(FontWeight::SEMIBOLD).line_height(px(17.))
                .child(a.title.clone()))
            .child(div().text_center().text_size(px(12.)).line_height(px(16.)).child(a.message.clone()))
            .child(div().flex().gap(px(8.))
                .when(vertical, |d| d.flex_col().h(px(64.)))
                .child(button(vertical)).child(button(!vertical)));
        Some(div().id(id).absolute().inset_0().occlude()
            .bg(gpui::black().opacity(0.15 * a.progress))
            .flex().items_center().justify_center()
            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
            .child(card).into_any_element())
    }
}
