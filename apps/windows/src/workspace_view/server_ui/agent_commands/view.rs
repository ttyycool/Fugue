use super::*;
use commands::Finding;
use Action::Command;
use Edit::*;

fn tile(agent: &str, dark: bool, side: f32) -> impl IntoElement {
    let exe = if agent == "cursor" {
        "cursor-agent"
    } else {
        agent
    };
    crate::program::tile(crate::program::program(exe), dark, false, true)
        .size(px(side))
        .flex_shrink_0()
}

impl FugueWorkspace {
    pub(in crate::workspace_view::server_ui) fn command_link(
        &self,
        report: &Report,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        let t = self.theme();
        let count = match &report.commands {
            Ok(Some(r)) if r.commands.is_empty() => self.tr("None registered").to_string(),
            Ok(Some(r)) => self
                .tr("%d registered")
                .replace("%d", &r.commands.len().to_string()),
            _ => String::new(),
        };
        div()
            .id("agent-commands-open")
            .w_full()
            .border_t_1()
            .border_color(t.fg_alpha(0.08))
            .py(px(9.))
            .flex()
            .gap(px(8.))
            .items_center()
            .cursor_pointer()
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .child(self.tr("Agent Commands"))
                    .child(
                        self.detail(self.tr("Agents started with your own alias or script"))
                            .mt(px(2.)),
                    ),
            )
            .child(self.detail(count))
            .child(div().text_size(px(18.)).text_color(t.secondary).child("›"))
            .on_click(cx.listener(|v, _, _, cx| {
                if v.settings_page == SettingsTab::Integrations && !v.services.has_sheet() {
                    v.open_settings_page(SettingsTab::AgentCommands);
                    cx.notify();
                }
            }))
    }

    fn command_badge(&self, label: &str, tone: Option<Finding>) -> gpui::Div {
        let t = self.theme();
        let ink = match tone {
            None => t.secondary,
            Some(Finding::Works | Finding::Unknown) => {
                rgb(if t.dark { 0x4ade80 } else { 0x15803d }).into()
            }
            Some(Finding::Missing | Finding::Failed) => {
                rgb(if t.dark { 0xf87171 } else { 0xc62828 }).into()
            }
            _ => rgb(if t.dark { 0xfbbf24 } else { 0xb45309 }).into(),
        };
        div()
            .px(px(6.))
            .py(px(1.))
            .flex_shrink_0()
            .rounded_full()
            .text_size(px(10.5))
            .line_height(px(15.))
            .bg(ink.opacity(0.1))
            .text_color(ink)
            .font_weight(FontWeight::MEDIUM)
            .child(label.to_string())
    }

    pub(in crate::workspace_view::server_ui) fn commands_page(
        &self,
        report: &Report,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let t = self.theme();
        let page = &self.services.commands;
        let list=match &report.commands {
            Ok(None)=>return self.panel().child(self.detail(self.tr("This Fugue Server does not keep agent commands. Update it to register them here.")).py(px(14.))).into_any_element(),
            Err(e)=>return self.server_error(e.to_string(),cx).into_any_element(),
            Ok(Some(list))=>list,
        };
        let add = self.button(
            "agent-command-add",
            "Add Command…",
            Command(New),
            list.commands.is_empty(),
            cx,
        );
        if list.commands.is_empty() {
            let empty=self.panel().flex().items_center().gap(px(16.)).py(px(14.))
                .child(self.detail(self.tr("Register your own alias or script for a coding agent, to choose it for new sessions and reopen its sessions with it.")).flex_1().min_w_0())
                .child(add.flex_shrink_0());
            return self.anchor("agent-commands", empty).into_any_element();
        }
        let mut card = self.panel();
        for (i, item) in list.commands.iter().enumerate() {
            let id = &item.id;
            let checking = matches!(&page.pending,Some(Request::CheckRow(x,_)) if &x.id==id);
            let check = page
                .checks
                .get(id)
                .filter(|(old, _)| old == item)
                .map(|(_, c)| c);
            let folder = item.config_dir.as_deref().unwrap_or_default();
            let title = item.display_name.clone();
            let mut row = div()
                .w_full()
                .flex()
                .items_center()
                .gap(px(7.))
                .child(crate::program::command_tile(
                    crate::program::program(if item.agent == "cursor" { "cursor-agent" } else { &item.agent }),
                    t.dark, &item.display_name, 20., t.foreground, t.surface,
                ))
                .child(
                    div()
                        .id(("command-name", i))
                        .min_w_0()
                        .truncate()
                        .font_weight(FontWeight::MEDIUM)
                        .tooltip(move |_, cx| update_notice::detail(title.clone(), t, cx))
                        .child(item.display_name.clone()),
                )
                .child(self.command_badge(commands::name(&item.agent), None));
            if let Some(c) = check {
                let finding = c.finding(&item.agent, folder);
                row = row.child(self.command_badge(self.tr(finding.label()), Some(finding)));
            }
            row = row
                .child(div().flex_1())
                .child(
                    self.button(
                        ("command-check", i),
                        if checking { "…" } else { "Check" },
                        Command(CheckRow(id.clone())),
                        false,
                        cx,
                    )
                    .min_w(px(52.)),
                )
                .child(self.button(
                    ("command-edit", i),
                    "Edit",
                    Command(Change(id.clone())),
                    false,
                    cx,
                ))
                .child(self.button(
                    ("command-remove", i),
                    "Remove",
                    Command(Remove(id.clone())),
                    false,
                    cx,
                ));
            let mut block = div()
                .w_full()
                .py(px(8.))
                .when(i > 0, |d| d.border_t_1().border_color(t.fg_alpha(0.08)))
                .child(row);
            if let Some(check) = check {
                if page.opened.as_ref() == Some(id) {
                    block = block.child(
                        self.finding_box(check, &item.agent, folder, true, cx)
                            .mt(px(6.)),
                    );
                } else if let Some(note) = self.finding_note(check, &item.agent, folder, true) {
                    block = block.child(self.detail(note).mt(px(4.)));
                }
            }
            card = card.child(block);
        }
        let head = div()
            .flex()
            .items_center()
            .justify_between()
            .px(px(9.))
            .pb(px(7.))
            .child(
                div()
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(self.tr("Registered")),
            )
            .child(add);
        self.anchor("agent-commands",div().child(head).child(card)
            .child(self.detail(self.tr("The usual commands, such as claude, codex and agy, need no registering: Fugue knows them.")).mt(px(9.)).px(px(10.)))).into_any_element()
    }

    fn finding_note(
        &self,
        c: &commands::Check,
        agent: &str,
        folder: &str,
        saved: bool,
    ) -> Option<String> {
        let msg=match c.finding(agent,folder) {
            Finding::Works=>return None,
            Finding::Missing=>if saved{"It may have been renamed or deleted. Enter its present name, then check again."}else{"Check the spelling, and whether a new terminal knows it. You can save it as it is."},
            Finding::Failed=>if saved{"The command ended before its agent had started. Run it in a terminal to see why."}else{"Run it in a terminal to see why. You can save it as it is."},
            Finding::Unreadable=>"Fugue does not start it while a folder is filled in. Leave the folder empty to start it unchecked.",
            Finding::Unknown if agent.is_empty()=>"Choose one above.",
            Finding::Unknown=>return Some(self.tr("Fugue goes by your choice, %@.").replace("%@",commands::name(agent))),
            Finding::OtherAgent=>return Some(self.tr(if saved{"%@ is registered, the check found %@."}else{"You chose %@, the check found %@"})
                .replacen("%@",commands::name(agent),1).replacen("%@",commands::name(c.agent.as_deref().unwrap_or_default()),1)),
            Finding::OtherFolder=>return Some(self.tr(if saved{"%@ is registered, the check found %@. Fugue does not start it while they differ. Correct the command or the folder."}else{"%@ is filled in, the check found %@. Fugue does not start it while they differ. Correct the command or the folder."})
                .replacen("%@",folder,1).replacen("%@",c.config_dir.as_deref().unwrap_or_default(),1)),
        };
        Some(self.tr(msg).into())
    }

    fn finding_box(
        &self,
        c: &commands::Check,
        agent: &str,
        folder: &str,
        saved: bool,
        cx: &mut Context<Self>,
    ) -> gpui::Div {
        let t = self.theme();
        let f = c.finding(agent, folder);
        let headline = match f {
            Finding::Works => "It can be used",
            Finding::Unknown => "It runs, but does not say which agent it is",
            Finding::Failed => "It ended before its agent had started",
            Finding::OtherFolder if saved => "The config folder is not the registered one",
            Finding::OtherFolder => "The config folder is not the one filled in",
            Finding::Unreadable => "Its config folder could not be read",
            _ => f.label(),
        };
        let mut block = div()
            .w_full()
            .p(px(10.))
            .bg(t.fg_alpha(0.055))
            .rounded(px(8.))
            .text_size(px(11.5))
            .line_height(px(15.))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .child(self.command_badge(self.tr(headline), Some(f)))
                    .child(div().flex_1())
                    .when(saved, |d| {
                        d.child(self.button("command-hide", "Hide", Command(Collapse), false, cx))
                    }),
            );
        if let Some(note) = self.finding_note(c, agent, folder, saved) {
            block = block.child(self.detail(note).mt(px(4.)));
        }
        if !matches!(f, Finding::Missing | Finding::Failed) {
            let models = c
                .models
                .map(|n| self.tr("%d models").replace("%d", &n.to_string()))
                .unwrap_or_else(|| {
                    self.tr(if c.agent.is_none() && agent.is_empty() {
                        "Listed once an agent is chosen"
                    } else {
                        "None found"
                    })
                    .into()
                });
            for (label, value) in [
                (
                    "Agent",
                    c.agent
                        .as_deref()
                        .map(commands::name)
                        .unwrap_or(self.tr("Not recognized")),
                ),
                (
                    "Version",
                    c.version.as_deref().unwrap_or(self.tr("Not read")),
                ),
                (
                    "Config Folder",
                    c.config_dir.as_deref().unwrap_or(self.tr("Not read")),
                ),
                ("Models", models.as_str()),
            ] {
                let shown = value.to_owned();
                block = block.child(
                    div()
                        .mt(px(3.))
                        .flex()
                        .items_center()
                        .gap(px(8.))
                        .child(
                            div()
                                .w(px(88.))
                                .text_color(t.secondary)
                                .child(self.tr(label)),
                        )
                        .child(
                            div()
                                .id(label)
                                .min_w_0()
                                .flex_1()
                                .truncate()
                                .child(shown.clone())
                                .tooltip(move |_, cx| update_notice::detail(shown.clone(), t, cx)),
                        ),
                );
            }
        }
        block
    }

    fn command_field(
        &self,
        key: Field,
        label: &'static str,
        value: &str,
        hint: &str,
        cx: &Context<Self>,
    ) -> gpui::Div {
        let t = self.theme();
        let active = self.services.focus == Some(key);
        let menu = self.services.commands.menu.is_some();
        div()
            .flex()
            .w_full()
            .items_center()
            .gap(px(8.))
            .child(div().w(px(86.)).flex_shrink_0().child(self.tr(label)))
            .child(
                div()
                    .id(("command-input", key as usize))
                    // A custom line measures to zero in an auto-sized scroll column.
                    // Reserve the full input width used by the agent menu.
                    .w(px(350.))
                    .min_w_0()
                    .h(px(25.))
                    .flex()
                    .items_center()
                    .px(px(7.))
                    .when(key != CommandName, |d| d.font_family("Consolas"))
                    .rounded(px(6.))
                    .bg(t.surface)
                    .border_1()
                    .border_color(if active {
                        t.accent_solid
                    } else {
                        t.fg_alpha(0.15)
                    })
                    .cursor_text()
                    .overflow_hidden()
                    .child(
                        self.services.form_lines[key as usize]
                            .field(value, hint, active, false, false, 11.8, t),
                    )
                    .when(!menu, |d| {
                        d.on_mouse_down(
                            MouseButton::Left,
                            cx.listener(move |v, e, _, cx| v.service_field_down(key, e, cx)),
                        )
                    }),
            )
    }

    fn command_editor(&self, d: &Draft, cx: &mut Context<Self>) -> gpui::Div {
        let t = self.theme();
        let tint = self.settings_tint(&t);
        let s = &self.services;
        let checking = matches!(s.commands.pending, Some(Request::Check(_)));
        let list = s.registry();
        let duplicate = list.is_some_and(|r| d.duplicate(r));
        let hint = if d.command.trim().is_empty() {
            self.tr("Same as the command")
        } else {
            d.command.trim()
        };
        let folder = AGENTS
            .iter()
            .find(|a| a.0 == d.agent)
            .unwrap_or(&AGENTS[0])
            .2;
        let registered = d.original.is_some();
        let selected = !d.agent.is_empty();
        let agent_menu = div()
            .flex()
            .items_center()
            .gap(px(8.))
            .h(px(25.))
            .child(div().w(px(86.)).child(self.tr("Agent")))
            .child(
                div()
                    .id("command-agent")
                    .flex_1()
                    .h_full()
                    .flex()
                    .items_center()
                    .gap(px(7.))
                    .px(px(8.))
                    .bg(t.surface)
                    .border_1()
                    .border_color(t.fg_alpha(0.13))
                    .rounded(px(6.))
                    .cursor_pointer()
                    .when(selected, |el| el.child(tile(&d.agent, t.dark, 15.)))
                    .child(
                        div()
                            .flex_1()
                            .when(!selected, |e| e.text_color(t.secondary))
                            .child(if selected {
                                commands::name(&d.agent).to_owned()
                            } else {
                                self.tr("Choose…").into()
                            }),
                    )
                    .child(div().text_color(t.secondary).child("⌄"))
                    .on_click(cx.listener(|v, _, _, cx| v.service_action(Command(Menu), cx))),
            );
        let mut card = self
            .panel()
            .flex()
            .flex_col()
            .gap(px(10.))
            .py(px(12.))
            .flex_shrink_0()
            .child(self.command_field(
                CommandText,
                "Command",
                &d.command,
                "claude-work --profile team",
                cx,
            ))
            .when(duplicate, |el| {
                el.child(
                    self.detail(self.tr("This command is already registered."))
                        .ml(px(94.))
                        .text_color(rgb(0xe58926)),
                )
            })
            .child(self.command_field(CommandName, "Display Name", &d.name, hint, cx))
            .child(agent_menu)
            .child(self.command_field(CommandFolder, "Config Folder", &d.folder, folder, cx));
        let compares = !selected || list.is_some_and(|r| r.config_dir_checked.contains(&d.agent));
        let mut notes = div().ml(px(94.)).flex().flex_col().gap(px(4.));
        if !compares {
            notes = notes.child(self.detail(self.tr(
                "Fugue cannot read this agent's config folder yet, so it does not compare it.",
            )));
        } else {
            if d.check
                .as_ref()
                .is_some_and(|c| c.finding(&d.agent, &d.folder) == Finding::OtherFolder)
            {
                notes = notes.child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(6.))
                        .child(
                            self.detail(self.tr("Differs from what the check read."))
                                .text_color(rgb(0xe58926)),
                        )
                        .child(
                            div()
                                .id("command-use-folder")
                                .text_size(px(11.))
                                .cursor_pointer()
                                .text_color(tint)
                                .child(self.tr("Use What Was Read"))
                                .on_click(cx.listener(|v, _, _, cx| {
                                    v.service_action(Command(UseFolder), cx)
                                })),
                        ),
                );
            } else {
                notes = notes.child(self.detail(self.tr(if d.folder_read {
                    "Read by the check"
                } else {
                    "Optional. While it is empty, a check fills it in."
                })));
            }
            notes=notes.child(self.detail(self.tr("With it, Fugue also recognizes sessions you start by typing the command in a terminal.")));
        }
        card = card.child(notes);
        let mut body = div()
            .id("command-body")
            .min_h_0()
            .overflow_y_scroll()
            .p(px(18.))
            .child(card);
        if let Some(c) = &d.check {
            body = body.child(
                self.finding_box(c, &d.agent, &d.folder, false, cx)
                    .mt(px(10.)),
            );
        }
        let stale = d
            .original
            .as_ref()
            .is_some_and(|old| list.is_none_or(|r| r.get(&old.id) != Some(old)));
        if let Some(msg) = d
            .problem
            .as_ref()
            .or(s.error.as_ref())
            .cloned()
            .or_else(|| stale.then(|| self.tr("The command is no longer registered.").to_string()))
        {
            body = body.child(self.detail(msg).mt(px(8.)).text_color(rgb(0xe04848)));
        }
        let header = div()
            .flex()
            .flex_shrink_0()
            .items_center()
            .gap(px(9.))
            .border_b_1()
            .border_color(t.border)
            .px(px(20.))
            .h(px(46.))
            .child(
                div()
                    .text_color(tint)
                    .text_size(px(18.))
                    .child(if registered { "✎" } else { "+" }),
            )
            .child(
                div()
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_size(px(15.))
                    .child(self.tr(if registered {
                        "Edit Command"
                    } else {
                        "Add Command"
                    })),
            );
        let footer = div()
            .flex()
            .flex_shrink_0()
            .items_center()
            .px(px(20.))
            .py(px(12.))
            .gap(px(8.))
            .border_t_1()
            .border_color(t.border)
            .child(self.button(
                "command-check",
                if checking { "Checking…" } else { "Check" },
                Command(Check),
                false,
                cx,
            ))
            .child(div().flex_1())
            .child(self.button("command-cancel", "Cancel", Command(Cancel), false, cx))
            .child(self.button("command-save", "Save", Command(Save), true, cx));
        div()
            .w(px(500.))
            .max_w_full()
            .max_h_full()
            .flex()
            .flex_col()
            .child(header)
            .child(body)
            .child(footer)
    }

    pub(in crate::workspace_view) fn command_sheet(
        &self,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let page = &self.services.commands;
        let t = self.theme();
        let p = page.progress;
        let content = match page.sheet.as_ref()? {
            Sheet::Form(d) => self.command_editor(d, cx),
            Sheet::Remove(item) => {
                let mut alert=div().w(px(336.)).p(px(20.)).flex().flex_col().gap(px(12.))
                    .child(div().text_size(px(15.)).font_weight(FontWeight::SEMIBOLD).truncate().child(self.tr("Remove %@?").replace("%@",&item.display_name)))
                    .child(self.detail(self.tr("Only the entry is removed, not the command. Sessions started with it are not reopened by themselves after a restart.")));
                if let Some(e) = &self.services.error {
                    alert = alert.child(self.detail(e.clone()).text_color(rgb(0xe04848)));
                }
                alert.child(
                    div()
                        .flex()
                        .justify_end()
                        .gap(px(8.))
                        .child(self.button("command-keep", "Cancel", Command(Cancel), false, cx))
                        .child(
                            self.button("command-delete", "Remove", Command(Confirm), true, cx)
                                .bg(rgb(0xd83732))
                                .text_color(gpui::white()),
                        ),
                )
            }
        };
        let mut sheet = div()
            .relative()
            .id("agent-command-sheet")
            .flex()
            .flex_col()
            .max_h_full()
            .max_w_full()
            .bg(t.window_surface)
            .opacity(p)
            .bottom(px(18. * (1. - p)))
            .rounded(px(14.))
            .border_1()
            .border_color(t.fg_alpha(0.13))
            .shadow_lg()
            .text_size(px(13.))
            .text_color(t.foreground)
            .child(content);
        if let Some(index) = page.menu {
            let mut menu = div()
                .absolute()
                .top(px(148.))
                .left(px(123.))
                .w(px(230.))
                .p(px(4.))
                .occlude()
                .bg(t.raised_surface)
                .shadow_lg()
                .border_1()
                .border_color(t.border)
                .rounded(px(8.));
            for (i, (id, label, _)) in AGENTS.iter().copied().enumerate() {
                let chosen = page.draft().is_some_and(|d| d.agent == id);
                menu = menu.child(
                    div()
                        .id(("command-choice", i))
                        .h(px(26.))
                        .rounded(px(5.))
                        .px(px(7.))
                        .flex()
                        .gap(px(8.))
                        .items_center()
                        .when(i == index, |d| {
                            d.bg(self.settings_tint(&t)).text_color(t.accent_on_solid)
                        })
                        .child(tile(id, t.dark, 15.))
                        .child(div().flex_1().child(label))
                        .when(chosen, |d| d.child("✓"))
                        .on_mouse_move(cx.listener(move |v, _, _, cx| {
                            if v.services.commands.menu.is_some_and(|x| x != i) {
                                v.services.commands.menu = Some(i);
                                cx.notify();
                            }
                        }))
                        .on_click(
                            cx.listener(move |v, _, _, cx| v.service_action(Command(Pick(i)), cx)),
                        ),
                );
            }
            sheet = sheet
                .child(
                    div()
                        .id("agent-command-menu-scrim")
                        .absolute()
                        .inset_0()
                        .occlude()
                        .on_click(cx.listener(|v, _, _, cx| v.service_action(Command(Menu), cx))),
                )
                .child(menu);
        }
        Some(
            div()
                .absolute()
                .inset_0()
                .p(px(12.))
                .occlude()
                .bg(gpui::black().opacity(0.24 * p))
                .flex()
                .items_center()
                .justify_center()
                .on_mouse_move(cx.listener(|v, e: &MouseMoveEvent, _, cx| {
                    if let Some((line, value, _)) = v.services.active_line() {
                        if line.drag(value, e) {
                            cx.notify();
                        }
                    }
                }))
                .on_mouse_up(
                    MouseButton::Left,
                    cx.listener(|v, _, _, _| {
                        if let Some((line, _, _)) = v.services.active_line() {
                            line.release();
                        }
                    }),
                )
                .child(sheet)
                .into_any_element(),
        )
    }
}
