//! Catalog groups are presentation rows. Only their individual native actions
//! can be recorded. Keep the terminal key equivalents and read-only hints together.
use super::*;

const SHELL_KEYS: &[(&str, &str)] = &[
    ("ctrl-backspace", "ctrl+u"),
    ("ctrl-left", "ctrl+a"),
    ("ctrl-right", "ctrl+e"),
    ("alt-left", "alt+b"),
    ("alt-right", "alt+f"),
];

pub(crate) fn shell_editing_key(chord: &str) -> Option<&'static str> {
    SHELL_KEYS
        .iter()
        .find_map(|&(key, value)| (key == chord).then_some(value))
}

impl Action {
    // ShortcutCatalog.sections is a subset of the command dispatcher.
    // Keep native menu commands (and their PTY shortcuts) available even
    // when the recorder doesn't list them.
    pub(super) fn listed(self) -> bool {
        !matches!(
            self.command,
            NewSessionOnHost | CloseOtherTabs | NewFloatingPane | CloseOtherPanes
                | AgentRelay | ScrollPage(_) | CopySelection | SelectAll | PasteClipboard
                | ImportThemeFile | ShowHelp
        )
    }

    pub(super) fn group(self) -> Option<&'static str> {
        Some(match self.command {
            ChooseTab(_) => "Go to Tab",
            MoveTab(_) => "Move Tab",
            SplitLeft | SplitColumns | SplitUp | SplitRows | SplitBestFit => "Split Pane",
            FocusPane(_) | FocusNextPane | FocusPreviousPane => "Focus Pane",
            MovePane(_) => "Move Pane",
            _ => return None,
        })
    }
}

#[derive(Debug, Clone, Copy)]
pub(crate) enum SettingsRow {
    Heading {
        section: &'static str,
        title: &'static str,
        show_info: bool,
    },
    Binding(Recording),
    SendKey {
        chord: &'static str,
        key: &'static str,
    },
}
impl SettingsRow {
    pub(crate) fn section(self) -> &'static str {
        match self {
            Self::Heading { section, .. } => section,
            Self::Binding(r) => r.section(),
            Self::SendKey { .. } => "Pane",
        }
    }
}

