//! Diagnostics text has a selection but no editable field or IME client.
use super::*;
use crate::workspace_view::settings_line::Line;
use std::collections::HashMap;

pub(super) const LOG: &str = "server-log-text";

#[derive(Default)]
struct Field {
    text: String,
    line: Line,
    visible: bool,
}

#[derive(Default)]
pub(super) struct Selection {
    active: Option<&'static str>,
    fields: HashMap<&'static str, Field>,
}

impl Selection {
    // One entry for each painted value. A poll can replace or remove a
    // specific row without invalidating another row's selection.
    fn show(&mut self, id: &'static str, text: &str) -> &Line {
        let field = self.fields.entry(id).or_default();
        if field.text != text {
            if self.active == Some(id) {
                self.active = None;
            }
            field.line = Line::default();
            text.clone_into(&mut field.text);
        }
        field.visible = true;
        &field.line
    }

    pub(super) fn finish_frame(&mut self) {
        self.fields.retain(|_, field| std::mem::take(&mut field.visible));
        if self.active.is_some_and(|id| !self.fields.contains_key(id)) {
            self.active = None;
        }
    }

    fn clear(&mut self) {
        if let Some(field) = self.active.take().and_then(|id| self.fields.get_mut(id)) {
            field.line.focus("", false);
        }
    }

    fn down(&mut self, id: &'static str, event: &MouseDownEvent) {
        if self.active != Some(id) {
            self.clear();
        }
        if let Some(field) = self.fields.get_mut(id) {
            self.active = Some(id);
            field.line.down(&field.text, event);
        }
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(super) fn fixture_point(&self, key: &str) -> (f32, f32) {
        let field = &self.fields[key];
        let bounds = if key == LOG {
            field.line.wrapped_bounds()
        } else {
            field.line.platform_bounds(&field.text, 0..0).unwrap()
        };
        (f32::from(bounds.left()) + 2., f32::from(bounds.top()) + 7.)
    }

    pub(super) fn copy(&self) -> Option<String> {
        let field = self.fields.get(self.active?)?;
        let range = field.line.selected(&field.text);
        (!range.is_empty()).then(|| field.text[range].to_owned())
    }

    pub(super) fn key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Diagnostics>) -> bool {
        let Some(id) = self.active else { return false };
        let mods = key.modifiers;
        match key.key.as_str() {
            "escape" => self.clear(),
            "c" | "insert" if mods == gpui::Modifiers::control() => {
                if let Some(text) = self.copy() {
                    cx.write_to_clipboard(ClipboardItem::new_string(text));
                }
            }
            "a" if mods == gpui::Modifiers::control() => {
                let field = self.fields.get_mut(id).unwrap();
                field.line.focus(&field.text, true);
            }
            "left" | "right" | "home" | "end" if !mods.alt && !mods.platform => {
                let field = self.fields.get_mut(id).unwrap();
                field.line.move_key(&field.text, &key.key, mods.control, mods.shift);
            }
            _ => return false,
        }
        cx.notify();
        true
    }

    pub(super) fn drag(&mut self, e: &MouseMoveEvent) -> bool {
        let Some(field) = self.active.and_then(|id| self.fields.get_mut(id)) else { return false };
        field.line.drag(&field.text, e)
    }

    pub(super) fn release(&mut self, endpoint: Option<Point<Pixels>>) -> bool {
        let Some(field) = self.active.and_then(|id| self.fields.get_mut(id)) else { return false };
        let changed = endpoint.is_some_and(|point| field.line.drag_to(&field.text, point));
        field.line.release();
        changed
    }
}

