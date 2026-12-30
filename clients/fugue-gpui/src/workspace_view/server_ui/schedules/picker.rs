use super::*;
use std::{cell::Cell, rc::Rc};

#[cfg(test)]
mod platform_tests {
    use super::*;

    #[test]
    fn group_pages_skip_placeholders_and_only_commit_the_chosen_chat() {
        let mut defaults = Defaults::read(&Value::Null, Language::English);
        defaults.group = true;
        defaults.target = "oc_pending".into();
        let mut state = State { defaults: Some(defaults), ..Default::default() };
        state.options.chats_loaded = true;
        let open = |s: &mut State| s.open_task_menu(Picker::Group, Default::default());
        open(&mut state);
        for key in ["home", "pageup", "up", "down", "pagedown", "end"] {
            state.task_menu_key(key);
            let menu = state.task_menu.as_ref().unwrap();
            assert_eq!(menu.choices[menu.selected].0, "refresh");
        }
        state.task_menu_key("escape");
        assert!(state.options.chats_loaded);
        assert_eq!(state.defaults.as_ref().unwrap().target, "oc_pending");

        state.options.chats = (0..24).map(|i| Chat {
            id: format!("oc_{i}"),
            name: "每日汇总".into(),
        }).collect();
        open(&mut state);
        state.task_menu_key("pagedown");
        assert_eq!(state.task_menu.as_ref().unwrap().selected, 10);
        state.task_menu_key("pageup");
        assert_eq!(state.task_menu.as_ref().unwrap().selected, 0);
        state.task_menu_key("end");
        state.task_menu_key("pageup");
        assert_eq!(state.defaults.as_ref().unwrap().target, "oc_pending");
        state.task_menu_key("enter");
        assert_eq!(state.defaults.as_ref().unwrap().target, "oc_14");
        open(&mut state);
        let menu = state.task_menu.as_ref().unwrap();
        assert_eq!((menu.current, menu.selected), (14, 14));
        assert_eq!(menu.choices[14].1, "每日汇总 (oc_14)");
    }

    #[test]
    fn only_a_held_drag_clears_the_highlight_outside_the_popup() {
        let mut state = State {
            manual: true,
            domain: "lark".into(),
            ..Default::default()
        };
        state.open_task_menu(Picker::BotPlatform, Default::default());
        let m = state.task_menu.as_mut().unwrap();
        assert!(!m.point_at(gpui::point(px(100.), px(50.))));
        assert!(!m.outside);
        m.tracking.press_row();
        assert!(m.point_at(gpui::point(px(101.), px(50.))));
        assert!(m.outside);
        m.keyboard();
        assert!(!m.outside);
        assert_eq!((m.selected, m.current), (1, 1));
    }

    #[test]
    fn typing_takes_over_a_drag_without_changing_the_saved_choice() {
        let mut state = State {
            draft: Some(TaskDraft::read(&json!({"agent":"codex"}), "codex")),
            ..Default::default()
        };
        state.open_task_menu(Picker::Agent, Default::default());
        let menu = state.task_menu.as_mut().unwrap();
        let labels = menu.choices.iter().map(|(_, s)| s.clone()).collect::<Vec<_>>();
        let refs = labels.iter().map(String::as_str).collect::<Vec<_>>();
        let now = Instant::now();
        menu.tracking.press_row();
        menu.prefix("c", &refs, now);
        assert_eq!(refs[menu.selected], "Claude Code");
        menu.prefix("u", &refs, now);
        assert_eq!(refs[menu.selected], "Cursor");
        assert!(!menu.tracking.release(gpui::point(px(10.), px(40.))));
        assert_eq!(refs[menu.current], "Codex");
        state.task_menu_key("escape");
        assert_eq!(state.draft.as_ref().unwrap().agent, "codex");
    }