impl Bindings {
    pub(crate) fn settings_rows(&self, filter: &str, lang: Language) -> Vec<SettingsRow> {
        use SettingsRow::*;
        let mut visible = self.settings_actions(filter, lang).into_iter().peekable();
        let search = file::Search::new(filter);
        let mut rows = Vec::new();
        let mut group = None;
        let file_row = |rows: &mut Vec<SettingsRow>,
                        section: &'static str,
                        title: &'static str,
                        reference: &str| {
            if search.scope(None)
                && search.text(&format!(
                    "{} {} {title} {} {reference}",
                    section,
                    lang.text(section),
                    lang.text(title)
                ))
            {
                rows.push(Heading {
                    section,
                    title,
                    show_info: true,
                });
            }
        };
        // Walk the full catalog so a matching argument-only row survives
        // filtering even if the native actions on either side are hidden.
        for &action in ACTIONS {
            if visible.peek() == Some(&Recording::BuiltIn(action)) {
                if action.group() != group {
                    group = action.group();
                    if let Some(title) = group {
                        rows.push(Heading {
                            section: action.section,
                            title,
                            show_info: !matches!(action.command, ChooseTab(_)),
                        });
                    }
                }
                rows.push(Binding(visible.next().unwrap()));
            }
            match action.command {
                OpenSessionSwitcher => {
                    file_row(&mut rows, "Session", "Go to Session", "session.select")
                }
                ImportThemeFile => {
                    if !self.has_override(action) {
                        file_row(&mut rows, "View", "Import Theme File", "client.theme.import");
                    }
                    file_row(
                        &mut rows,
                        "View",
                        "Switch Appearance Mode",
                        "client.appearance.switch_mode",
                    );
                }
                BalanceSplits => file_row(&mut rows, "Pane", "Resize Pane", "pane.resize"),
                CopyPaneID => {
                    let mut header = false;
                    for &(chord, key) in SHELL_KEYS {
                        if !search.scope(None)
                            || (!search.text(&format!(
                                "Send Key {} key: {key} {}",
                                lang.text("Send Key"),
                                label(chord)
                            )) && !search.keys(chord))
                        {
                            continue;
                        }
                        if !header {
                            rows.push(Heading {
                                section: "Pane",
                                title: "Send Key",
                                show_info: false,
                            });
                            header = true;
                        }
                        rows.push(SendKey { chord, key });
                    }
                    file_row(
                        &mut rows,
                        "Pane",
                        "Send Key to Server",
                        "client.key.forward",
                    );
                }
                PasteClipboard => {
                    file_row(&mut rows, "Keys", "Enter Mode", "client.mode.enter");
                    file_row(&mut rows, "Keys", "Exit Mode", "client.mode.exit");
                    file_row(&mut rows, "Keys", "Exit All Modes", "client.mode.exit_all");
                }
                _ => {}
            }
        }
        rows.extend(visible.map(Binding));
        rows
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn recorder_order_matches_the_mac_catalog_and_its_expanded_variants() {
        // Read the native catalog only in tests. Expand the three indexed
        // groups before comparing the complete ordered lists of action IDs.
        let swift = include_str!("../../../../Sources/Fugue/ShortcutCatalog.swift");
        let catalog = swift.split_once("static let sections:").unwrap().1
            .split_once("static var paletteSections:").unwrap().0
            .replace("Variant(id: \"", ".action(\"");
        let mut expected = Vec::new();
        for part in catalog.split(".action(\"").skip(1) {
            let id = part.split_once('"').unwrap().0;
            if let Some(prefix) = id.strip_suffix(r"\($0)") {
                let count = match prefix {
                    "chooseTab." => 8,
                    "focusPaneDirection." | "movePaneDirection." => 4,
                    _ => panic!("Unknown shortcut variant {prefix}"),
                };
                expected.extend((0..count).map(|n| format!("{prefix}{n}")));
            } else {
                expected.push(id.to_owned());
            }
        }
        let b = Bindings::default();
        let ids = |palette| b.matches("", Language::English, palette)
            .iter().map(|a| a.id).collect::<Vec<_>>();
        assert_eq!(ids(false), expected);
        expected.retain(|id| !id.starts_with("chooseTab."));
        let global = expected.remove(0);
        assert_eq!(global, "toggleVisibility");
        let at = expected.iter().position(|id| id == "grantPermissions").unwrap();
        expected.insert(at + 1, global);
        assert_eq!(ids(true), expected);
    }

    #[test]
    fn import_is_a_file_hint_between_theme_and_appearance_in_both_languages() {
        let b = Bindings::default();
        for (query, language) in [
            ("Import Theme File", Language::English),
            ("client.theme.import", Language::English),
            ("导入主题文件", Language::SimplifiedChinese),
        ] {
            assert!(matches!(b.settings_rows(query, language).as_slice(),
                [SettingsRow::Heading { section: "View", title: "Import Theme File", show_info: true }]));
            assert!(b.settings_actions(query, language).is_empty());
            assert!(b.matches(query, language, true).is_empty());
        }
        let rows = b.settings_rows("", Language::English);
        assert!(rows.windows(3).any(|w| matches!(w, [
            SettingsRow::Binding(Recording::BuiltIn(Action { command: ChangeTheme, .. })),
            SettingsRow::Heading { title: "Import Theme File", .. },
            SettingsRow::Heading { title: "Switch Appearance Mode", .. },
        ])));
    }

    #[test]
    fn menu_shortcuts_still_dispatch_and_overrides_can_be_reset() {
        let b = Bindings::default();
        for a in ACTIONS.iter().copied().filter(|a| !a.listed()) {
            if !a.default.is_empty() {
                assert_eq!(b.lookup(a.default), Some(a));
            }
            let edited = b.edited(a, Edit::Bind(None, "ctrl-f10".into()));
            assert_eq!(edited.lookup("ctrl-f10"), Some(a));
            assert!(edited.settings_actions("", Language::English).contains(&a.into()));
            assert!(!edited.matches("", Language::English, true).contains(&a));
            assert_eq!(edited.edited(a, Edit::Reset), b);
            if a.command == ImportThemeFile {
                assert!(matches!(edited.settings_rows("Import Theme File", Language::English).as_slice(),
                    [SettingsRow::Binding(_)]));
            }
        }
        let tab = b.lookup("ctrl-t").unwrap();
        let copy = b.lookup("ctrl-shift-c").unwrap();
        let taken = b.edited(tab, Edit::Bind(None, "ctrl-shift-c".into()));
        assert!(taken.settings_actions("", Language::English).contains(&copy.into()));
        assert!(taken.keys(copy).is_empty());
        assert_eq!(taken.edited(copy, Edit::Reset).lookup("ctrl-shift-c"), Some(copy));
    }

    #[test]
    fn palette_and_settings_distinguish_direct_close_and_update_commands() {
        let b = Bindings::default();
        let list = b.matches("", Language::English, true);
        let titles: Vec<_> = list.iter().map(|a| a.title).collect();
        assert!(titles.windows(4).any(|w| w
            == [
                "Copy Debug Info",
                "Install Update",
                "Relaunch when Idle",
                "Dismiss Notification"
            ]));
        assert_eq!(b.lookup("ctrl-w").unwrap().command, ClosePane);
        assert_eq!(b.lookup("ctrl-shift-u").unwrap().command, InstallUpdate);
        assert_eq!(
            b.lookup("ctrl-alt-shift-u").unwrap().command,
            RelaunchUpdateWhenIdle
        );
        let direct = list.iter().find(|a| a.command == ClosePaneOnly).unwrap();
        assert_eq!(direct.section, "Pane");
        assert!(b.keys(*direct).is_empty());
        for (query, cmd) in [
            ("关闭窗格", ClosePaneOnly),
            ("安装更新", InstallUpdate),
            ("空闲时重启", RelaunchUpdateWhenIdle),
        ] {
            let hits = b.matches(query, Language::SimplifiedChinese, true);
            assert_eq!(hits.len(), 1);
            assert_eq!(hits[0].command, cmd);
        }
        for query in ["session.select", "前往会话"] {
            assert!(matches!(
                b.settings_rows(query, Language::SimplifiedChinese)
                    .as_slice(),
                [SettingsRow::Heading {
                    section: "Session",
                    title: "Go to Session",
                    show_info: true
                }]
            ));
        }
    }

    #[test]
    fn group_order_is_stable_and_survives_filtering() {
        let b = Bindings::default();
        let rows = b.settings_rows("", Language::English);
        let actions = rows
            .iter()
            .filter_map(|r| match r {
                SettingsRow::Binding(a) => Some(*a),
                _ => None,
            })
            .collect::<Vec<_>>();
        assert_eq!(actions, b.settings_actions("", Language::English));
        for (title, order) in [
            ("Move Tab", vec!["moveTabLeft", "moveTabRight"]),
            (
                "Split Pane",
                vec![
                    "splitLeft",
                    "splitColumns",
                    "splitUp",
                    "splitRows",
                    "splitBestFit",
                ],
            ),
            (
                "Focus Pane",
                vec![
                    "focusPaneDirection.0",
                    "focusPaneDirection.1",
                    "focusPaneDirection.2",
                    "focusPaneDirection.3",
                    "nextPane",
                    "previousPane",
                ],
            ),
            (
                "Move Pane",
                vec![
                    "movePaneDirection.0",
                    "movePaneDirection.1",
                    "movePaneDirection.2",
                    "movePaneDirection.3",
                ],
            ),
        ] {
            let pos = rows
                .iter()
                .position(|r| matches!(r,SettingsRow::Heading{title:t,..} if *t==title))
                .unwrap();
            for (row, id) in rows[pos + 1..].iter().zip(order) {
                assert!(matches!(row,SettingsRow::Binding(Recording::BuiltIn(a)) if a.id==id));
            }
        }
        let rows = b.settings_rows("拆分窗格", Language::SimplifiedChinese);
        assert!(matches!(
            rows.first(),
            Some(SettingsRow::Heading {
                title: "Split Pane",
                ..
            })
        ));
        assert_eq!(rows.len(), 6);
        let rows = b.settings_rows("Focus Pane", Language::English);
        assert_eq!(rows.len(), 7);
        assert_eq!(b.settings_rows("navigation/", Language::English).len(), 0);
    }
    #[test]
    fn file_only_and_shell_rows_survive_key_search_without_recording() {
        let b = Bindings::default();
        assert!(matches!(
            b.settings_rows("pane.resize", Language::English).as_slice(),
            [SettingsRow::Heading {
                show_info: true,
                title: "Resize Pane",
                ..
            }]
        ));
        assert!(matches!(
            b.settings_rows("Ctrl+Left", Language::English).as_slice(),
            [
                SettingsRow::Heading {
                    title: "Send Key",
                    ..
                },
                SettingsRow::SendKey { key: "ctrl+a", .. }
            ]
        ));
        for &(chord, key) in SHELL_KEYS {
            assert_eq!(
                shell_editing_key(&stroke(&gpui::Keystroke::parse(chord).unwrap())),
                Some(key)
            );
        }
        for chord in [
            "ctrl-shift-left",
            "ctrl-alt-left",
            "shift-right",
            "left",
            "alt-backspace",
            "ctrl-delete",
        ] {
            assert_eq!(shell_editing_key(chord), None);
        }
    }
}