impl Diagnostics {
    // Continue selection across the log's scroll container, the sidebar and
    // the other rows. Windows can coalesce the last move into the release.
    pub(super) fn text_capture(&self, cx: &Context<Self>) -> impl IntoElement {
        let drag = cx.listener(|v, e: &MouseMoveEvent, _, cx| {
            if v.labels.get_mut().drag(e) {
                cx.notify();
                cx.stop_propagation();
            }
        });
        let release = cx.listener(|v, e: &MouseUpEvent, _, cx| {
            if v.labels.get_mut().release(Some(e.position)) {
                cx.notify();
                cx.stop_propagation();
            }
        });
        gpui::canvas(
            |_, _, _| (),
            move |_, _, w, _| {
                w.on_mouse_event(move |e: &MouseMoveEvent, phase, w, cx| {
                    if phase.capture() {
                        drag(e, w, cx);
                    }
                });
                w.on_mouse_event(move |e: &MouseUpEvent, phase, w, cx| {
                    if phase.capture() && e.button == MouseButton::Left {
                        release(e, w, cx);
                    }
                });
            },
        ).absolute().inset_0()
    }

    pub(super) fn selectable(
        &self,
        id: &'static str,
        text: &str,
        cx: &Context<Self>,
    ) -> gpui::AnyElement {
        let t = self.theme;
        let mut labels = self.labels.borrow_mut();
        let line = labels.show(id, text);
        let highlight = t.accent_alpha(if t.dark { 0.45 } else { 0.28 });
        let value = if id == LOG {
            div().w_full().child(line.wrapped_label(text, highlight))
        } else {
            div()
                .h(px(18.))
                .w_full()
                .overflow_hidden()
                .when(id != "Version", |d| d.font_family("Consolas"))
                .child(line.readonly_label(text, 13., t.foreground, highlight, gpui::TextAlign::Right))
        };
        value
            .id(SharedString::from(format!("diagnostics-text-{id}")))
            .cursor_text()
            .when(id != LOG, |d| {
                let full = text.to_owned();
                d.tooltip(move |_, cx| update_notice::detail(full.clone(), t, cx))
            })
            .on_mouse_down(MouseButton::Left, cx.listener(move |v, event, w, cx| {
                v.focus.focus(w);
                v.labels.get_mut().down(id, event);
                cx.stop_propagation();
                cx.notify();
            }))
            .on_mouse_down_out(cx.listener(move |v, event: &MouseDownEvent, _, cx| {
                let labels = v.labels.get_mut();
                if event.button == MouseButton::Left && labels.active == Some(id) {
                    labels.clear();
                    cx.notify();
                }
            }))
            .into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn select_all(labels: &mut Selection, id: &'static str) {
        let field = labels.fields.get_mut(id).unwrap();
        field.line.focus(&field.text, true);
        labels.active = Some(id);
    }

    #[test]
    fn refresh_preserves_only_an_unchanged_visible_value() {
        let mut labels = Selection::default();
        let path = r"C:\开发\Fugue\server.log";
        labels.show("Binary", path);
        labels.show("Process ID", "7");
        labels.finish_frame();
        select_all(&mut labels, "Binary");
        labels.show("Binary", path);
        labels.show("Process ID", "8");
        labels.finish_frame();
        assert_eq!(labels.copy().as_deref(), Some(path));
        select_all(&mut labels, "Process ID");
        labels.show("Process ID", "9");
        labels.finish_frame();
        assert!(labels.active.is_none() && labels.copy().is_none());
        select_all(&mut labels, "Process ID");
        labels.finish_frame();
        assert!(labels.fields.is_empty() && labels.copy().is_none());
    }

    #[test]
    fn selected_log_text_preserves_line_breaks_and_grapheme_boundaries() {
        let mut labels = Selection::default();
        labels.show(LOG, "hello\r\n日志🧑‍💻");
        labels.finish_frame();
        select_all(&mut labels, LOG);
        assert_eq!(labels.copy().as_deref(), Some("hello\r\n日志🧑‍💻"));
        let log = labels.fields.get_mut(LOG).unwrap();
        log.line.move_key(&log.text, "end", false, false);
        log.line.move_key(&log.text, "left", false, true);
        assert_eq!(labels.copy().as_deref(), Some("🧑‍💻"));
        labels.clear();
        assert!(labels.copy().is_none());
    }
}
