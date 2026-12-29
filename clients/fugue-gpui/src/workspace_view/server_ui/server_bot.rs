//! Additional rows shown only by the standalone server settings window.
use super::*;
use fugue_feishu::schedule::types::LauncherAgent;

const LAUNCHER_HINT: &str =
    "The agent the launcher card picks first when you start a session from Feishu (/new).";
const CONTROL_HINT: &str =
    "Messages from you and granted collaborators start agents and type into terminals.";
const OWNER_HINT: &str = "Set when you first message the bot. Only the owner and granted collaborators can control agents from Feishu.";

pub(super) fn launcher_id(bot: &Bot) -> &str {
    bot.bridge["default_launcher_agent"]
        .as_str()
        .unwrap_or("codex")
}

#[derive(Default)]
pub(super) struct OwnerLabel {
    line: settings_line::Line,
    selected: Option<String>,
    #[cfg(feature = "visual-tests")]
    copied: Option<String>,
    #[cfg(feature = "visual-tests")]
    centers: [std::rc::Rc<std::cell::Cell<f32>>; 3],
}

impl OwnerLabel {
    pub(super) fn clear(&mut self) {
        if self.selected.take().is_some() {
            self.line.focus("", false);
        }
    }
}

impl State {
    pub(super) fn enabled_bot(&self) -> Option<&Bot> {
        self.bot()
            .filter(|b| !self.unavailable() && b.availability == Availability::Enabled)
    }

    pub(super) fn launcher_patch(&self, app_id: Option<&str>, id: &str) -> Option<Value> {
        let bot = self.enabled_bot()?;
        if self.loading
            || bot.app_id != app_id?
            || launcher_id(bot) == id
            || !LauncherAgent::ALL.iter().any(|agent| agent.raw() == id)
        {
            return None;
        }
        Some(json!({"bridge":{"default_launcher_agent":id}}))
    }

    pub(super) fn sync_owner_label(&mut self) {
        if let Some(value) = self.owner_label.selected.as_deref() {
            if self.enabled_bot().is_none_or(|bot| bot.owner != value) {
                self.owner_label.clear();
            }
        }
    }

    pub(in crate::workspace_view) fn drag_owner_text(&mut self, event: &MouseMoveEvent) -> bool {
        let label = &mut self.owner_label;
        label
            .selected
            .as_ref()
            .is_some_and(|value| label.line.drag(value, event))
    }

    pub(in crate::workspace_view) fn release_owner_text(&mut self) {
        self.owner_label.line.release();
    }
}

