use super::*;

impl FugueWorkspace {
    fn modal_blocks_input(&self) -> bool {
        self.imports.alert(true)
            || self.shortcut_alert_visible()
            || (self.settings_page == SettingsTab::Shortcuts && self.settings_editor.busy())
            || (self.settings_page == SettingsTab::Themes && self.themes.blocks_text_input())
    }

    fn settings_input_blocked(&self) -> bool {
        self.modal_blocks_input()
            || self.services.blocks_text_input()
            || self.services.suspends_implicit_search(self.search.focused)
    }

    pub(super) fn active_settings_line(
        &mut self,
    ) -> Option<(&mut settings_line::Line, &mut String, bool)> {
        if self.settings_page == SettingsTab::Themes && self.themes.sheet_visible() {
            return self.themes.active_line();
        }
        if self.font_ui.picker_open() {
            return self.font_ui.picker_line();
        }
        if self.font_ui.editing_number() {
            return self.font_ui.number_line();
        }
        if self.settings_page == SettingsTab::Terminal && self.font_ui.startup_focused {
            return Some((
                &mut self.font_ui.startup,
                &mut self.prefs.startup_command,
                false,
            ));
        }
        if self.settings_page == SettingsTab::Shortcuts && self.settings_editor.focused {
            let editor = &mut self.settings_editor;
            if editor.busy() {
                return None;
            }
            return Some((&mut editor.line, &mut editor.filter, false));
        }
        if self.services.blocks_text_input() {
            return None;
        }
        if self.services.has_input() {
            return self.services.active_line();
        }
        self.search
            .focused
            .then_some((&mut self.search.line, &mut self.search.query, false))
    }
}
mod window_keys;
pub(super) use window_keys::WindowKeys;

impl SettingsWindow {
    // An alert or a slider can take focus between paint and an IME request.
    // Neither may fall through to Settings' implicit search document.
    fn modal_blocks_input(&self, cx: &gpui::App) -> bool {
        self.owner.upgrade().is_some_and(|owner| owner.read(cx).modal_blocks_input())
    }

    pub(super) fn sync_attached_alert(&mut self, owner: &mut FugueWorkspace) {
        let visible = owner.imports.alert(true) || owner.shortcut_alert_visible();
        if visible == self.attached_alert_visible {
            return;
        }
        self.attached_alert_visible = visible;
        if !visible {
            if let Some((line, _, _)) = owner.active_settings_line() {
                line.restart_blink();
            }
            return;
        }

        // A captured drag can receive its final mouse-up over the alert.
        // End it at the last painted value, keeping the draft and selection.
        self.keys.cancel();
        owner.switches.pressed.cancel();
        owner.settings_pressed = None;
        owner.settings_category_press = None;
        owner.search.cancel_press();
        owner.interface.tracking = Default::default();
        owner.interface.release_slider();
        owner.font_ui.release_step();
        owner.settings_split.release();
        owner.themes.cancel_menu();
        owner.themes.interrupt_color_drag();
        owner.services.release_oauth_text();
        owner.services.release_owner_text();
        owner.release_web_text();
        owner.services.release_local_text();
        owner.services.release_host_text();
        if let Some((line, _, _)) = owner.active_settings_line() {
            line.blur();
        }
    }
}

