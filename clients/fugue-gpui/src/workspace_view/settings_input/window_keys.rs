//! WorkspaceSettingsWindow handles recorded shortcuts before its native
//! Find and Close equivalents. A helper's independent window has no owner
//! keymap. Never dispatch a pane operation through the Settings HWND.
use super::*;
use crate::shortcuts::{stroke, Bindings, ACTIONS};
use std::time::Instant;

struct Prefix {
    path: String,
    started: Instant,
    bindings: Bindings,
    page: SettingsTab,
    editing: bool,
}

#[derive(Default)]
pub(in crate::workspace_view) struct WindowKeys(Option<Prefix>);

#[derive(Debug, PartialEq)]
enum Decision {
    Pass,
    Consume,
    Run(AppCommand),
}

fn available(command: AppCommand) -> bool {
    use AppCommand::*;
    matches!(
        command,
        ClosePane
            | CloseTab
            | CloseWindow
            | CloseSession
            | OpenSettings
            | Find
            | ChangeTheme
            | ImportThemeFile
            | OpenDiagnostics
            | CopyConfigurationPath
            | ReloadConfiguration
            | CopyVersionInfo
            | CopyDebugInfo
    )
}

impl WindowKeys {
    pub(in crate::workspace_view) fn cancel(&mut self) {
        self.0 = None;
    }

    fn resolve(
        &mut self,
        bindings: &Bindings,
        page: SettingsTab,
        editing: bool,
        key: &gpui::Keystroke,
        held: bool,
        now: Instant,
    ) -> Decision {
        let chord = stroke(key);
        let pending = self.0.take().filter(|p| {
            p.page == page
                && p.editing == editing
                && &p.bindings == bindings
                && now.saturating_duration_since(p.started) < sequence_ui::TIMEOUT
        });
        if let Some(prefix) = pending {
            if held {
                self.0 = Some(prefix);
                return Decision::Consume;
            }
            if chord == "escape" {
                return Decision::Consume;
            }
            let path = format!("{} {chord}", prefix.path);
            let next = self.probe(bindings, page, editing, &path, false, now);
            if next != Decision::Pass {
                return next;
            }
        }
        // File bindings starting with an ordinary character must not swallow
        // a typed letter in the sidebar, search fields or an agent form.
        let mods = key.modifiers;
        if editing && !mods.control && !mods.alt && !mods.platform {
            return Decision::Pass;
        }
        let result = self.probe(bindings, page, editing, &chord, held, now);
        if result == Decision::Pass && matches!(chord.as_str(), "ctrl-w" | "ctrl-f") {
            // The user removed or reassigned this native equivalent.
            return Decision::Consume;
        }
        result
    }

    fn probe(
        &mut self,
        bindings: &Bindings,
        page: SettingsTab,
        editing: bool,
        path: &str,
        held: bool,
        now: Instant,
    ) -> Decision {
        let mut prefix = false;
        for action in ACTIONS.iter().copied().filter(|a| available(a.command)) {
            for binding in bindings.keys(action) {
                if binding == path {
                    // Native menu commands have their usual responder checks.
                    // Only Cmd+W and Cmd+F are local window defaults.
                    if action.default == path
                        && !matches!(path, "ctrl-w" | "ctrl-f")
                        && !bindings.custom(action)
                        && bindings.file.original_binding(action.id, path).is_none()
                    {
                        continue;
                    }
                    return if held {
                        Decision::Consume
                    } else {
                        Decision::Run(action.command)
                    };
                }
                prefix |= binding
                    .strip_prefix(path)
                    .is_some_and(|rest| rest.starts_with(' '));
            }
        }
        if !prefix {
            return Decision::Pass;
        }
        if !held {
            self.0 = Some(Prefix {
                path: path.into(),
                started: now,
                bindings: bindings.clone(),
                page,
                editing,
            });
        }
        Decision::Consume
    }

