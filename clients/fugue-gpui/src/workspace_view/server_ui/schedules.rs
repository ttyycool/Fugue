use super::*;

// The scheduler removes the task but retains its settled run records.
// Keep the hover text and the confirmation consistent.
const DELETE_MESSAGE: &str =
    "This scheduled task will be removed and will no longer run. Existing run history is kept.";

fn task_toggle(task: &Value) -> (&'static str, &'static str) {
    if task["state"] == "active" {
        ("Pause", "feishu.schedule.pause")
    } else {
        ("Resume", "feishu.schedule.resume")
    }
}

// A refreshed report can arrive between the last painted frame and mouse-up.
pub(super) fn accepts_command(schedule: &Schedule, id: &str, method: &str) -> bool {
    !id.is_empty() && schedule.tasks.iter().any(|task| {
        task["id"] == id && (method == "feishu.schedule.run" || method == task_toggle(task).1)
    })
}

impl FugueWorkspace {
    // SettingsCardSection reserves the accessory column alongside both
    // lines. Align the first baseline with the 24pt buttons on the right.
    fn schedule_heading(&self, title: &'static str, subtitle: &'static str, buttons: bool) -> gpui::Div {
        div()
            .w_full()
            .px(px(10.))
            .mb(px(10.))
            .flex()
            .items_start()
            .gap(px(8.))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .when(buttons, |d| d.pt(px(3.)))
                    .child(self.settings_group_title(title).line_height(px(18.)))
                    .child(self.detail(self.tr(subtitle)).mt(px(2.))),
            )
    }

    pub(super) fn schedules(&self, r: &Report, cx: &mut Context<Self>) -> gpui::AnyElement {
        let content = self.schedule_content(r, cx);
        self.anchor("feishu-scheduled-tasks", div().child(content)).into_any_element()
    }

    fn schedule_content(&self, r: &Report, cx: &mut Context<Self>) -> gpui::AnyElement {
        if !r.features.schedules {
            return self.panel().py(px(10.)).child(self.detail(self.tr(
                "This Fugue Server does not run scheduled tasks. Update it to manage them here."
            ))).into_any_element();
        }
        let s = &self.services;
        let bot = match &r.bot {
            Ok(b) => b,
            Err(e) => return self.server_error(e.to_string(), cx).into_any_element(),
        };
        if bot.availability != Availability::Enabled {
            let (title, detail) = if bot.availability == Availability::Paused {
                ("Enable Feishu to use Scheduled Tasks","The Feishu bridge is currently paused. Enable it in Integrations › Feishu to manage and run scheduled tasks.")
            } else {
                ("Connect Feishu to use Scheduled Tasks","Scheduled tasks require a connected Feishu bot. Connect your bot in Integrations › Feishu first.")
            };
            // Align the Latin text block with the icon. The small Feishu
            // button is two points shorter than a regular form control.
            let latin = !self.prefs.language.is_chinese();
            let light = latin && !self.theme().dark;
            let open = self.button(
                "open-feishu",
                "Go to Feishu Settings",
                Action::Go(ServiceLink::Feishu),
                false,
                cx,
            )
            .when(latin, |d| d.h(px(22.)))
            .when(light, |d| d.text_color(self.theme().fg_alpha(0.95)));
            return self
                .panel()
                .px(px(12.))
                .py(px(14.))
                .flex()
                .gap(px(12.))
                .child(schedule_icon(34.))
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .pr(px(20.))
                        .when(latin, |d| d.pt(px(1.)))
                        .child(
                            div()
                                .font_weight(FontWeight::MEDIUM)
                                .line_height(px(16.))
                                .when(light, |d| d.text_color(self.theme().fg_alpha(0.93)))
                                .child(self.tr(title)),
                        )
                        .child(
                            self.detail(self.tr(detail))
                                .mt(px(if latin { 3. } else { 4. }))
                                .when(latin, |d| d.text_size(px(11.2)))
                                .when(light, |d| d.text_color(self.theme().secondary.opacity(0.86))),
                        )
                        .child(div().flex().mt(px(if latin { 10. } else { 8. })).child(open)),
                )
                .into_any_element();
        }
        let model = match &r.schedule {
            Ok(v) => v,
            Err(e) => return self.server_error(e.to_string(), cx).into_any_element(),
        };
        let mut card = self.panel();
        if model.tasks.is_empty() {
            card=card.child(self.detail(self.tr("No scheduled tasks yet. Add one to run an agent on a schedule and post its run to Feishu.")).py(px(10.)));
        }
        let local = presentation::local_zone();
        for (i, task) in model.tasks.iter().enumerate() {
            card = card.child(self.task_row(i, task, &local, cx));
        }
        let enabled = model.tasks.iter().filter(|t| t["state"] == "active").count();
        let count_tip = self.tr("Enabled tasks / all tasks");
        let theme = self.theme();
        let header = self.schedule_heading(
            "Scheduled Tasks",
            "Run recurring cron, interval, or one-shot Feishu agent tasks with optional China statutory workday calendar filtering",
            true,
        )
        .when(!model.tasks.is_empty(), |v| {
            v.child(
                self.detail(format!("{enabled}/{}", model.tasks.len()))
                    .id("enabled-task-count")
                    .mt(px(5.))
                    .font_family("Consolas")
                    .font_weight(FontWeight::MEDIUM)
                    .flex_shrink_0()
                    .tooltip(move |_, cx| update_notice::detail(count_tip, theme, cx)),
            )
        })
        .child(self.button("add-task", "Add Task…", Action::Edit(String::new()), false, cx));
        let mut root = div().child(header).child(card);
        if let Some(text) = model.today.as_ref().and_then(|today| self.calendar_status(today)) {
            root = root.child(
                self.detail(text)
                    .text_size(px(10.))
                    .line_height(px(13.))
                    .px(px(10.))
                    .mt(px(10.)),
            );
        }
        if let Some(d) = &s.defaults {
            root = root.child(self.schedule_defaults(d, &bot.schedule, model, cx));
        }
        root.into_any_element()
    }
    fn task_row(&self, i: usize, task: &Value, local: &str, cx: &mut Context<Self>) -> gpui::Div {
        let t = self.theme();
        let id = string(task, "id").to_owned();
        // Keep hover, press and tooltip state with the task if a server
        // refresh inserts, removes or reorders rows while a button is down.
        let button_id = |action: &str| SharedString::from(format!("schedule-{id}-{action}"));
        let delete_tip = self.tr(DELETE_MESSAGE);
        let (toggle_title, toggle_method) = task_toggle(task);
        let expired=self.services.report.as_ref().and_then(|r|r.schedule.as_ref().ok())
            .is_some_and(|schedule|schedule.expired.contains(&id));
        div()
            .py(px(11.))
            .when(i > 0, |d| d.border_t_1().border_color(t.fg_alpha(0.07)))
            .child(self.task_heading(task,expired))
            .child(self.task_details(task, local).mt(px(4.)))
            .child(
                div()
                    .mt(px(8.)).pl(px(13.))
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .flex_wrap()
                    .child(self.button(
                        button_id("run"),
                        "Run Now",
                        Action::Task("feishu.schedule.run", id.clone()),
                        false,
                        cx,
                    ))
                    .child(self.button(
                        // A held Pause must not turn into Resume on refresh.
                        button_id(toggle_method),
                        toggle_title,
                        Action::Task(toggle_method, id.clone()),
                        false,
                        cx,
                    ))
                    .child(self.button(button_id("edit"), "Edit", Action::Edit(id.clone()), false, cx))
                    .child(self.button(button_id("runs"), "Runs", Action::Runs(id.clone()), false, cx))
                    .child(div().flex_1().min_w(px(8.)))
                    .child(
                        self.button(button_id("delete"), "Delete", Action::Delete(id), false, cx)
                            .text_color(presentation::ScheduleTone::Critical.color(t))
                            .tooltip(move |_, cx| update_notice::detail(delete_tip, t, cx)),
                    ),
            )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_refresh_cannot_reverse_a_held_action_or_run_a_removed_task() {
        let mut schedule = Schedule {
            tasks: vec![json!({"id":"first","state":"active"}), json!({"id":"other","state":"paused"})],
            ..Default::default()
        };
        let (title, pause) = task_toggle(&schedule.tasks[0]);
        assert_eq!(title, "Pause");
        schedule.tasks.reverse();
        assert!(accepts_command(&schedule, "first", pause));
        assert!(!accepts_command(&schedule, "other", pause));
        for state in ["paused", "completed"] {
            schedule.tasks[1]["state"] = json!(state);
            let (title, resume) = task_toggle(&schedule.tasks[1]);
            assert_eq!(title, "Resume");
            assert_ne!(pause, resume);
            assert!(!accepts_command(&schedule, "first", pause));
            assert!(accepts_command(&schedule, "first", resume));
            assert!(accepts_command(&schedule, "first", "feishu.schedule.run"));
        }
        schedule.tasks.pop();
        assert!(!accepts_command(&schedule, "first", "feishu.schedule.run"));
        assert!(!accepts_command(&schedule, "other", "feishu.schedule.delete"));
    }
}

mod sheet;
mod picker;
pub(super) use picker::{Menu, Picker};
mod presentation;
mod history;
pub(super) mod scroll;
pub(super) use history::Dialog;

mod defaults;

mod preview;
pub(super) use preview::Preview;
pub(super) use sheet::ErrorSelection;