#[cfg(windows)]
impl SettingsWindow {
    // All Settings editors share one HWND. A result can arrive after Tab or
    // a page change and before the next paint registers the new editor.
    pub(super) fn cancel_replaced_preedit(&mut self, w: &Window, cx: &mut Context<Self>) -> bool {
        use crate::terminal::ime::{self, Owner};
        let expected = ime::owner(w);
        let search_page = self.ime_preedit.as_ref().map(|(page, _)| *page);
        if expected.is_none() && search_page.is_none() {
            return false;
        }
        let active = workspace_active(w) && self.focus.is_focused(w);
        let keep = self.owner.update(cx, |owner, cx| {
            let enabled = active && !owner.settings_input_blocked();
            let page = owner.settings_page;
            if let Some((line, _, _)) = owner.active_settings_line() {
                if line.composition_id().map(Owner::Field) != expected || expected.is_none() {
                    return false;
                }
                if !enabled {
                    line.blur();
                    cx.notify();
                }
                return enabled;
            }
            // A popup can temporarily hide the original service field.
            if let Some((line, _, _)) = owner.services.active_line() {
                if expected.is_some() && line.composition_id().map(Owner::Field) == expected {
                    line.blur();
                    cx.notify();
                }
            }
            enabled && expected.is_none() && search_page == Some(page)
        }).unwrap_or(false);
        if !keep {
            self.ime_preedit = None;
            ime::cancel(w, cx);
            cx.notify();
        }
        !keep
    }
}

