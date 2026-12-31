//! Windows counterpart of DeveloperSettingsView. No server credentials in installation details.
use super::*;
use std::path::{Path, PathBuf};

#[derive(Default)]
pub(super) struct Page {
    installation: Option<Installation>,
    expanded: bool,
}

pub(super) struct Installation {
    pub(super) server: PathBuf,
    pub(super) version: String,
    pub(super) ready: bool,
    pub(super) details: String,
    endpoint: String,
}

impl Installation {
    pub(super) fn inspect(executable: &Path, endpoint: String) -> Self {
        let version = format!("{} ({})", env!("CARGO_PKG_VERSION"), std::env::consts::ARCH);
        let base = executable.parent().unwrap_or_else(|| Path::new("."));
        // The GUI and CLI filenames differ only by case on Windows. Never
        // report the running GUI as a working command-line installation.
        let mut roots = vec![base.join("bin"), base.join("server")];
        if let Some(parent) = base.parent() {
            roots.push(
                parent
                    .join("server")
                    .join(format!("windows-{}", std::env::consts::ARCH)),
            );
        }
        let server_at = |dir: &Path| {
            ["Fugue Server.exe", "fugue-server.exe"].into_iter()
                .map(|name| dir.join(name)).find(|p| p.is_file())
        };
        let root = roots
            .iter()
            .find(|dir| dir.join("fugue.exe").is_file() && server_at(dir).is_some())
            .or_else(|| roots.iter().find(|dir| dir.join("fugue.exe").is_file()))
            .unwrap_or(&roots[0]);
        let cli = root.join("fugue.exe");
        let server = server_at(root).or_else(|| server_at(base))
            .unwrap_or_else(|| root.join("Fugue Server.exe"));
        let ready = cli.is_file() && server.is_file();
        let details = format!(
            "Fugue {version}\nApp: {}\nCLI: {}\nServer: {}\nLocal API: {}",
            executable.display(),
            cli.display(),
            server.display(),
            if endpoint.is_empty() {
                "—"
            } else {
                &endpoint
            }
        );
        Self {
            server,
            version,
            ready,
            details,
            endpoint,
        }
    }
}

impl Page {
    pub(super) fn prepare(&mut self, tab: SettingsTab, connected: bool) {
        if tab != SettingsTab::Developer {
            *self = Self::default();
            return;
        }
        if self
            .installation
            .as_ref()
            .is_none_or(|v| v.endpoint.is_empty() == connected)
        {
            let executable = std::env::current_exe().unwrap_or_else(|_| PathBuf::from("Fugue.exe"));
            self.installation = Some(Installation::inspect(
                &executable,
                if connected {
                    crate::remote::local_endpoint()
                } else {
                    String::new()
                },
            ));
        }
    }
}

impl FugueWorkspace {
    fn dev_toggle(&self, cache: bool, cx: &Context<Self>) -> impl IntoElement {
        let (title, help, selected) = if cache {
            (
                "Cached terminal renderer",
                "Reuse shaped glyphs when redrawing the terminal grid.",
                self.prefs.cached_grid,
            )
        } else {
            (
                "Developer Mode",
                "Expose settings for development and debugging.",
                self.prefs.developer_mode,
            )
        };
        div()
            .flex()
            .items_center()
            .gap(px(8.))
            .min_h(px(if cache { 53. } else { 45. }))
            .py(px(if cache { 10. } else { 6. }))
            .child(
                div().flex_1().min_w_0().child(self.tr(title)).child(
                    div()
                        .mt(px(2.))
                        .text_size(px(11.))
                        .line_height(px(14.))
                        .text_color(self.theme().secondary)
                        .child(self.tr(help)),
                ),
            )
            .child(
                self.settings_switch(title, selected, true, cx.listener(move |this, _, _, cx| {
                    if cache {
                        this.prefs.cached_grid = !this.prefs.cached_grid;
                    } else {
                        this.prefs.developer_mode = !this.prefs.developer_mode;
                    }
                    this.prefs.save();
                    cx.notify();
                })).h(px(17.)),
            )
    }

