//! Read live permissions independently of a pending launch or the next hosted turn.
use super::*;
use fugue_agents::app_server::AccessMode;
mod hosted;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
enum Mode {
    #[default]
    Default,
    Bypass,
    Auto,
    AcceptEdits,
    Plan,
    Manual,
    Hosted(AccessMode),
}

impl Mode {
    const ORDER: [Self; 6] = [
        Self::Default, Self::Bypass, Self::Auto, Self::AcceptEdits, Self::Plan, Self::Manual,
    ];

    fn id(self) -> &'static str {
        match self {
            Self::Default => "default",
            Self::Bypass => "bypass",
            Self::Auto => "auto",
            Self::AcceptEdits => "acceptEdits",
            Self::Plan => "plan",
            Self::Manual => "manual",
            Self::Hosted(_) => unreachable!("hosted modes are never Claude launch arguments"),
        }
    }

    fn label(self) -> &'static str {
        match self {
            Self::Default => "Default",
            Self::Bypass => "Bypass",
            Self::Auto => "Auto",
            Self::AcceptEdits => "Accept Edits",
            Self::Plan => "Plan",
            Self::Manual => "Manual",
            Self::Hosted(AccessMode::ReadOnly) => "Read Only",
            Self::Hosted(AccessMode::WorkspaceWrite) => "Agent",
            Self::Hosted(AccessMode::FullAccess) => "Full Access",
        }
    }

    fn menu_label(self, zh: bool) -> &'static str {
        match (self, zh) {
            (Self::Hosted(AccessMode::ReadOnly), true) => "只读审查",
            (Self::Hosted(AccessMode::WorkspaceWrite), true) => "工作区自动",
            (Self::Hosted(AccessMode::FullAccess), true) => "完全权限",
            _ => self.label(),
        }
    }

    fn detail(self, zh: bool) -> &'static str {
        match (self, zh) {
            (Self::Default, true) => "沿用 Claude Code 自身的审批设置",
            (Self::Bypass, true) => "跳过所有审批，直接执行命令和修改文件",
            (Self::Auto, true) => "安全的操作自动通过，有风险的才问",
            (Self::AcceptEdits, true) => "自动接受文件修改，命令仍需确认",
            (Self::Plan, true) => "只调研和规划，不改动文件",
            (Self::Manual, true) => "每个工具调用都要你确认",
            (Self::Default, false) => "Use Claude Code’s approval settings",
            (Self::Bypass, false) => "Run commands and edit files without approval",
            (Self::Auto, false) => "Ask before risky operations",
            (Self::AcceptEdits, false) => "Allow edits, ask before running commands",
            (Self::Plan, false) => "Research and plan without changing files",
            (Self::Manual, false) => "Ask before every tool call",
            (Self::Hosted(AccessMode::ReadOnly), true) => "仅读取与分析，修改或执行命令需确认",
            (Self::Hosted(AccessMode::WorkspaceWrite), true) => "允许编辑当前工作区，危险命令需审批",
            (Self::Hosted(AccessMode::FullAccess), true) => "免确认直接执行命令与修改文件",
            (Self::Hosted(AccessMode::ReadOnly), false) => "Ask before making changes or running commands",
            (Self::Hosted(AccessMode::WorkspaceWrite), false) => "Edit workspace files, ask before risky commands",
            (Self::Hosted(AccessMode::FullAccess), false) => "Run commands and edit files without approval",
        }
    }

    fn from_screen(screen: &str) -> Option<Self> {
        let mut shortcuts = false;
        for line in screen.lines().rev().map(str::trim).filter(|s| !s.is_empty()).take(12) {
            // The content above Claude's input rule can quote earlier status lines.
            if line.starts_with("──────────") {
                break;
            }
            let line = line.to_ascii_lowercase();
            for (marker, mode) in [
                ("bypass permissions on", Self::Bypass),
                ("auto mode on", Self::Auto),
                ("accept edits on", Self::AcceptEdits),
                ("plan mode on", Self::Plan),
                ("manual mode on", Self::Manual),
            ] {
                if line.contains(marker) {
                    return Some(mode);
                }
            }
            shortcuts |= line.contains("? for shortcuts");
        }
        shortcuts.then_some(Self::Manual)
    }
}