impl FugueWorkspace {
    pub(super) fn owner_key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        let label = &mut self.services.owner_label;
        let Some(text) = label.selected.as_mut() else {
            return false;
        };
        match key.key.as_str() {
            "escape" => label.clear(),
            #[cfg(feature = "visual-tests")]
            "c" if key.modifiers.control && std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() => {
                label.copied = Some(text[label.line.selected(text)].to_owned());
            }
            "a" | "c" if key.modifiers.control => {
                label.line.key(text, key, false, cx);
            }
            "left" | "right" | "home" | "end" if !key.modifiers.alt => {
                label.line.key(text, key, false, cx);
            }
            _ => return false,
        }
        cx.notify();
        true
    }

    fn owner_control(&self, bot: &Bot, cx: &mut Context<Self>) -> gpui::Div {
        let t = self.theme();
        let paired = !bot.owner.is_empty();
        let value = if paired {
            bot.owner.as_str()
        } else {
            self.tr("Not paired yet")
        };
        let line = &self.services.owner_label.line;
        let width = if self.prefs.language.is_chinese() && !paired {
            80.
        } else {
            (value.chars().count() as f32 * 6.4 + 4.).clamp(52., 162.)
        };
        let label = div()
            .id("feishu-owner")
            .font_family("Consolas")
            .w(px(width))
            .min_w_0()
            .h(px(16.))
            .overflow_hidden()
            .cursor_text()
            .child(line.readonly_label(
                value,
                11.,
                t.secondary,
                t.accent_solid.opacity(0.3),
                gpui::TextAlign::Right,
            ))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, e: &MouseDownEvent, _, cx| {
                    let Some(bot) = this.services.enabled_bot() else {
                        return;
                    };
                    let text = if bot.owner.is_empty() {
                        this.tr("Not paired yet").to_owned()
                    } else {
                        bot.owner.clone()
                    };
                    this.search.blur();
                    this.services.blur_line();
                    this.services.focus = None;
                    let label = &mut this.services.owner_label;
                    label.line.down(&text, e);
                    label.selected = Some(text);
                    cx.notify();
                }),
            )
            .on_mouse_down_out(cx.listener(|this, _, _, cx| {
                if this.services.owner_label.selected.is_some() {
                    this.services.owner_label.clear();
                    cx.notify();
                }
            }));
        div()
            .flex()
            .items_center()
            .gap(px(6.))
            .min_w_0()
            .child(label)
            .when(paired, |d| {
                d.child(
                    self.button(
                        "feishu-forget",
                        "Forget",
                        Action::ForgetOwner(bot.owner.clone()),
                        false,
                        cx,
                    )
                    .flex_shrink_0(),
                )
            })
    }

    pub(super) fn server_bot_card(&self, cx: &mut Context<Self>) -> Option<gpui::Div> {
        if !self.search.server_only {
            return None;
        }
        let bot = self.services.enabled_bot()?;
        let label = |title: &'static str, hint: &'static str| {
            div()
                .flex()
                .items_center()
                .w_full()
                .gap(px(24.))
                .py(px(10.))
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .child(self.settings_row_title(title).line_height(px(17.)))
                        .child(self.detail(self.tr(hint)).mt(px(2.))),
                )
        };
        let id = launcher_id(bot);
        let name = LauncherAgent::ALL
            .into_iter()
            .find(|agent| agent.raw() == id)
            .map(|agent| agent.display_name())
            .unwrap_or(id);
        let (enabled, patch) = feishu::switch_patch(bot, "allow_inbound_control", true);
        let rows = [
            label("Default agent", LAUNCHER_HINT).child(self.picker_button(
                schedules::Picker::BotLauncher,
                name,
                cx,
            )),
            self.toggle(
                "Allow control from Feishu",
                CONTROL_HINT,
                enabled,
                Action::Patch(patch),
                48.,
                cx,
            )
            .py(px(10.)),
            label("Owner", OWNER_HINT).child(self.owner_control(bot, cx)),
        ];
        let mut card = self.panel().mt(px(10.));
        for (i, row) in rows.into_iter().enumerate() {
            if i > 0 {
                card = card.child(self.bot_rule());
            }
            #[cfg(feature = "visual-tests")]
            let row = {
                let center = self.services.owner_label.centers[i].clone();
                row.relative().child(
                    gpui::canvas(
                        move |b, _, _| center.set(b.center().y.into()),
                        |_, _, _, _| (),
                    )
                    .absolute()
                    .inset_0(),
                )
            };
            card = card.child(row);
        }
        Some(card)
    }
}

#[cfg(feature = "visual-tests")]
impl State {
    pub(super) fn fixture_server_bot_patch(&mut self, patch: &Value) {
        assert_eq!(patch.as_object().unwrap().len(), 1);
        let bot = self.report.as_mut().unwrap().bot.as_mut().unwrap();
        if let Some(bridge) = patch.get("bridge") {
            let fields = bridge.as_object().unwrap();
            assert_eq!(fields.len(), 1);
            assert!(
                fields.contains_key("default_launcher_agent")
                    || fields.contains_key("allow_inbound_control")
            );
            bot.bridge.as_object_mut().unwrap().extend(fields.clone());
        } else {
            assert_eq!(patch["owner_open_id"], "");
            bot.owner.clear();
        }
        self.bot_write = None;
        self.sync_options();
        self.finish_bot_update(Some(BotWrite::Settings), false);
    }

    pub(in crate::workspace_view) fn fixture_server_bot(&mut self) {
        let bot = self.report.as_mut().unwrap().bot.as_mut().unwrap();
        bot.owner = "ou_demo_0123456789abcdef0123456789abcdef".into();
        self.scroll.scroll_to_bottom();
    }