impl EntityInputHandler for SettingsWindow {
    fn text_for_range(
        &mut self,
        range: Range<usize>,
        adjusted_range: &mut Option<Range<usize>>,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<String> {
        if self.modal_blocks_input(cx) { return None; }
        if let Ok(Some(text)) = self.owner.update(cx, |owner, _| {
            let (line, value, secret) = owner.active_settings_line()?;
            Some(if secret {
                None
            } else {
                Some(line.substring(value, range, adjusted_range))
            })
        }) {
            return text;
        }
        self.ime_preedit.as_ref().map(|(_, text)| text.clone())
    }

    fn selected_text_range(
        &mut self,
        _ignore_disabled_input: bool,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<UTF16Selection> {
        if self.modal_blocks_input(cx) { return None; }
        if let Ok(Some(sel)) = self.owner.update(cx, |owner, _| {
            let (line, value, _) = owner.active_settings_line()?;
            Some(line.platform_selection(value))
        }) {
            return Some(sel);
        }
        let len = self
            .ime_preedit
            .as_ref()
            .map(|(_, text)| text.encode_utf16().count())
            .unwrap_or(0);
        Some(UTF16Selection {
            range: len..len,
            reversed: false,
        })
    }

    fn marked_text_range(
        &self,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<Range<usize>> {
        if self.modal_blocks_input(cx) { return None; }
        #[cfg(windows)]
        if crate::terminal::ime::ended(_window) { return None; }
        if let Ok(Some(range)) = self.owner.update(cx, |owner, _| {
            let (line, value, _) = owner.active_settings_line()?;
            Some(line.marked(value))
        }) {
            return range;
        }
        let (_, s) = self.ime_preedit.as_ref()?;
        if s.is_empty() {
            None
        } else {
            Some(0..s.encode_utf16().count())
        }
    }

    fn unmark_text(&mut self, _window: &mut Window, cx: &mut Context<Self>) {
        #[cfg(windows)]
        crate::terminal::ime::disarm(_window);
        let _ = self.owner.update(cx, |owner, cx| {
            if let Some((line, _, _)) = owner.active_settings_line() {
                // A delayed unmark must not stop a new mouse selection.
                #[cfg(windows)]
                if line.composition_id().is_none() {
                    return;
                }
                line.blur();
                cx.notify();
            }
        });
        if self.ime_preedit.take().is_some() {
            cx.notify();
        }
    }

    fn replace_text_in_range(
        &mut self,
        range: Option<Range<usize>>,
        text: &str,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        #[cfg(windows)]
        {
            if self.cancel_replaced_preedit(_window, cx) {
                return;
            }
            crate::terminal::ime::disarm(_window);
        }
        if !text.is_empty() || range.is_some() {
            self.lights.interrupt_for_input(_window);
        }
        self.ime_preedit = None;
        if self
            .owner
            .update(cx, |owner, cx| {
                if owner.settings_input_blocked() {
                    return true;
                }
                let shortcuts =
                    owner.settings_page == SettingsTab::Shortcuts && owner.settings_editor.focused;
                let startup =
                    owner.settings_page == SettingsTab::Terminal && owner.font_ui.startup_focused;
                let picker = owner.font_ui.picker_open();
                let number = owner.font_ui.editing_number();
                if !shortcuts
                    && !startup
                    && !picker
                    && !number
                    && owner.services.has_input()
                    && owner.services.commit_line(range.clone(), text)
                {
                    owner.commit_naming_template();
                    cx.notify();
                    return true;
                }
                let theme = owner.settings_page == SettingsTab::Themes && owner.themes.sheet_visible();
                let search = !owner.services.has_input() && !shortcuts && !startup && !number;
                let Some((line, value, secret)) = owner.active_settings_line() else {
                    return false;
                };
                if text.is_empty() && range.is_none() {
                    line.blur();
                } else {
                    line.commit(value, range, text, secret);
                    if theme {
                        owner.themes.line_edited();
                    } else if picker {
                        owner.font_ui.filter_families(&owner.prefs.font_family);
                    } else if startup {
                        owner.prefs.save();
                    } else if shortcuts {
                        owner.settings_editor.reset_selection();
                    } else if search {
                        owner.search_changed();
                    }
                }
                cx.notify();
                true
            })
            .unwrap_or(false)
        {
            return;
        }
        if !text.is_empty() {
            let _ = self.owner.update(cx, |owner, cx| {
                if owner.insert_theme_text(text) {
                    cx.notify();
                    return;
                }
                if owner.services.has_input() {
                    owner.services.insert(text);
                    owner.commit_naming_template();
                } else if owner.settings_page == SettingsTab::Shortcuts
                    && owner.settings_editor.focused
                {
                    owner.settings_editor.insert(text);
                } else {
                    owner.insert_search(text);
                }
                cx.notify();
            });
            cx.notify();
        }
    }

    fn replace_and_mark_text_in_range(
        &mut self,
        range: Option<Range<usize>>,
        new_text: &str,
        new_selected_range: Option<Range<usize>>,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        #[cfg(windows)]
        if self.cancel_replaced_preedit(_window, cx) {
            return;
        }
        if !new_text.is_empty() {
            self.keys.cancel();
            self.lights.interrupt_for_input(_window);
        }
        #[cfg(windows)]
        if new_text.is_empty() {
            crate::terminal::ime::disarm(_window);
        } else {
            crate::terminal::ime::watch_end(_window, cx);
        }
        self.ime_preedit = self.owner.update(cx, |owner, cx| {
            if owner.settings_input_blocked() {
                #[cfg(windows)]
                if !new_text.is_empty() {
                    crate::terminal::ime::cancel(_window, cx);
                }
                return None;
            }
            if !new_text.is_empty() {
                owner.services.host_preedit_started();
            }
            let Some((line, s, _)) = owner.active_settings_line() else {
                return (!new_text.is_empty()).then(|| (owner.settings_page, new_text.to_owned()));
            };
            line.mark(s, range, new_text, new_selected_range);
            #[cfg(windows)]
            if let Some(id) = line.composition_id() {
                use crate::terminal::ime::{bind_owner, Owner};
                bind_owner(_window, Owner::Field(id));
            }
            cx.notify();
            None
        }).ok().flatten();
        cx.notify();
    }

    fn bounds_for_range(
        &mut self,
        range_utf16: Range<usize>,
        element_bounds: gpui::Bounds<Pixels>,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::Bounds<Pixels>> {
        if self.modal_blocks_input(cx) { return None; }
        self.owner
            .update(cx, |owner, _| {
                let (line, s, _) = owner.active_settings_line()?;
                line.platform_bounds(s, range_utf16)
            })
            .ok()
            .flatten()
            .or(Some(element_bounds))
    }

    fn character_index_for_point(
        &mut self,
        point: Point<Pixels>,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<usize> {
        if self.modal_blocks_input(cx) { return None; }
        self.owner
            .update(cx, |owner, _| {
                let (line, s, _) = owner.active_settings_line()?;
                line.platform_hit(s, point)
            })
            .ok()
            .flatten()
    }
}