#[derive(Clone, Default)]
pub(in crate::workspace_view::deck::pending) struct Launch {
    offered: Vec<Mode>,
    selected: Mode,
}

impl Launch {
    pub(in crate::workspace_view::deck::pending) fn read(raw: &Value) -> Self {
        let Some(modes) = raw["agents"].as_array()
            .and_then(|agents| agents.iter().find(|a| a["id"] == "claude" && a["installed"] == true))
            .and_then(|agent| agent["permission_modes"].as_array())
        else {
            return Self::default();
        };
        let offered = Mode::ORDER.into_iter().filter(|mode| {
            *mode == Mode::Default || modes.iter().any(|item| {
                item["id"] == mode.id() || (*mode == Mode::Bypass && item["id"] == "bypassPermissions")
            })
        }).collect();
        Self { offered, selected: Mode::Default }
    }

    pub(super) fn refresh(&mut self, next: Self) {
        self.offered = next.offered;
        if !self.offered.contains(&self.selected) {
            self.selected = Mode::Default;
        }
    }

    pub(super) fn apply(&self, agent: Preset, params: &mut Value) {
        if agent.id == "claude" && self.selected != Mode::Default && self.offered.contains(&self.selected) {
            params["permission_mode"] = json!(self.selected.id());
        }
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view::deck::pending) fn sample() -> Self {
        Self { offered: Mode::ORDER.to_vec(), ..Default::default() }
    }
}

use crate::terminal::agent_prompt::Agent;

#[derive(Clone, PartialEq, Eq)]
enum Target {
    Hosted(hosted::Thread),
    Launch { key: Key, handoff: bool },
    Live { key: Key, agent: Agent, epoch: u64 },
}

struct Menu {
    target: Target,
    modes: Vec<Mode>,
    shown: Mode,
    cursor: usize,
    picker: bool,
    focus: bool,
    since: Instant,
    closing: Option<(Instant, f32)>,
}

impl Menu {
    fn progress(&self) -> f32 {
        if let Some((start, from)) = self.closing {
            transition::fade(from, false, start.elapsed().as_secs_f32())
        } else {
            transition::fade(0., true, self.since.elapsed().as_secs_f32())
        }
    }

    fn navigate(&mut self, key: &str) {
        let count = self.modes.len();
        self.cursor = match key {
            "up" => (self.cursor + count - 1) % count,
            "down" => (self.cursor + 1) % count,
            "home" => 0,
            "end" => count - 1,
            _ => self.cursor,
        };
    }
}

#[derive(PartialEq, Eq, Debug)]
enum Step {
    Press,
    Wait,
    Done,
    Failed,
}

struct Cycle {
    target: Mode,
    seen: Vec<Mode>,
    sent: Option<Instant>,
}

impl Cycle {
    fn read(&mut self, mode: Option<Mode>, now: Instant) -> Step {
        let Some(&last) = self.seen.last() else { return Step::Failed };
        if self.sent.is_some_and(|at| now.duration_since(at) >= Duration::from_millis(2500)) {
            return Step::Failed;
        }
        if mode == Some(self.target) {
            return Step::Done;
        }
        if self.sent.is_none() {
            return if mode == Some(last) { Step::Press } else { Step::Failed };
        }
        let Some(current) = mode.filter(|m| *m != last) else { return Step::Wait };
        if self.seen.contains(&current) {
            return Step::Failed;
        }
        self.seen.push(current);
        Step::Press
    }
}

struct Switching {
    key: Key,
    agent: Agent,
    epoch: u64,
    cycle: Cycle,
}

#[derive(Default)]
pub(in crate::workspace_view::deck::pending) struct Control {
    anchor: std::rc::Rc<std::cell::Cell<Option<gpui::Bounds<Pixels>>>>,
    picker_anchor: std::rc::Rc<std::cell::Cell<Option<gpui::Bounds<Pixels>>>>,
    picks: HashMap<hosted::Thread, AccessMode>,
    menu: Option<Menu>,
    switching: Option<Switching>,
    failed: Option<Instant>,
}