    pub(in crate::workspace_view) fn dispatch(
        &mut self,
        owner: &mut FugueWorkspace,
        event: &KeyDownEvent,
        composing: bool,
        window: &mut Window,
        cx: &mut Context<FugueWorkspace>,
    ) -> bool {
        use AppCommand::*;
        if owner.search.server_only
            || owner.settings_sheet_visible()
            || owner.themes.menu_visible()
            || owner.settings_editor.busy()
            || owner.settings_editor.reset
            || owner.interface.menu.is_some()
            || owner.font_ui.menu.is_some()
            || owner.font_ui.picker_open()
            || composing
        {
            self.cancel();
            return false;
        }
        let editing = if let Some((line, value, _)) = owner.active_settings_line() {
            if line.marked(value).is_some() {
                self.cancel();
                return false;
            }
            true
        } else {
            false
        };
        match self.resolve(
            &owner.prefs.shortcuts,
            owner.settings_page,
            editing,
            &event.keystroke,
            event.is_held,
            Instant::now(),
        ) {
            Decision::Pass => return false,
            Decision::Consume => {}
            Decision::Run(command) => match command {
                ClosePane | CloseTab | CloseWindow | CloseSession => close_native(window, cx),
                Find => owner.focus_search(true),
                OpenSettings => window.activate_window(),
                ChangeTheme => owner.open_settings_page(SettingsTab::Themes),
                ImportThemeFile => {
                    if owner.imports.loading_since.is_none() {
                        owner.open_settings_page(SettingsTab::Themes);
                        owner.imports.prompt_pending = true;
                    }
                }
                OpenDiagnostics => diagnostics::show(cx.entity(), window, cx),
                CopyConfigurationPath => owner.copy_config_path(cx),
                ReloadConfiguration => owner.reload_keymap(cx),
                CopyVersionInfo | CopyDebugInfo => {
                    let info = if command == CopyDebugInfo {
                        about::debug_info(owner)
                    } else {
                        about::version()
                    };
                    cx.write_to_clipboard(ClipboardItem::new_string(info));
                }
                _ => return false,
            },
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;
    use AppCommand::*;
    use Decision::*;
    use SettingsTab::Interface;

    fn key(s: &str) -> gpui::Keystroke {
        gpui::Keystroke::parse(s).unwrap()
    }

    #[test]
    fn removing_or_moving_close_and_find_disables_old_window_equivalents() {
        let now = Instant::now();
        let mut keys = WindowKeys::default();
        let native = Bindings::default();
        let mut dispatch =
            |b: &Bindings, stroke: &str| keys.resolve(b, Interface, true, &key(stroke), false, now);
        assert_eq!(dispatch(&native, "ctrl-w"), Run(ClosePane));
        assert_eq!(dispatch(&native, "ctrl-f"), Run(Find));
        let b: Bindings = serde_json::from_str(r#"{"closePane":["ctrl-j"],"find":[]}"#).unwrap();
        assert_eq!(dispatch(&b, "ctrl-w"), Consume);
        assert_eq!(dispatch(&b, "ctrl-f"), Consume);
        assert_eq!(dispatch(&b, "ctrl-j"), Run(ClosePane));
        for (id, command) in [
            ("closeTab", CloseTab),
            ("closeSession", CloseSession),
            ("closeWindow", CloseWindow),
        ] {
            let b: Bindings =
                serde_json::from_value(serde_json::json!({(id): ["ctrl-j"]})).unwrap();
            assert_eq!(dispatch(&b, "ctrl-j"), Run(command));
        }
        let b: Bindings =
            serde_json::from_str(r#"{"newTab":["ctrl-w"],"changeTheme":["ctrl-f"]}"#).unwrap();
        assert_eq!(dispatch(&b, "ctrl-w"), Consume);
        assert_eq!(dispatch(&b, "ctrl-f"), Run(ChangeTheme));
        assert_eq!(dispatch(&native, "ctrl-w"), Run(ClosePane));
    }

    #[test]
    fn window_sequences_require_an_available_action_and_stay_with_the_editor() {
        let b: Bindings = serde_json::from_str(
            r#"{"closePane":["ctrl-j k"],"newTab":["ctrl-b c"],"changeTheme":["t"]}"#,
        )
        .unwrap();
        let mut keys = WindowKeys::default();
        let now = Instant::now();
        let send =
            |keys: &mut WindowKeys, k: &str| keys.resolve(&b, Interface, true, &key(k), false, now);
        assert_eq!(send(&mut keys, "ctrl-b"), Pass);
        assert_eq!(send(&mut keys, "t"), Pass);
        assert_eq!(send(&mut keys, "ctrl-j"), Consume);
        assert_eq!(
            keys.resolve(&b, Interface, true, &key("ctrl-j"), true, now),
            Consume
        );
        assert_eq!(send(&mut keys, "k"), Run(ClosePane));
        for n in 0..6 {
            assert_eq!(send(&mut keys, "ctrl-j"), Consume);
            if n == 0 {
                keys.cancel();
            }
            if n == 1 {
                assert_eq!(send(&mut keys, "escape"), Consume);
            }
            let other = Bindings::default();
            let map = if n == 2 { &other } else { &b };
            let page = if n == 3 {
                SettingsTab::Themes
            } else {
                Interface
            };
            let elapsed = if n == 4 {
                Duration::from_secs(3)
            } else {
                Duration::ZERO
            };
            assert_eq!(
                keys.resolve(map, page, n != 5, &key("k"), false, now + elapsed),
                Pass
            );
        }
    }

    #[test]
    fn lua_bindings_resolve_only_in_their_own_window_scope() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("init.lua");
        std::fs::write(
            &path,
            r#"fugue.bind("cmd+w","client.theme.picker")
            fugue.bind("ctrl+b>x","client.window.close")
            fugue.bind("ctrl+f8","pane.close")"#,
        )
        .unwrap();
        let b = Bindings::default().with_file(crate::shortcuts::file::Layer::load(&path).unwrap());
        let mut keys = WindowKeys::default();
        let mut send = |k: &str| keys.resolve(&b, Interface, false, &key(k), false, Instant::now());
        assert_eq!(send("ctrl-w"), Run(ChangeTheme));
        assert_eq!(send("ctrl-f8"), Pass);
        assert_eq!(send("ctrl-b"), Consume);
        assert_eq!(send("x"), Run(CloseWindow));
    }
}