    pub(super) fn developer_page(&self, cx: &mut Context<Self>) -> gpui::AnyElement {
        let theme = self.theme();
        let section = |title| self.settings_group_title(title).pl(px(10.)).h(px(26.));
        let card = || div().rounded(px(12.)).bg(theme.settings_group_fill()).px(px(10.));
        let row = || {
            div()
                .flex()
                .items_center()
                .min_h(px(39.))
                .gap(px(8.))
                .justify_between()
                .py(px(8.))
        };
        let rule = || div().h(px(1.)).bg(theme.fg_alpha(0.14));
        let hint = |text: String| {
            div()
                .text_size(px(11.))
                .line_height(px(14.))
                .mt(px(3.))
                .text_color(theme.secondary)
                .child(text)
        };
        let link = |id: &'static str, label: &'static str| {
            div()
                .id(id)
                .cursor_pointer()
                .text_color(theme.accent_solid)
                .hover(|v| v.opacity(0.78))
                .active(|v| v.opacity(0.6))
                .flex_shrink_0()
                .child(self.tr(label))
        };
        let mut page = div()
            .pt(px(12.))
            .pb(px(12.))
            .text_size(px(13.))
            .when(!self.prefs.language.is_chinese(), |d| d.font_family("Segoe UI Variable Small").text_size(px(13.25)))
            .line_height(px(17.))
            .child(
                self.anchor(
                    "developer-mode",
                    div()
                        .child(section("Developer"))
                        .child(card().child(self.dev_toggle(false, cx))),
                ),
            );
        if !self.prefs.developer_mode {
            return page.into_any_element();
        }
        let install = self
            .developer
            .installation
            .as_ref()
            .expect("prepared with Settings window");
        let expanded = self.developer.expanded;
        let mut tools = card()
            .child(
                row()
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .child(self.tr("Location"))
                            .child(hint(
                                self.tr("Checks the CLI and server beside this installation.")
                                    .into(),
                            )),
                    )
                    .child(
                        div()
                            .text_color(theme.secondary)
                            .child(self.tr("Fugue tools")),
                    ),
            )
            .child(rule())
            .child(
                row()
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(7.))
                            .child(
                                div()
                                    .size(px(12.))
                                    .rounded_full()
                                    .bg(rgb(if install.ready { 0x34c759 } else { 0xff9500 }))
                                    .flex()
                                    .items_center()
                                    .justify_center()
                                    .text_color(rgb(0xffffff))
                                    .text_size(px(10.))
                                    .child(if install.ready { "✓" } else { "!" }),
                            )
                            .child(self.tr(if install.ready {
                                "Included Fugue ready"
                            } else {
                                "Included tools unavailable"
                            })),
                    )
                    .child(
                        link(
                            "installation-details",
                            if expanded {
                                "Hide Details"
                            } else {
                                "Show Details"
                            },
                        )
                        .on_click(cx.listener(|this, _, _, cx| {
                            this.developer.expanded = !this.developer.expanded;
                            cx.notify();
                        })),
                    ),
            );
        if expanded {
            let details = install.details.clone();
            tools = tools.child(rule()).child(
                div()
                    .py(px(9.))
                    .child(
                        div()
                            .font_family("Consolas")
                            .text_size(px(11.))
                            .line_height(px(15.))
                            .child(details.clone()),
                    )
                    .child(
                        link("copy-installation", "Copy Details")
                            .mt(px(8.))
                            .on_click(move |_, _, cx| {
                                cx.write_to_clipboard(ClipboardItem::new_string(details.clone()))
                            }),
                    ),
            );
        }
        let endpoint = install.endpoint.clone();
        let api = card().child(
            row()
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .child(self.tr("Local API URL"))
                        .child(hint(if endpoint.is_empty() {
                            self.tr("Unavailable in this launch").into()
                        } else {
                            endpoint.clone()
                        })),
                )
                .child(link("copy-api", "Copy endpoint").when_else(
                    endpoint.is_empty(),
                    |d| d.opacity(0.38).cursor_default(),
                    |d| {
                        d.on_click(move |_, _, cx| {
                            cx.write_to_clipboard(ClipboardItem::new_string(endpoint.clone()))
                        })
                    },
                )),
        );
        page = page
            .child(
                div().mt(px(30.)).child(section("App Version")).child(
                    card().child(
                        row().child(self.tr("Version")).child(
                            div()
                                .text_color(theme.secondary)
                                .child(install.version.clone()),
                        ),
                    ),
                ),
            )
            .child(
                self.anchor(
                    "developer-installation",
                    div()
                        .mt(px(30.))
                        .child(section("Fugue Installation"))
                        .child(tools),
                ),
            )
            .child(self.anchor(
                "developer-local-api",
                div().mt(px(30.)).child(section("Local API")).child(api),
            ))
            .child(
                self.anchor(
                    "developer-experimental",
                    div()
                        .mt(px(30.))
                        .child(section("Experimental"))
                        .child(card().child(self.dev_toggle(true, cx))),
                ),
            );
        page.into_any_element()
    }
}

#[test]
fn installation_requires_both_tools_and_distinguishes_gui() {
    let dir = tempfile::tempdir().unwrap();
    let exe = dir.path().join("Fugue.exe");
    std::fs::write(&exe, b"").unwrap();
    std::fs::write(dir.path().join("fugue-server.exe"), b"").unwrap();
    assert!(!Installation::inspect(&exe, String::new()).ready);
    std::fs::create_dir(dir.path().join("bin")).unwrap();
    std::fs::write(dir.path().join("bin/fugue.exe"), b"").unwrap();
    let install = Installation::inspect(&exe, "example".into());
    assert!(install.ready && install.details.contains("Local API: example"));
    let bundled = dir.path().join("bin/Fugue Server.exe");
    std::fs::write(&bundled, b"").unwrap();
    assert_eq!(Installation::inspect(&exe, String::new()).server, bundled);
}

#[test]
fn old_preferences_and_disabled_renderer() {
    let mut prefs: FuguePreferences = serde_json::from_str("{}").unwrap();
    assert!(!prefs.developer_mode && !prefs.cached_grid);
    prefs.cached_grid = true;
    let loaded: FuguePreferences =
        serde_json::from_value(serde_json::to_value(&prefs).unwrap()).unwrap();
    assert!(!loaded.developer_mode && loaded.cached_grid);
}