impl Agents {
    pub(in crate::workspace_view::deck) fn permission_menu_open(&self) -> bool {
        self.pending.permission.menu.as_ref().is_some_and(|m| m.closing.is_none())
    }

    pub(in crate::workspace_view::deck) fn switching_permission(&self) -> bool {
        self.pending.permission.switching.is_some()
    }

    pub(in crate::workspace_view::deck) fn permission_notice(&self, zh: bool) -> Option<&'static str> {
        self.pending.permission.failed.map(|_| {
            if zh { "未确认权限切换，请检查终端" } else { "Permission change unconfirmed. Check the terminal." }
        })
    }

    pub(in crate::workspace_view::deck) fn dismiss_permissions(&mut self) {
        let control = &mut self.pending.permission;
        if let Some(menu) = control.menu.take().filter(|m| m.closing.is_none()) {
            self.composer.focused = menu.focus;
        }
        control.switching = None;
        control.failed = None;
    }

    fn launch_tab(&self) -> Option<&Tab> {
        self.handoff_tab().or_else(|| self.pending_tab())
    }

    fn permission_target(&self) -> Option<Target> {
        let key = self.selection?;
        if self.switching_permission() || self.pending.checking.is_some()
            || self.pending.switches.inflight.contains(&key)
            || self.composer.draft().is_none_or(|d| d.pending)
        {
            return None;
        }
        if let Some(tab) = self.launch_tab() {
            return (tab.row.key == key && tab.cli() == "claude" && tab.can_send()
                && tab.options.permissions.offered.len() > 1)
                .then_some(Target::Launch { key, handoff: self.handoff_tab().is_some() });
        }
        if let Some(thread) = self.permission_thread() {
            return Some(Target::Hosted(thread));
        }
        let live = self.pending.running.get(&key)?;
        let pane = live.tab.row.pane.upgrade()?;
        if live.tab.cli() != "claude" || live.busy() || self.thread.snapshot.working
            || self.thread.prompt_gate_visible() || self.thread.side_panel
            || !pane.can_switch_model(&live.agent)
        {
            return None;
        }
        Some(Target::Live { key, agent: live.agent.clone(), epoch: pane.input_epoch() })
    }

    fn open_permissions(&mut self, shown: Mode, target: Target, picker: bool, w: &mut Window, cx: &mut Context<Self>) {
        if self.permission_target().as_ref() != Some(&target) || self.composing() {
            return;
        }
        let modes = match &target {
            Target::Hosted(_) => AccessMode::ALL.into_iter().map(Mode::Hosted).collect(),
            Target::Launch { .. } => {
                let Some(tab) = self.launch_tab() else { return };
                tab.options.permissions.offered.clone()
            }
            Target::Live { .. } => Mode::ORDER[1..].to_vec(),
        };
        // A custom policy has no checked row. Keep arrow navigation available.
        let cursor = modes.iter().position(|&mode| mode == shown).unwrap_or(0);
        let focus = self.composer.focused;
        self.focus.focus(w);
        self.drawer.blur();
        self.inspector.blur();
        self.pending.end_edit();
        self.composer.blur();
        self.pending.permission.failed = None;
        self.pending.permission.menu = Some(Menu {
            target, modes, shown, cursor, picker, focus, since: Instant::now(), closing: None,
        });
        cx.notify();
    }

    fn close_permissions(&mut self, cx: &mut Context<Self>) {
        if let Some(menu) = self.pending.permission.menu.as_mut().filter(|m| m.closing.is_none()) {
            menu.closing = Some((Instant::now(), menu.progress()));
            self.composer.focused = menu.focus;
            if menu.picker {
                if let Some(view) = &self.pending.picker {
                    view.field.line.restart_blink();
                }
            } else if menu.focus {
                if let Some(draft) = self.composer.draft() {
                    draft.line.restart_blink();
                }
            }
            cx.notify();
        }
    }

    fn choose_permission(&mut self, mode: Mode, cx: &mut Context<Self>) {
        let Some(menu) = self.pending.permission.menu.as_ref().filter(|m| m.closing.is_none()) else {
            return;
        };
        if !menu.modes.contains(&mode) {
            return;
        }
        let target = menu.target.clone();
        let shown = self.hosted_display().map_or(menu.shown, |d| d.shown);
        self.close_permissions(cx);
        if self.permission_target().as_ref() != Some(&target) || mode == shown {
            return;
        }
        match target {
            Target::Hosted(thread) => {
                if let Mode::Hosted(picked) = mode {
                    self.pending.permission.picks.insert(thread, picked);
                }
            }
            Target::Launch { key, .. } => {
                if let Some(tab) = self.pending.model_mut(key) {
                    let launch = &mut tab.options.permissions;
                    if launch.offered.contains(&mode) {
                        launch.selected = mode;
                    }
                }
            }
            Target::Live { key, agent, epoch } => {
                let Some(pane) = self.current().and_then(|r| r.pane.upgrade()) else { return };
                self.pending.permission.switching = Some(Switching {
                    key, agent, epoch,
                    cycle: Cycle { target: mode, seen: vec![shown], sent: None },
                });
                self.advance_permission(&pane, cx);
            }
        }
    }

    // Called on the ordinary Agents refresh. A repaint, poll or timeout alone
    // never authorizes a second key. Each key needs a newly observed mode.
    pub(in crate::workspace_view::deck) fn advance_permission(&mut self, pane: &TerminalPane, cx: &mut Context<Self>) {
        if self.pending.permission.failed.is_some_and(|t| t.elapsed() >= Duration::from_secs(4)) {
            self.pending.permission.failed = None;
            cx.notify();
        }
        let Some(mut job) = self.pending.permission.switching.take() else { return };
        let valid = self.selection == Some(job.key)
            && self.handoff_tab().is_none()
            && self.pending.running.get(&job.key).is_some_and(|l| l.agent == job.agent && !l.busy())
            && !self.thread.snapshot.working && !self.thread.prompt_gate_visible() && !self.thread.side_panel
            && pane.id == job.key.pane && pane.agent().as_ref() == Some(&job.agent)
            && pane.input_epoch() == job.epoch;
        let mut result = Step::Failed;
        if valid {
            let frame = pane.agents_frame(false);
            let now = Instant::now();
            result = job.cycle.read(Mode::from_screen(&frame.text), now);
            if result == Step::Press {
                if pane.can_switch_model(&job.agent) && pane.agents_input(job.epoch, b"\x1b[Z") {
                    job.epoch = job.epoch.wrapping_add(1);
                    job.cycle.sent = Some(now);
                    result = Step::Wait;
                } else {
                    result = Step::Failed;
                }
            }
        }
        if result == Step::Wait {
            self.pending.permission.switching = Some(job);
        } else {
            if result == Step::Failed {
                self.pending.permission.failed = Some(Instant::now());
            }
            cx.notify();
        }
    }

    pub(in crate::workspace_view::deck) fn permission_key(&mut self, e: &KeyDownEvent, cx: &mut Context<Self>) -> bool {
        if e.keystroke.key == "escape" && self.switching_permission() {
            self.pending.permission.switching = None;
            self.pending.permission.failed = Some(Instant::now());
            cx.stop_propagation();
            cx.notify();
            return true;
        }
        let Some(menu) = self.pending.permission.menu.as_mut().filter(|m| m.closing.is_none()) else {
            return false;
        };
        match e.keystroke.key.as_str() {
            "escape" | "tab" => self.close_permissions(cx),
            "enter" | "space" if !e.is_held => {
                let picked = menu.modes[menu.cursor];
                self.choose_permission(picked, cx);
            }
            key => menu.navigate(key),
        }
        cx.stop_propagation();
        cx.notify();
        true
    }

    pub(in crate::workspace_view::deck) fn permission_control(
        &self,
        p: Palette,
        compact: bool,
        cx: &Context<Self>,
    ) -> Option<gpui::AnyElement> {
        self.permission_button(p, false, compact, cx)
    }

    pub(super) fn permission_button(
        &self,
        p: Palette,
        picker: bool,
        compact: bool,
        cx: &Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let tab = self.model_tab()?;
        let hosted = self.hosted_display();
        if hosted.is_none() && (picker || tab.cli() != "claude") {
            return None;
        }
        let starting = self.launch_tab().is_some();
        let shown = if let Some(display) = &hosted {
            Some(display.shown)
        } else if starting {
            if tab.options.permissions.offered.len() < 2 {
                return None;
            }
            Some(tab.options.permissions.selected)
        } else {
            Mode::from_screen(&self.screen.text)
        };
        let zh = self.language.is_chinese();
        let theme = self.theme;
        let control = &self.pending.permission;
        let anchor = if picker { control.picker_anchor.clone() } else { control.anchor.clone() };
        let busy = control.switching.as_ref();
        let open = control.menu.as_ref().is_some_and(|m| m.closing.is_none() && m.picker == picker);
        let action = shown.and_then(|mode| self.permission_target().map(|target| (mode, target)));
        let label: gpui::SharedString = if let Some(display) = &hosted {
            (if picker { display.compact.clone() } else { display.label.clone() }).into()
        } else if busy.is_some() {
            (if zh { "切换中…" } else { "Switching…" }).into()
        } else {
            shown.map_or(if zh { "模式未知" } else { "Unknown" }, Mode::label).into()
        };
        let tip = hosted.as_ref().map(|d| d.tip.clone()).unwrap_or_else(|| match (shown, starting, zh) {
            (None, _, true) => "读不到 Claude Code 的权限模式，请查看终端状态栏".to_owned(),
            (None, _, false) => "Claude Code’s permission mode is not visible on its status line.".to_owned(),
            (Some(m), true, true) => format!("Claude Code 将以 {} 启动，{}", m.label(), m.detail(zh)),
            (Some(m), true, false) => format!("Launch Claude Code in {} mode. {}", m.label(), m.detail(zh)),
            (Some(m), false, true) => format!("Claude Code 当前为 {}，{}。通过 Shift+Tab 切换", m.label(), m.detail(zh)),
            (Some(m), false, false) => format!("Claude Code · {} · {}. Switch with Shift+Tab.", m.label(), m.detail(zh)),
        });
        let ink = if shown == Some(Mode::Bypass) || hosted.as_ref().is_some_and(|d| d.amber) {
            p.amber()
        } else {
            p.muted
        };
        let icon = if let Some(job) = busy {
            empty::progress_wheel(job.cycle.sent.unwrap_or_else(Instant::now), ink, self.motion, 13.).into_any_element()
        } else {
            permission_icon(shown, ink)
        };
        Some(div()
            .id(if picker { "model-permission" } else { "agents-permission" })
            .relative()
            .flex()
            .min_w(px(30.))
            .when(compact, |s| s.w(px(30.)).justify_center())
            .when(hosted.is_none() || compact, |s| s.flex_shrink_0())
            .items_center()
            .gap(px(5.))
            .px(px(8.))
            .h(px(28.))
            .rounded(px(8.))
            .when(open, |s| s.bg(p.selected))
            .when(action.is_none(), |s| s.opacity(0.56))
            .when(!open && action.is_some(), |s| s.hover(move |s| s.bg(p.hover)))
            .text_size(px(if picker { 11.2 } else { 12.5 }))
            .font_weight(FontWeight::MEDIUM)
            .text_color(ink)
            .child(icon)
            .when(!compact, |s| s.child(div().min_w_0().truncate().child(label)))
            .when(picker, |s| s.child(div().text_size(px(10.)).child("⌃")))
            .child(gpui::canvas(
                |_, _, _| (),
                move |b, _, _, _| anchor.set(Some(b)),
            ).absolute().inset_0())
            .tooltip(move |_, cx| crate::workspace_view::update_notice::detail(tip.clone(), theme, cx))
            .when_some(action, |s, (shown, target)| {
                s.on_click(cx.listener(move |v, _, w, cx| {
                    v.open_permissions(shown, target.clone(), picker, w, cx);
                    cx.stop_propagation();
                }))
            })
            .into_any_element())
    }

    pub(in crate::workspace_view::deck) fn permission_overlay(
        &mut self,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let control = &self.pending.permission;
        let menu = control.menu.as_ref()?;
        let closing = menu.closing.is_some();
        let motion = self.motion != Motion::Off && !crate::config::reduce_motion();
        let progress = if motion { menu.progress() } else if closing { 0. } else { 1. };
        if closing && progress <= 0. {
            self.pending.permission.menu = None;
            return None;
        }
        if !closing && (self.permission_target().as_ref() != Some(&menu.target)
            || menu.picker && self.pending.picker.as_ref().is_none_or(|m| m.close.is_some())) {
            self.close_permissions(cx);
            return None;
        }
        if closing || progress < 1. {
            w.request_animation_frame();
        }
        let anchor = if menu.picker { control.picker_anchor.get()? } else { control.anchor.get()? };
        let t = self.theme;
        let zh = self.language.is_chinese();
        let width = if zh { 374. } else { 415. };
        let height = 36. + 30. * menu.modes.len() as f32;
        let size = w.viewport_size();
        let left = (f32::from(anchor.right()) - width).clamp(8., (f32::from(size.width) - width - 8.).max(8.));
        let above = f32::from(anchor.top()) >= height + 14.;
        let top = if above {
            f32::from(anchor.top()) - height - 6.
        } else {
            f32::from(anchor.bottom()) + 6.
        };
        let hosted = self.hosted_display();
        let checked = hosted.as_ref().map_or(menu.shown, |d| d.shown);
        let title = match (&menu.target, zh) {
            (Target::Hosted(_), _) => hosted.as_ref()?.header.as_str(),
            (Target::Launch { .. }, true) => "启动时的权限模式",
            (Target::Launch { .. }, false) => "Permissions at launch",
            (Target::Live { .. }, true) => "切换 Claude Code 的权限模式（Shift+Tab）",
            (Target::Live { .. }, false) => "Claude Code permissions (Shift+Tab)",
        };
        let mut panel = div()
            .id("permission-menu")
            .absolute()
            .left(px(left))
            .top(px(top))
            .w(px(width))
            .h(px(height))
            .opacity(progress)
            .rounded(px(11.))
            .bg(t.palette_surface())
            .border_1()
            .border_color(t.border_alpha(0.55))
            .shadow(t.palette_shadow())
            .p(px(4.))
            .text_size(px(12.5))
            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
            .child(div().h(px(26.)).px(px(8.)).flex().items_center()
                .font_weight(FontWeight::MEDIUM).text_size(px(11.)).text_color(t.secondary)
                .child(div().min_w_0().truncate().child(title.to_owned())));
        for (index, &mode) in menu.modes.iter().enumerate() {
            let active = index == menu.cursor;
            let ink = if active { t.accent_on_solid } else { t.foreground };
            panel = panel.child(
                div()
                    .id(("agent-permission-option", index))
                    .flex()
                    .items_center()
                    .px(px(7.))
                    .h(px(30.))
                    .rounded(px(6.))
                    .text_color(ink)
                    .when(active, |s| s.bg(t.accent_solid))
                    .child(div().w(px(18.)).child(if checked == mode { "✓" } else { "" }))
                    .child(div().w(px(86.)).font_weight(FontWeight::MEDIUM).child(mode.menu_label(zh)))
                    .child(div().flex_1().min_w_0().truncate()
                        .text_size(px(11.5)).text_color(if active { ink } else { t.secondary })
                        .child(mode.detail(zh)))
                    .on_mouse_move(cx.listener(move |v, _, _, cx| {
                        if let Some(m) = &mut v.pending.permission.menu {
                            if m.cursor != index && m.modes.get(index) == Some(&mode) {
                                m.cursor = index;
                                cx.notify();
                            }
                        }
                        cx.stop_propagation();
                    }))
                    .on_click(cx.listener(move |v, _, _, cx| {
                        v.choose_permission(mode, cx);
                        cx.stop_propagation();
                    })),
            );
        }
        let mut layer = div().id("permission-scrim").absolute().inset_0().occlude();
        for button in [MouseButton::Left, MouseButton::Right, MouseButton::Middle] {
            layer = layer.on_mouse_down(button, cx.listener(|v, _, _, cx| {
                v.close_permissions(cx);
                cx.stop_propagation();
            }));
        }
        Some(transition::layer(layer.child(panel), !closing))
    }
}

