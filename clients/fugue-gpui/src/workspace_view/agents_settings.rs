//! Fugue Agents' General pane and the Return policy shared by drafts and replies.
//! Keep this preference local, independent of both Terminal and the server.
use super::*;
use std::path::{Path, PathBuf};

#[cfg(all(windows, feature = "visual-tests"))]
thread_local! {
    pub(super) static PICKER_CENTER: std::cell::Cell<Option<gpui::Point<gpui::Pixels>>> = const { std::cell::Cell::new(None) };
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum SendShortcut {
    #[default]
    Enter,
    CommandEnter,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum ReturnAction {
    Submit,
    Newline,
    Ignore,
    Pass,
}

impl SendShortcut {
    pub(super) const LABELS: [&'static str; 2] = ["Enter", "Ctrl+Enter"];

    fn path() -> PathBuf {
        FuguePreferences::config_path().with_file_name("agents-send-shortcut.json")
    }

    pub(super) fn load() -> Self {
        Self::read(&Self::path())
    }

    fn read(path: &Path) -> Self {
        std::fs::read(path)
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default()
    }

    fn save(self, path: &Path) -> std::io::Result<()> {
        let parent = path.parent().unwrap_or_else(|| Path::new("."));
        std::fs::create_dir_all(parent)?;
        let mut tmp = tempfile::NamedTempFile::new_in(parent)?;
        serde_json::to_writer(&mut tmp, &self)?;
        tmp.persist(path).map_err(|e| e.error)?;
        Ok(())
    }

    pub(super) fn key(self) -> &'static str {
        Self::LABELS[self as usize]
    }

    pub(super) fn newline(self) -> &'static str {
        match self {
            Self::Enter => "Shift+Enter",
            Self::CommandEnter => "Enter",
        }
    }

    // Keypad Enter is normalized by the Windows platform. Composition and
    // open completion lists have precedence in the input handlers.
    pub(super) fn action(self, mods: gpui::Modifiers, single_line: bool) -> ReturnAction {
        use ReturnAction::*;
        if mods.shift || mods.alt {
            return if single_line { Ignore } else { Newline };
        }
        if mods.platform {
            return Pass;
        }
        if mods.control || self == Self::Enter {
            Submit
        } else if single_line {
            Ignore
        } else {
            Newline
        }
    }

    fn detail(self, zh: bool) -> &'static str {
        match (self, zh) {
            (Self::Enter, true) => "按 Enter 发送消息，按 Shift+Enter 换行。输入法组字期间按回车仅用于确认候选词，不会发送。",
            (Self::CommandEnter, true) => "按 Ctrl+Enter 发送消息，单按 Enter 或 Shift+Enter 换行。输入法组字期间按回车仅用于确认候选词，不会发送。",
            (Self::Enter, false) => "Press Enter to send a message and Shift+Enter for a new line. While using an input method, Enter confirms the current candidate without sending.",
            (Self::CommandEnter, false) => "Press Ctrl+Enter to send a message and Enter or Shift+Enter for a new line. While using an input method, Enter confirms the current candidate without sending.",
        }
    }
}

impl FugueWorkspace {
    pub(super) fn change_send_shortcut(&mut self, index: usize, _cx: &mut Context<Self>) {
        if self.settings_page != SettingsTab::AgentsGeneral || self.search.agents.is_none() {
            return;
        }
        let mode = match index {
            0 => SendShortcut::Enter,
            1 => SendShortcut::CommandEnter,
            _ => return,
        };
        if let Err(error) = mode.save(&SendShortcut::path()) {
            tracing::warn!("Could not save Agents send shortcut: {error}");
            self.imports
                .save_error(true, self.prefs.language, &error.to_string());
            return;
        }
        #[cfg(windows)]
        desktop::companion::preferences_saved();
        self.search.agents = Some(mode);
        #[cfg(feature = "agents-ui")]
        if let Some(handle) = deck::handle(_cx) {
            let _ = handle.update(_cx, |agents, _, cx| {
                agents.send_shortcut = mode;
                cx.notify();
            });
        }
    }

    pub(super) fn agents_general(&self, cx: &Context<Self>) -> gpui::Div {
        let t = self.theme();
        let mode = self.search.agents.unwrap_or_default();
        let content = div()
            .w_full()
            .pt(px(12.))
            .text_size(px(13.))
            .line_height(px(17.))
            .when(!self.prefs.language.is_chinese(), |d| {
                d.font_family("Segoe UI Variable Small").text_size(px(13.25))
            })
            .child(self.settings_group_title("Composer").pl(px(10.)).h(px(26.)))
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .h(px(39.))
                    .px(px(10.))
                    .rounded(px(12.))
                    .bg(t.settings_group_fill())
                    .child(self.settings_row_title("Send Message"))
                    .child(self.picker(interface_ui::Picker::SendShortcut(mode), cx)),
            )
            .child(
                div()
                    .mt(px(6.))
                    .px(px(10.))
                    .text_size(px(10.))
                    .line_height(px(14.))
                    .text_color(t.secondary)
                    .child(mode.detail(self.prefs.language.is_chinese())),
            );
        self.anchor("composer-send-shortcut", content)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn return_matches_composer_and_single_line_reply_rules() {
        use ReturnAction::*;
        for mode in [SendShortcut::Enter, SendShortcut::CommandEnter] {
            let enter = mode == SendShortcut::Enter;
            for single in [false, true] {
                let alternate = if single { Ignore } else { Newline };
                assert_eq!(
                    mode.action(Default::default(), single),
                    if enter { Submit } else { alternate }
                );
                assert_eq!(mode.action(gpui::Modifiers::control(), single), Submit);
                for mods in [
                    gpui::Modifiers::shift(),
                    gpui::Modifiers::alt(),
                    gpui::Modifiers {
                        shift: true,
                        control: true,
                        ..Default::default()
                    },
                ] {
                    assert_eq!(mode.action(mods, single), alternate);
                }
                assert_eq!(
                    mode.action(
                        gpui::Modifiers {
                            platform: true,
                            ..Default::default()
                        },
                        single
                    ),
                    Pass
                );
            }
            assert!(mode.detail(true).contains(mode.key()));
            assert!(mode.detail(false).contains(mode.newline()));
        }
    }

    #[test]
    fn preference_survives_reopen_and_unknown_values_fall_back_to_enter() {
        let root = tempfile::tempdir().unwrap();
        let file = root.path().join("deck/shortcut.json");
        assert_eq!(SendShortcut::read(&file), SendShortcut::Enter);
        SendShortcut::CommandEnter.save(&file).unwrap();
        assert_eq!(SendShortcut::read(&file), SendShortcut::CommandEnter);
        std::fs::write(&file, br#""future_key""#).unwrap();
        assert_eq!(SendShortcut::read(&file), SendShortcut::Enter);
        SendShortcut::Enter.save(&file).unwrap();
        assert_eq!(SendShortcut::read(&file), SendShortcut::Enter);
    }
}