    pub(in crate::workspace_view) fn check_server_bot(
        &self,
        id: &str,
        control: bool,
        owner: bool,
    ) -> [f32; 3] {
        let bot = self.enabled_bot().unwrap();
        assert_eq!(launcher_id(bot), id);
        assert_eq!(
            bot.bridge["allow_inbound_control"]
                .as_bool()
                .unwrap_or(true),
            control
        );
        assert_eq!(bot.owner.is_empty(), !owner);
        assert_eq!(bot.target, "oc_studio");
        assert_eq!(bot.bridge["group_session_layout"], "flat");
        self.owner_label.centers.each_ref().map(|y| y.get())
    }

    pub(in crate::workspace_view) fn check_owner_copy(&self) {
        assert_eq!(
            self.owner_label.copied.as_deref(),
            Some(self.enabled_bot().unwrap().owner.as_str())
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn page() -> State {
        let mut report = Report::empty();
        report.bot = Bot::new(
            json!({"enabled":true,"app_id":"demo","app_secret":"fixture",
            "owner_open_id":"ou_example","receive_id":"oc_target","bridge":{"group_session_layout":"flat"}}),
            json!({}),
        );
        State {
            report: Some(report),
            ..Default::default()
        }
    }

    #[test]
    fn standalone_catalog_and_patch_values_follow_the_mac_controls() {
        let s = page();
        let bot = s.enabled_bot().unwrap();
        assert_eq!(launcher_id(bot), "codex");
        assert_eq!(
            feishu::switch_patch(bot, "allow_inbound_control", true),
            (true, json!({"bridge":{"allow_inbound_control":false}}))
        );
        let mac = include_str!("../../../../../Sources/FugueServerSettingsKit/UI/FeishuPage.swift");
        let mut remaining = mac.split_once("static let launcherAgents:").unwrap().1;
        for agent in LauncherAgent::ALL {
            let item = format!(r#"("{}", "{}")"#, agent.raw(), agent.display_name());
            remaining = remaining.split_once(item.as_str()).unwrap().1;
        }
        assert_eq!(
            s.launcher_patch(Some("demo"), "claude"),
            Some(json!({"bridge":{"default_launcher_agent":"claude"}}))
        );
        for id in ["codex", "unknown", ""] {
            assert!(s.launcher_patch(Some("demo"), id).is_none());
        }
        assert!(s.launcher_patch(Some("previous"), "cursor").is_none());
    }

    #[test]
    fn owner_selection_and_actions_do_not_outlive_the_account() {
        let mut s = page();
        let forget = Action::ForgetOwner("ou_example".into());
        assert!(s.allows_action(&forget));
        s.owner_label.selected = Some("ou_example".into());
        s.owner_label.line.focus("ou_example", true);
        s.loading = true;
        assert!(!s.allows_action(&forget));
        assert!(s.launcher_patch(Some("demo"), "cursor").is_none());
        s.loading = false;
        s.report
            .as_mut()
            .unwrap()
            .bot
            .as_mut()
            .unwrap()
            .owner
            .clear();
        s.sync_options();
        assert!(s.owner_label.selected.is_none());
        assert!(!s.allows_action(&forget));
        assert_eq!(s.bot().unwrap().target, "oc_target");
        for status in [Availability::Paused, Availability::Unconfigured] {
            s.report
                .as_mut()
                .unwrap()
                .bot
                .as_mut()
                .unwrap()
                .availability = status;
            assert!(s.enabled_bot().is_none());
            assert!(s.launcher_patch(Some("demo"), "cursor").is_none());
        }
    }

    #[test]
    fn control_titles_and_hints_are_in_the_shared_chinese_catalog() {
        for key in [
            "Default agent",
            "Allow control from Feishu",
            "Owner",
            "Not paired yet",
            "Forget",
            LAUNCHER_HINT,
            CONTROL_HINT,
            OWNER_HINT,
        ] {
            assert_ne!(Language::SimplifiedChinese.text(key), key, "{key}");
        }
    }
}