fn permission_icon(mode: Option<Mode>, ink: Hsla) -> gpui::AnyElement {
    if mode == Some(Mode::Plan) {
        return plan::plan_icon(ink).into_any_element();
    }
    if mode.is_none() {
        return div().size(px(13.)).rounded_full().border_1().border_color(ink)
            .flex().items_center().justify_center().text_size(px(10.)).child("?").into_any_element();
    }
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let mut path = gpui::PathBuilder::stroke(px(1.15));
            let at = |x, y| b.origin + gpui::point(px(x), px(y));
            let mut line = |points: &[(f32, f32)]| {
                for (i, &(x, y)) in points.iter().enumerate() {
                    if i == 0 { path.move_to(at(x, y)); } else { path.line_to(at(x, y)); }
                }
            };
            match mode {
                Some(Mode::Auto) => {
                    line(&[(1., 11.), (9., 3.), (11., 5.), (3., 13.), (1., 11.)]);
                    line(&[(7., 5.), (9., 7.)]);
                    for (x, y) in [(3., 3.), (11., 10.)] {
                        line(&[(x, y - 2.), (x, y + 2.)]);
                        line(&[(x - 2., y), (x + 2., y)]);
                    }
                }
                Some(Mode::AcceptEdits) => {
                    line(&[(1., 12.), (2., 8.5), (10., 0.5), (12.5, 3.), (4.5, 11.), (1., 12.)]);
                    line(&[(8., 2.5), (10.5, 5.)]);
                    line(&[(6., 12.), (13., 12.)]);
                }
                Some(Mode::Hosted(AccessMode::ReadOnly)) => {
                    line(&[(2.5, 5.5), (10.5, 5.5), (10.5, 12.), (2.5, 12.), (2.5, 5.5)]);
                    line(&[(4., 5.5), (4., 3.), (5., 1.5), (6.5, 1.), (8., 1.5), (9., 3.), (9., 5.5)]);
                    line(&[(6.5, 8.), (6.5, 10.)]);
                }
                Some(Mode::Manual) => {
                    line(&[(3., 7.), (3., 2.), (5., 2.), (5., 6.)]);
                    line(&[(5., 2.), (5., 1.), (7., 1.), (7., 6.)]);
                    line(&[(7., 2.), (9., 2.), (9., 6.)]);
                    line(&[(9., 4.), (11., 4.), (11., 9.), (9., 12.), (5., 12.),
                        (0.5, 7.), (1.5, 6.), (3., 7.)]);
                }
                _ => {
                    line(&[(6.5, 0.7), (12., 2.5), (11., 8.), (9., 11.), (6.5, 12.5),
                        (4., 11.), (2., 8.), (1., 2.5), (6.5, 0.7)]);
                    if matches!(mode, Some(Mode::Bypass | Mode::Hosted(AccessMode::FullAccess))) {
                        line(&[(7.5, 3.), (5., 6.5), (8., 6.5), (5.5, 10.)]);
                    } else if mode == Some(Mode::Hosted(AccessMode::WorkspaceWrite)) {
                        line(&[(6.5, 1.), (6.5, 12.)]);
                        line(&[(5., 2.), (5., 11.)]);
                        line(&[(3.5, 2.), (3.5, 9.5)]);
                    }
                }
            }
            if let Ok(path) = path.build() {
                w.paint_path(path, ink);
            }
        },
    ).size(px(13.)).into_any_element()
}