    #[test]
    fn menu_navigation_excludes_empty_groups_but_accepts_the_empty_calendar_value() {
        let mut state = State { draft: Some(TaskDraft::read(&Value::Null,"codex")), ..Default::default() };
        state.open_task_menu(Picker::Group, Default::default());
        let menu = state.task_menu.as_mut().unwrap();
        assert!(!menu.enabled(0));
        assert!(menu.enabled(1));
        menu.prefix("刷", &["", "刷新群聊"], Instant::now());
        assert_eq!(menu.selected, 1);
        state.open_task_menu(Picker::Calendar, Default::default());
        let menu = state.task_menu.as_mut().unwrap();
        assert!(menu.enabled(0));
        assert!(!menu.enabled(menu.choices.len()));
        let token = Rc::new(Cell::new(true));
        menu.live = Some(token.clone());
        token.set(false);
        assert!(menu.cancelled());
    }

    #[test]
    fn platform_picker_commits_only_explicit_choices_and_retains_drafts() {
        let mut state = State::default();
        let open = |s: &mut State| s.open_task_menu(Picker::BotPlatform, Default::default());
        open(&mut state);
        assert!(state.task_menu.is_none());
        state.manual = true;
        state.domain = "feishu".into();
        state.app_id = "test-id".into();
        state.secret = "test-draft".into();
        open(&mut state);
        let m = state.task_menu.as_ref().unwrap();
        assert_eq!((m.current, m.selected), (0, 0));
        state.task_menu_key("down");
        state.task_menu_key("escape");
        assert_eq!(state.domain, "feishu");
        assert!(state.task_menu.is_none());
        open(&mut state);
        state.task_menu_key("up");
        state.task_menu_key("enter");
        assert_eq!(state.domain, "lark");
        open(&mut state);
        assert_eq!(state.task_menu.as_ref().unwrap().current, 1);
        state.choose_task_item(0);
        assert_eq!(state.domain, "feishu");
        open(&mut state);
        state.loading = true;
        state.choose_task_item(1);
        open(&mut state);
        assert!(state.task_menu.is_none());
        assert_eq!(state.domain, "feishu");
        assert_eq!(state.app_id, "test-id");
        assert_eq!(state.secret, "test-draft");
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(in crate::workspace_view::server_ui) enum Picker {
    DefaultMode,
    Group,
    Delivery,
    Agent,
    Trigger,
    Target,
    Calendar,
    Day,
    BotPlatform,
    BotLauncher,
}
const OPTION_HEIGHT: f32 = 26.;
const MENU_INSET: f32 = 6.;
const MENU_LIMIT: f32 = 276.;
const PAGE_ROWS: usize = ((MENU_LIMIT - MENU_INSET * 2.) / OPTION_HEIGHT) as usize;

pub(in crate::workspace_view::server_ui) struct Menu {
    kind: Picker,
    bot_id: Option<String>,
    anchor: gpui::Bounds<gpui::Pixels>,
    selected: usize,
    choices: Vec<(String, String)>,
    current: usize,
    scroll: gpui::ScrollHandle,
    tracking: settings_picker::Tracking,
    live: Option<Rc<Cell<bool>>>,
    pointer: Option<gpui::Point<gpui::Pixels>>,
    outside: bool,
}

type Position = gpui::Point<gpui::Pixels>;

impl Menu {
    pub(in crate::workspace_view::server_ui) fn cancelled(&self) -> bool {
        self.live.as_ref().is_some_and(|live| !live.get())
    }

    fn enabled(&self, i: usize) -> bool {
        self.choices.get(i).is_some_and(|(key, _)| self.kind != Picker::Group || !key.is_empty())
    }

    fn row_at(&self, p: Position) -> Option<usize> {
        let bounds = self.scroll.bounds();
        if !bounds.contains(&p) || p.x < bounds.left() + px(MENU_INSET)
            || p.x >= bounds.right() - px(MENU_INSET)
        {
            return None;
        }
        // GPUI stores child bounds before applying the scroll offset.
        let point = p - self.scroll.offset();
        let y = f32::from(point.y - bounds.top()) - MENU_INSET;
        let i = (y / OPTION_HEIGHT).floor().max(0.) as usize;
        (self.enabled(i) && self.scroll.bounds_for_item(i).is_some_and(|b| b.contains(&point)))
            .then_some(i)
    }

    fn begin(&mut self, p: Position, opening: bool, window: &Window, cx: &mut Context<FugueWorkspace>) {
        if opening {
            self.tracking.open(p);
        } else {
            self.tracking.press_row();
        }
        let live = Rc::new(Cell::new(true));
        #[cfg(windows)]
        settings_switch::watch_button_capture(&live, window, cx);
        self.live = Some(live);
        self.pointer = Some(p);
        self.outside = false;
    }

    fn point_at(&mut self, p: Position) -> bool {
        // Redrawing under a stationary pointer must not undo a keyboard selection.
        if self.pointer.replace(p) == Some(p) {
            return false;
        }
        self.tracking.track(p);
        let old = (self.selected, self.outside);
        let row = self.row_at(p);
        // Match the other Settings pickers: an idle pointer outside the
        // menu leaves the current selection visible. During a drag only an
        // enabled release target can be highlighted.
        self.outside = row.is_none() && self.tracking.pressed();
        if let Some(i) = row {
            self.selected = i;
        }
        old != (self.selected, self.outside)
    }

    fn keyboard(&mut self) {
        self.live = None;
        self.tracking.cancel_press();
        self.outside = false;
    }

    fn prefix(&mut self, input: &str, labels: &[&str], now: Instant) {
        self.keyboard();
        if let Some(row) = self.tracking.select_prefix(input, Some(self.selected), labels, now) {
            self.selected = row;
            self.scroll.scroll_to_item(row);
        }
    }
}

impl State {
    pub(super) fn choices(&self, kind: Picker, d: &TaskDraft) -> (Vec<(String, String)>, usize) {
        let labels = |items: &[&str]| {
            items
                .iter()
                .map(|s| (s.to_string(), s.to_string()))
                .collect::<Vec<_>>()
        };
        match kind {
            Picker::Group | Picker::DefaultMode | Picker::BotPlatform | Picker::BotLauncher => unreachable!(),
            Picker::Delivery => (
                labels(&["Launch Agent Session", "Reminder Card Only"]),
                usize::from(d.notify),
            ),
            Picker::Agent => {
                use fugue_feishu::schedule::types::LauncherAgent;
                let mut choices: Vec<_> = LauncherAgent::ALL
                    .into_iter()
                    .map(|agent| (agent.raw().to_owned(), agent.display_name().to_owned()))
                    .collect();
                let selected = choices
                    .iter()
                    .position(|(id, _)| id == &d.agent)
                    .unwrap_or_else(|| {
                        choices.push((d.agent.clone(), d.agent.clone()));
                        choices.len() - 1
                    });
                (choices, selected)
            }
            Picker::Trigger => (
                labels(&["Cron", "One-shot", "Interval"]),
                match d.trigger {
                    Trigger::Cron => 0,
                    Trigger::Once => 1,
                    Trigger::Interval => 2,
                },
            ),
            Picker::Target => (
                labels(&["Inherit Default", "Direct Message", "Dedicated Group"]),
                match d.target_mode {
                    DeliveryTarget::Inherit => 0,
                    DeliveryTarget::Direct => 1,
                    DeliveryTarget::Group => 2,
                },
            ),
            Picker::Day => (labels(&["Workday", "Rest day"]), usize::from(d.rest_day)),
            Picker::Calendar => {
                let mut items = vec![(String::new(), "No calendar".to_owned())];
                if let Some(list) = self.report.as_ref().and_then(|r| r.schedule.as_ref().ok()) {
                    items.extend(list.calendars.iter().cloned());
                }
                if !items.iter().any(|(id, _)| id == "cn") {
                    items.push(("cn".into(), "China".into()));
                }
                let active = items
                    .iter()
                    .position(|(id, _)| id == &d.calendar)
                    .unwrap_or_else(|| {
                        items.push((d.calendar.clone(), d.calendar.clone()));
                        items.len() - 1
                    });
                (items, active)
            }
        }
    }
    pub(in crate::workspace_view::server_ui) fn open_task_menu(
        &mut self,
        kind: Picker,
        anchor: gpui::Bounds<gpui::Pixels>,
    ) {
        if self.loading {
            return;
        }
        let mut bot_id = None;
        let (choices, current) = match kind {
            Picker::BotLauncher => {
                let Some(bot) = self.enabled_bot() else { return };
                bot_id = Some(bot.app_id.clone());
                let items: Vec<_> = fugue_feishu::schedule::types::LauncherAgent::ALL.into_iter()
                    .map(|agent| (agent.raw().to_owned(), agent.display_name().to_owned()))
                    .collect();
                let current = items.iter().position(|(id, _)| id == server_bot::launcher_id(bot))
                    .unwrap_or(usize::MAX);
                (items, current)
            }
            Picker::BotPlatform => {
                if !self.manual || self.unavailable() {
                    return;
                }
                (
                    vec![
                        ("feishu".into(), "Feishu (CN)".into()),
                        ("lark".into(), "Lark (Global)".into()),
                    ],
                    usize::from(self.domain == "lark"),
                )
            }
            Picker::DefaultMode => {
                let Some(d) = &self.defaults else { return };
                (
                    vec![
                        ("direct".into(), "Direct Message".into()),
                        ("group".into(), "Dedicated Group".into()),
                    ],
                    usize::from(d.group),
                )
            }
            Picker::Group => {
                let target = self
                    .draft
                    .as_ref()
                    .map(|d| d.target.trim())
                    .or_else(|| self.defaults.as_ref().map(|d| d.target.trim()))
                    .unwrap_or("");
                let mut groups: Vec<_> = self
                    .options
                    .chats
                    .iter()
                    .filter(|c| c.id.starts_with("oc_"))
                    .map(|c| {
                        (
                            c.id.clone(),
                            if c.name.is_empty() {
                                c.id.clone()
                            } else {
                                format!("{} ({})", c.name, c.id)
                            },
                        )
                    })
                    .collect();
                let current = groups
                    .iter()
                    .position(|(id, _)| id == target)
                    .unwrap_or(usize::MAX);
                if groups.is_empty() {
                    groups.push((String::new(), "No available groups".to_owned()));
                }
                groups.push(("refresh".into(), "Refresh Groups".to_owned()));
                (groups, current)
            }
            _ => {
                let Some(d) = &self.draft else { return };
                self.choices(kind, d)
            }
        };
        self.blur_line();
        self.focus = None;
        let scroll = gpui::ScrollHandle::new();
        let selected = if current < choices.len() {
            current
        } else {
            usize::from(choices[0].0.is_empty() && kind == Picker::Group)
        };
        scroll.scroll_to_item(selected);
        self.task_menu = Some(Menu {
            kind,
            bot_id,
            choices,
            current,
            anchor,
            selected,
            scroll,
            tracking: Default::default(),
            live: None,
            pointer: None,
            outside: false,
        });
    }
    pub(in crate::workspace_view::server_ui) fn task_menu_key(&mut self, key: &str) {
        let Some(m) = &mut self.task_menu else { return };
        m.keyboard();
        m.tracking = Default::default();
        let len = m.choices.len();
        match key {
            "up" => m.selected = (m.selected + len - 1) % len,
            "down" => m.selected = (m.selected + 1) % len,
            "home" => m.selected = 0,
            "end" => m.selected = len - 1,
            "pageup" => m.selected = m.selected.saturating_sub(PAGE_ROWS),
            "pagedown" => m.selected = (m.selected + PAGE_ROWS).min(len - 1),
            "enter" | "space" => {
                let i = m.selected;
                self.choose_task_item(i);
                return;
            }
            _ => {
                self.task_menu = None;
                return;
            }
        }
        if m.kind == Picker::Group && m.choices[m.selected].0.is_empty() {
            m.selected = 1;
        }
        m.scroll.scroll_to_item(m.selected);
    }
    fn choose_task_item(&mut self, i: usize) {
        let Some(menu) = self.task_menu.take() else {
            return;
        };
        let Some((value, _)) = menu.choices.get(i) else {
            return;
        };
        if menu.kind == Picker::BotPlatform {
            if self.manual && !self.loading && !self.unavailable() {
                self.domain.clone_from(value);
            }
            return;
        }
        if menu.kind == Picker::DefaultMode {
            if let Some(d) = &mut self.defaults {
                d.group = i == 1;
                self.defaults_error = None;
            }
            return;
        }
        if menu.kind == Picker::Group {
            if value == "refresh" {
                self.options.chats_loaded = false;
            } else if !value.is_empty() {
                let field = if let Some(d) = &mut self.draft {
                    d.target = value.clone();
                    Field::Target
                } else if let Some(d) = &mut self.defaults {
                    d.target = value.clone();
                    self.defaults_error = None;
                    Field::DefaultTarget
                } else {
                    return;
                };
                self.form_lines[field as usize] = Default::default();
            }
            return;
        }
        let Some(d) = &mut self.draft else { return };
        self.error = None;
        match menu.kind {
            Picker::Group | Picker::DefaultMode | Picker::BotPlatform | Picker::BotLauncher => unreachable!(),
            Picker::Delivery => d.notify = i == 1,
            Picker::Agent => d.agent = value.clone(),
            Picker::Trigger => d.trigger = [Trigger::Cron, Trigger::Once, Trigger::Interval][i],
            Picker::Calendar => d.calendar = value.clone(),
            Picker::Day => d.rest_day = i == 1,
            Picker::Target => {
                d.target_mode = [
                    DeliveryTarget::Inherit,
                    DeliveryTarget::Direct,
                    DeliveryTarget::Group,
                ][i];
                if d.target_mode == DeliveryTarget::Group {
                    self.focus = Some(Field::Target);
                    self.form_lines[Field::Target as usize].focus(&d.target, true);
                    self.reveal_field.set(self.focus);
                }
            }
        }
    }
}
impl FugueWorkspace {
    // Both a quick click before the first paint and a release over the
    // occluding popup arrive at the Settings root. Resolve either exactly once.
    pub(in crate::workspace_view) fn release_task_menu(&mut self, p: Position, cx: &mut Context<Self>) -> bool {
        let Some(m) = self.services.task_menu.as_mut() else { return false };
        if m.cancelled() {
            self.services.task_menu = None;
        } else if m.tracking.release(p) {
            if let Some(i) = m.row_at(p) {
                self.commit_task_menu(Some(i), cx);
            } else {
                self.services.task_menu = None;
            }
        } else {
            m.live = None;
        }
        cx.notify();
        true
    }

    pub(in crate::workspace_view::server_ui) fn task_menu_prefix(&mut self, key: &gpui::Keystroke) -> bool {
        let Some(m) = self.services.task_menu.as_ref() else { return false };
        let mods = key.modifiers;
        let input = key.key_char.as_deref().unwrap_or(&key.key);
        if mods.control || mods.alt || mods.platform || input.chars().count() != 1
            || input.chars().any(char::is_control)
        {
            return false;
        }
        let names: Vec<_> = m.choices.iter().enumerate().map(|(i, (_, value))| {
            if m.enabled(i) { self.picker_label(value) } else { String::new() }
        }).collect();
        let labels: Vec<_> = names.iter().map(String::as_str).collect();
        if let Some(m) = self.services.task_menu.as_mut() {
            m.prefix(input, &labels, Instant::now());
        }
        true
    }

    pub(in crate::workspace_view::server_ui) fn commit_task_menu(
        &mut self, index: Option<usize>, cx: &mut Context<Self>,
    ) {
        let Some(menu) = self.services.task_menu.as_ref() else { return };
        let index = index.unwrap_or(menu.selected);
        if menu.kind != Picker::BotLauncher {
            self.services.choose_task_item(index);
            return;
        }
        let menu = self.services.task_menu.take().unwrap();
        let Some((id, _)) = menu.choices.get(index) else { return };
        if self.search.server_only && self.settings_page == SettingsTab::Integrations {
            if let Some(patch) = self.services.launcher_patch(menu.bot_id.as_deref(), id) {
                self.service_action(Action::Patch(patch), cx);
            }
        }
    }

    fn picker_label(&self, value: &str) -> String {
        match value {
            "Feishu (CN)"
            | "Lark (Global)"
            | "Launch Agent Session"
            | "Reminder Card Only"
            | "Cron"
            | "One-shot"
            | "Interval"
            | "Inherit Default"
            | "Direct Message"
            | "Dedicated Group"
            | "Workday"
            | "Rest day"
            | "No calendar"
            | "Refresh Groups"
            | "No available groups"
            | "China" => self.prefs.language.text(value).to_owned(),
            _ => value.to_owned(),
        }
    }
    pub(super) fn task_picker(
        &self,
        kind: Picker,
        d: &TaskDraft,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        let (choices, current) = self.services.choices(kind, d);
        self.picker_button(kind, &choices[current].1, cx)
    }
    pub(in crate::workspace_view::server_ui) fn picker_button(
        &self,
        kind: Picker,
        text: &str,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        let t = self.theme();
        let pos = Rc::new(Cell::new(gpui::Bounds::default()));
        #[cfg(all(windows, feature = "visual-tests"))]
        let pos = if matches!(kind, Picker::DefaultMode | Picker::Group) {
            self.services.default_buttons[usize::from(kind == Picker::Group)].clone()
        } else if kind == Picker::Agent {
            self.services.task_agent_button.clone()
        } else {
            pos
        };
        let write = pos.clone();
        div()
            .relative()
            .id(("task-picker", kind as usize))
            .flex()
            .items_center()
            .min_w_0()
            .px(px(9.))
            .h(px(25.))
            .rounded(px(6.))
            .gap(px(9.))
            .when(matches!(kind, Picker::BotPlatform | Picker::BotLauncher), |d| {
                d.w(px(190.)).justify_between()
                    .when(self.services.loading, |d| d.opacity(0.55))
            })
            .when(kind == Picker::Group, |d| {
                let help = self.tr("Choose a dedicated group chat or enter an oc_ ID manually");
                d.flex_shrink_0()
                    .size(px(22.))
                    .px(px(0.))
                    .gap(px(0.))
                    .justify_center()
                    .text_color(t.secondary)
                    .tooltip(move |_, cx| update_notice::detail(help, t, cx))
            })
            .when(kind != Picker::Group, |d| d.bg(t.fg_alpha(0.07)))
            .cursor_pointer()
            .hover(move |h| h.bg(t.hover_fill()))
            .active(|h| h.opacity(0.68))
            .text_size(px(12.5))
            .when(kind == Picker::Group, |d| {
                d.child(
                    div().flex().flex_col().items_center()
                        .child(crate::chrome::chevron("up", 7.))
                        .child(div().mt(px(-2.)).child(crate::chrome::chevron("down", 7.))),
                )
            })
            .when(kind != Picker::Group, |d| {
                d.child(div().min_w_0().truncate().child(self.picker_label(text)))
                    .child(crate::chrome::chevron("down", 7.))
            })
            .child(
                gpui::canvas(|_, _, _| (), move |b, _, _, _| write.set(b))
                    .absolute()
                    .inset_0(),
            )
            .on_mouse_down(MouseButton::Left, cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                cx.stop_propagation();
                if v.services.task_menu.is_some() {
                    v.services.task_menu = None;
                } else {
                    v.services.open_task_menu(kind, pos.get());
                    if let Some(m) = &mut v.services.task_menu {
                        m.begin(e.position, true, w, cx);
                    }
                }
                cx.notify();
            }))
    }
    pub(in crate::workspace_view) fn task_popup(&self, cx: &Context<Self>) -> Option<gpui::AnyElement> {
        let m = self.services.task_menu.as_ref()?;
        let t = self.theme();
        let h = (m.choices.len() as f32 * OPTION_HEIGHT + MENU_INSET * 2.).min(MENU_LIMIT);
        let a = m.anchor;
        let viewport = if self.services.draft.is_some() {
            self.services.task_scroll.bounds()
        } else {
            self.services.scroll.bounds()
        };
        let bottom = f32::from(viewport.bottom()).max(310.);
        let y = (f32::from(a.center().y)
            - MENU_INSET - OPTION_HEIGHT / 2.
            - OPTION_HEIGHT
                * (if m.current < m.choices.len() {
                    m.current
                } else {
                    0
                }) as f32)
            .clamp(16., bottom - h);
        let width = if matches!(m.kind, Picker::Calendar | Picker::Group) {
            244.
        } else {
            202.
        };
        let x = f32::from(a.left())
            .min(f32::from(viewport.right()) - width - 8.)
            .max(8.);
        let menu = div()
            .id("task-options")
            .absolute()
            .top(px(y))
            .left(px(x))
            .w(px(width))
            .h(px(h))
            .p(px(5.))
            .border_1()
            .border_color(t.fg_alpha(0.12))
            .rounded(px(11.))
            .bg(t.raised_surface)
            .shadow_lg()
            .overflow_y_scroll()
            .track_scroll(&m.scroll)
            .text_size(px(13.))
            .children(m.choices.iter().enumerate().map(|(i, (key, value))| {
                let empty = m.kind == Picker::Group && key.is_empty();
                let refresh = m.kind == Picker::Group && key == "refresh";
                let highlighted = !m.outside && m.selected == i;
                let ink = if highlighted { t.accent_on_solid } else { t.foreground };
                div()
                    .id(("task-option", i))
                    .when(empty, |d| d.opacity(0.45))
                    .when(!empty, |d| d.cursor_pointer())
                    .when(refresh, |d| d.border_t_1().border_color(t.fg_alpha(0.12)))
                    .when(m.kind == Picker::Group && !refresh && !empty, |d| {
                        // A truncated name can hide the only difference between
                        // two chats. Preserve the full label, including the ID.
                        let label = value.clone();
                        d.tooltip(move |_, cx| update_notice::detail(label.clone(), t, cx))
                    })
                    .h(px(OPTION_HEIGHT))
                    .px(px(7.))
                    .rounded(px(6.))
                    .flex()
                    .items_center()
                    .when(highlighted, |d| {
                        d.bg(self.settings_tint(&t)).text_color(t.accent_on_solid)
                    })
                    .child(
                        div()
                            .w(px(19.))
                            .flex_shrink_0()
                            .when(refresh, |d| d.child(hosts::symbol(
                                "M16.6 8A7 7 0 1 0 16.6 12 M16.6 3V8H11.6", ink, 14.,
                            )))
                            .when(!refresh && m.current == i, |d| d.child("✓")),
                    )
                    .child(
                        div()
                            .min_w_0()
                            .flex_1()
                            .truncate()
                            .child(self.picker_label(value)),
                    )
            }));
        Some(
            div()
                .absolute()
                .inset_0()
                .occlude()
                .on_mouse_move(cx.listener(|v, e: &MouseMoveEvent, _, cx| {
                    if let Some(m) = &mut v.services.task_menu {
                        if m.point_at(e.position) {
                            cx.notify();
                        }
                    }
                }))
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(|v, e: &MouseDownEvent, w, cx| {
                        cx.stop_propagation();
                        let Some(m) = &mut v.services.task_menu else { return };
                        if let Some(i) = m.row_at(e.position) {
                            m.selected = i;
                            m.begin(e.position, false, w, cx);
                        } else if !m.scroll.bounds().contains(&e.position) {
                            v.services.task_menu = None;
                        }
                        cx.notify();
                    }),
                )
                .child(menu)
                .into_any_element(),
        )
    }
}

#[cfg(all(windows, feature = "visual-tests"))]
impl FugueWorkspace {
    pub(in crate::workspace_view) fn check_task_picker(&self, kind: &str, current: usize, selected: usize) {
        let menu = self.services.task_menu.as_ref().expect("open service picker");
        assert_eq!(format!("{:?}", menu.kind), kind);
        assert_eq!((menu.current, menu.selected), (current, selected));
    }

    pub(in crate::workspace_view) fn group_menu_point(&self, index: usize) -> Position {
        let menu = self.services.task_menu.as_ref().unwrap();
        let p = menu.scroll.bounds_for_item(index).unwrap().center() + menu.scroll.offset();
        assert!(menu.scroll.offset().y < px(0.) && menu.scroll.bounds().contains(&p));
        p
    }

    pub(in crate::workspace_view) fn check_picked_group(&self, expected: &str) {
        assert!(self.services.task_menu.is_none());
        assert_eq!(self.services.defaults.as_ref().unwrap().target, expected);
    }
}