#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn running_permission(&self) -> (f32, f32, bool, bool) {
        let control = &self.pending.permission;
        let anchor = control.anchor.get().expect("running permission button").center();
        (anchor.x.into(), anchor.y.into(), control.menu.is_some(), self.switching_permission())
    }

    pub(in crate::workspace_view) fn permission_state(&self) -> (f32, f32, bool, Value) {
        let control = &self.pending.permission;
        let anchor = control.anchor.get().expect("permission button").center();
        let tab = self.launch_tab().expect("launch options");
        let mut params = json!({});
        tab.options.apply(tab.selected, &mut params);
        (anchor.x.into(), anchor.y.into(), control.menu.is_some(), params)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn launch_modes_follow_the_selected_hosts_catalog() {
        let mut launch = Launch::read(&json!({"agents":[
            {"id":"codex","installed":true,"permission_modes":[{"id":"bypass"}]},
            {"id":"claude","installed":true,"permission_modes":[
                {"id":"manual"},{"id":"plan"},{"id":"plan"},{"id":"unsupported"}
            ]}
        ]}));
        assert_eq!(launch.offered, [Mode::Default, Mode::Plan, Mode::Manual]);
        let mut params = json!({});
        launch.apply(PRESETS[0], &mut params);
        assert_eq!(params, json!({}));
        launch.selected = Mode::Plan;
        launch.apply(PRESETS[1], &mut params);
        assert_eq!(params, json!({}));
        launch.apply(PRESETS[0], &mut params);
        assert_eq!(params, json!({"permission_mode":"plan"}));
        launch.refresh(Launch::read(&json!({"agents":[
            {"id":"claude","installed":true,"permission_modes":[{"id":"manual"}]}
        ]})));
        assert_eq!(launch.selected, Mode::Default);
        assert!(Launch::read(&json!({"agents":[{"id":"claude","installed":true}]})).offered.is_empty());
    }

    #[test]
    fn status_uses_the_last_visible_footer_not_a_quoted_reply() {
        assert_eq!(Mode::from_screen("⏵⏵ accept edits on (shift+tab to cycle)"), Some(Mode::AcceptEdits));
        assert_eq!(Mode::from_screen("⏸ Plan mode on\n⏵⏵ AUTO MODE ON"), Some(Mode::Auto));
        assert_eq!(Mode::from_screen("⏵⏵ bypass permissions on"), Some(Mode::Bypass));
        assert_eq!(Mode::from_screen("bypass permissions on\n────────────\n❯ \n────────────\n? for shortcuts"), Some(Mode::Manual));
        assert_eq!(Mode::from_screen("⏸ manual mode on\n────────────\nChoose a response"), None);
        assert_eq!(Mode::from_screen(&format!("plan mode on\n{}", "text\n".repeat(12))), None);
    }

    #[test]
    fn one_shift_tab_per_confirmed_transition_and_no_replay_on_wrap_or_timeout() {
        let now = Instant::now();
        let mut cycle = Cycle { target: Mode::Plan, seen: vec![Mode::Manual], sent: None };
        assert_eq!(cycle.read(None, now), Step::Failed);
        assert_eq!(cycle.read(Some(Mode::Auto), now), Step::Failed);
        assert_eq!(cycle.read(Some(Mode::Manual), now), Step::Press);
        cycle.sent = Some(now);
        assert_eq!(cycle.read(None, now), Step::Wait);
        assert_eq!(cycle.read(Some(Mode::Manual), now), Step::Wait);
        assert_eq!(cycle.read(Some(Mode::AcceptEdits), now), Step::Press);
        assert_eq!(cycle.read(Some(Mode::AcceptEdits), now), Step::Wait);
        assert_eq!(cycle.read(Some(Mode::Manual), now), Step::Failed);
        assert_eq!(cycle.read(Some(Mode::Plan), now), Step::Done);
        assert_eq!(cycle.read(None, now + Duration::from_millis(2500)), Step::Failed);
    }
}
