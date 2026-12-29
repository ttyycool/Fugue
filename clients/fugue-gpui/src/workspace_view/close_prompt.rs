//! CloseConfirmation.swift. Track the exact target while the popover is open:
// a different selection must never turn a confirmation into a different close.
use super::*;
use crate::notifications::Notifications;
pub(super) mod quit_alert;
use std::{cell::RefCell, rc::Rc, time::Instant};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum Scope {
    WindowClose,
    Quit,
    Session(Uuid),
    Tab(Uuid),
    Pane(Uuid),
    OtherTabs(Uuid),
    OtherPanes(Uuid),
}
use Scope::*;

impl Scope {
    fn labels(self) -> (&'static str, &'static str) {
        match self {
            WindowClose => ("Did you mean to close this window?", "Close Window"),
            Quit => ("Did you mean to quit Fugue?", "Quit Fugue"),
            Session(_) => ("Did you mean to close this session?", "Close Session"),
            Tab(_) => ("Did you mean to close this tab?", "Close Tab"),
            Pane(_) => ("Did you mean to close this pane?", "Close Pane"),
            OtherTabs(_) => ("Did you mean to close the other tabs?", "Close Other Tabs"),
            OtherPanes(_) => (
                "Did you mean to close the other panes?",
                "Close Other Panes",
            ),
        }
    }
    fn includes(self, session: Uuid, tab: Uuid, pane: Uuid, backed: bool, selected: Uuid) -> bool {
        match self {
            WindowClose | Quit => !backed,
            Session(id) => id == session,
            Tab(id) => id == tab,
            Pane(id) => id == pane,
            OtherTabs(keep) => keep == selected && tab != keep,
            OtherPanes(keep) => tab == selected && pane != keep,
        }
    }
}
#[derive(Clone, Debug, Eq, PartialEq)]
struct Program {
    session: Uuid,
    tab: Uuid,
    pane: Uuid,
    name: String,
    icon: usize,
    reason: &'static str,
}

fn display_program(program: &str) -> String {
    let name = program.trim().rsplit(['/', '\\']).next().unwrap_or("");
    let name = name
        .rsplit_once('.')
        .filter(|(_, ext)| ext.eq_ignore_ascii_case("exe"))
        .map_or(name, |(stem, _)| stem);
    match name.to_ascii_lowercase().as_str() {
        "" => "Terminal",
        "pwsh" | "powershell" => "PowerShell",
        _ => crate::program::display_name(name).unwrap_or(name),
    }
    .to_string()
}

fn close_reason(pane: &TerminalPane, prefs: &Notifications) -> Option<&'static str> {
    let phase = if let Some(local) = &pane.local_status {
        local.close_phase(prefs)?
    } else {
        // A server with activity.v1 owns the block's status, even when
        // its individual processes report other phases. Release the activity
        // lock before consulting the legacy process records.
        let summary = pane.activity.lock().unwrap().as_ref().map(|a| (a.phase, a.seen));
        match summary {
            Some((Phase::Done, seen)) if seen || !prefs.shows(Phase::Done, Channel::Tabs) => {
                return None;
            }
            Some((phase, _)) => phase,
            None => {
                let reports = pane.reports.lock().unwrap();
                crate::terminal::status::close_phase(reports.as_ref()?.values(), prefs)?
            }
        }
    };
    match phase {
        Phase::Blocked => Some("is waiting on a response"),
        Phase::Working => Some("is still working"),
        Phase::Done => Some("has a response you haven’t seen"),
        _ => None,
    }
}

#[derive(Clone, Default)]
pub(super) struct Anchors(Rc<RefCell<HashMap<Uuid, gpui::Bounds<Pixels>>>>);
impl Anchors {
    pub(super) fn measure(&self, id: Uuid) -> impl IntoElement {
        self.measure_with(id, Some)
    }

    // An inserting sidebar label still lays out at its final height inside
    // a growing clip. Its hidden part cannot own the row below it.
    pub(super) fn measure_row(&self, id: Uuid, height: f32) -> impl IntoElement {
        self.measure_with(id, move |mut r| {
            r.size.height = r.size.height.min(px(height));
            (r.size.height > px(0.)).then_some(r)
        })
    }

    fn control_in_row(&self, id: Uuid, control: gpui::Bounds<Pixels>) -> Option<gpui::Bounds<Pixels>> {
        let clipped = control.intersect(&self.frame(id)?);
        (clipped.size.width > px(0.) && clipped.size.height > px(0.)).then_some(clipped)
    }

    // The row is measured before its children. Clip only to the animated
    // slot here, leaving the scroll viewport to Anchor::in_strip.
    pub(super) fn measure_tab_control(&self, id: Uuid, rows: Self) -> impl IntoElement {
        self.measure_with(id, move |r| rows.control_in_row(id, r))
    }

    fn measure_with(
        &self,
        id: Uuid,
        visible: impl Fn(gpui::Bounds<Pixels>) -> Option<gpui::Bounds<Pixels>> + 'static,
    ) -> impl IntoElement {
        let rects = self.0.clone();
        gpui::canvas(
            move |r, _, _| {
                if let Some(frame) = visible(r) {
                    rects.borrow_mut().insert(id, frame);
                }
            },
            |_, _, _, _| {},
        )
        .absolute()
        .inset_0()
    }
    pub(super) fn frame(&self, id: Uuid) -> Option<gpui::Bounds<Pixels>> {
        self.0.borrow().get(&id).copied()
    }
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn forget_frame(&self, id: Uuid) {
        self.0.borrow_mut().remove(&id);
    }
    pub(super) fn clear(&self) {
        self.0.borrow_mut().clear()
    }
    pub(super) fn position(&self, scope: Scope) -> Option<(f32, f32)> {
        let id = match scope {
            Tab(id) | OtherTabs(id) | Session(id) | Pane(id) | OtherPanes(id) => id,
            _ => return None,
        };
        let map = self.0.borrow();
        let rect = map.get(&id)?;
        let x = f32::from(rect.origin.x) + f32::from(rect.size.width) * 0.5;
        Some((x, f32::from(rect.origin.y + rect.size.height)))
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
struct Anchor {
    x: f32,
    top: f32,
    bottom: f32,
}
impl Anchor {
    // Like NativeTabStripView, keep a partly visible target's original
    // geometry. Entirely clipped controls must fall back to the row/header.
    fn in_strip(rect: gpui::Bounds<Pixels>, viewport: gpui::Bounds<Pixels>) -> Option<Self> {
        (viewport.size.width > px(0.) && viewport.size.height > px(0.)
            && rect.intersects(&viewport)).then(|| Self::from_rect(rect))
    }

    fn from_rect(rect: gpui::Bounds<Pixels>) -> Self {
        Self {
            x: rect.center().x.into(),
            top: rect.origin.y.into(),
            bottom: rect.bottom().into(),
        }
    }

    fn window_button(above: bool, compact: bool) -> Self {
        let (x, y) = crate::chrome::light_origin(above, compact);
        Self {
            x: x + 7.,
            top: y,
            bottom: y + 14.,
        }
    }

    fn resolve(target: Option<Self>, w: f32, h: f32) -> Self {
        // CloseConfirmationPresenter converts its fallback from window coordinates.
        // AppKit's y = 0 is the bottom of the window, including in full screen.
        target
            .filter(|a| a.bottom > 0. && a.top < h && a.x >= 0. && a.x <= w)
            .unwrap_or(Self {
                x: w * 0.5,
                top: (h - 44.).max(0.),
                bottom: h,
            })
    }

    fn placement(self, width: f32, height: f32, w: f32, h: f32) -> (f32, f32, bool) {
        let left = (self.x - width / 2.).clamp(8., (w - width - 8.).max(8.));
        let above = self.bottom + height + 16. > h && self.top > h - self.bottom;
        let top = if above {
            self.top - height - 8.
        } else {
            self.bottom + 8.
        };
        (left, top.clamp(6., (h - height - 8.).max(6.)), above)
    }
}

pub(super) struct Request {
    pub(super) scope: Scope,
    // Header controls can close one pane of a split, never the last
    // surviving pane. Keep that distinction through a busy confirmation.
    header: Option<pane_header::Target>,
    busy: Vec<Program>,
    targets: Vec<Uuid>,
    anchor: Option<Anchor>,
    opened: Instant,
    fallback: bool,
    cancel_selected: bool,
    buttons: settings_switch::Buttons,
    scroll: gpui::ScrollHandle,
}

const DURATION: f32 = 0.15;

fn opening(seconds: f32) -> f32 {
    1. - (1. - (seconds / DURATION).clamp(0., 1.)).powi(3)
}

impl Request {
    pub(super) fn cancel_press(&self) {
        self.buttons.cancel();
    }
}

// Retain only the presentation. The live request stops owning input immediately.
pub(super) struct Dismissal {
    request: Request,
    started: Instant,
    from: f32,
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) elapsed: Option<f32>,
}

impl Dismissal {
    fn alpha(&self) -> f32 {
        let elapsed = self.started.elapsed().as_secs_f32();
        #[cfg(all(windows, feature = "visual-tests"))]
        let elapsed = self.elapsed.unwrap_or(elapsed);
        self.from * (1. - opening(elapsed))
    }
}

impl FugueWorkspace {
    fn collect_close(&self, scope: Scope, targets: &mut Vec<Uuid>, busy: &mut Vec<Program>) {
        if scope == WindowClose && Rc::strong_count(&self.mirrors) > 1 {
            return;
        }
        for s in &self.sessions {
            if matches!(scope, OtherPanes(_) | OtherTabs(_)) && s.id != self.active_session {
                continue;
            }
            for t in &s.tabs {
                for id in t.pane_ids() {
                    if !scope.includes(s.id, t.id, id, s.client.is_some(), s.selected_tab) {
                        continue;
                    }
                    let Some(pane) = s.panes.get(&id) else {
                        continue;
                    };
                    if matches!(scope, Quit | WindowClose) && pane.block_id.is_some() {
                        continue;
                    }
                    if scope == Quit && targets.contains(&id) {
                        continue;
                    }
                    targets.push(id);
                    if pane.exit.finished() {
                        continue;
                    }
                    let Some(why) = close_reason(pane, &self.prefs.notifications) else {
                        continue;
                    };
                    let name = display_program(&pane.program_name.lock().unwrap());
                    let icon = crate::program::for_pane(pane);
                    busy.push(Program {
                        session: s.id,
                        tab: t.id,
                        pane: id,
                        name,
                        icon,
                        reason: why,
                    });
                }
            }
        }
    }

    fn prompt_anchor(&self, scope: Scope) -> Option<Anchor> {
        if let Some((x, bottom)) = self.panel_close_anchor(scope) {
            return Some(Anchor {
                x,
                top: bottom - 24.,
                bottom,
            });
        }
        let viewport = if self.prefs.tab_style.is_sidebar() {
            self.prefs.sidebar_visible.then(|| self.session_headers.scroll.bounds())
        } else {
            Some(self.above_strip_bounds())
        };
        let row = |id| Anchor::in_strip(self.close_anchors.frame(id)?, viewport?);
        let control = |id| Anchor::in_strip(self.close_controls.frame(id)?, viewport?);
        let header = |id| {
            let rect = self.close_anchors.frame(id)?;
            Some(Anchor {
                x: f32::from(rect.right()) - 19.,
                ..Anchor::from_rect(rect)
            })
        };
        match scope {
            WindowClose | Quit => None,
            Session(id) => {
                if let (Some(label), Some(frame)) = (control(id), row(id)) {
                    return Some(Anchor {
                        x: label.x,
                        bottom: frame.bottom - 4.,
                        ..frame
                    });
                }
                let session = self.sessions.iter().find(|s| s.id == id)?;
                row(session.selected_tab)
            }
            Tab(id) => control(id)
                .or_else(|| row(id))
                .or_else(|| header(self.focused_pane()?.id)),
            OtherTabs(keep) => row(keep),
            Pane(id) | OtherPanes(id) => {
                header(id).or_else(|| row(self.active_session()?.selected_tab))
            }
        }
    }

    fn close_request(&self, scope: Scope, cx: &Context<Self>) -> Request {
        let (mut targets, mut busy) = (vec![], vec![]);
        self.collect_close(scope, &mut targets, &mut busy);
        if scope == Quit {
            for handle in cx
                .windows()
                .into_iter()
                // This window is already borrowed during native key and click dispatch.
                .filter(|w| w.window_id() != self.window_id)
                .filter_map(|w| w.downcast::<Self>())
            {
                if let Ok(entity) = handle.entity(cx) {
                    if entity.entity_id() != cx.entity_id() {
                        entity
                            .read(cx)
                            .collect_close(scope, &mut targets, &mut busy);
                    }
                }
            }
        }
        Request {
            scope,
            header: None,
            targets,
            busy,
            anchor: self.prompt_anchor(scope),
            opened: Instant::now(),
            fallback: false,
            cancel_selected: false,
            buttons: Default::default(),
            scroll: Default::default(),
        }
    }

    // Only the explicitly bound pane.close action closes directly. Ctrl+W,
    // the palette and menu commands all go through request_close.
    pub(super) fn close_pane_only(&mut self, window: &mut gpui::Window, cx: &mut Context<Self>) {
        if self.close_prompt.is_some() || quit_alert::bring_forward(cx) {
            return;
        }
        let Some(pane) = self.focused_pane() else {
            return;
        };
        let request = self.close_request(Pane(pane.id), cx);
        self.perform_close(request, window, cx);
        cx.notify();
    }

    pub(super) fn request_close(
        &mut self,
        scope: Scope,
        window: &mut gpui::Window,
        cx: &mut Context<Self>,
    ) {
        if quit_alert::bring_forward(cx) {
            return;
        }
        if self.workspace_host.is_some() && scope != Scope::Quit {
            self.dismiss_workspace_host(cx);
            return;
        }
        // Alt+F4 and taskbar Close bypass the disabled red button and the
        // sheet's key handlers. A paste or import must keep its parent alive.
        if scope == WindowClose && self.blocks_window_controls(window.is_fullscreen()) {
            return;
        }
        let request = self.close_request(scope, cx);
        self.present_close_request(request, window, cx);
    }

    pub(super) fn request_header_close(
        &mut self,
        target: pane_header::Target,
        window: &mut gpui::Window,
        cx: &mut Context<Self>,
    ) {
        if !self.accepts_pane_header() || !target.can_close(self) || quit_alert::bring_forward(cx) {
            return;
        }
        let mut request = self.close_request(Pane(target.pane), cx);
        request.header = Some(target);
        self.present_close_request(request, window, cx);
    }

    pub(super) fn dismiss_stale_header_close(&mut self) {
        if self.close_prompt.as_ref().and_then(|r| r.header.as_ref())
            .is_some_and(|target| !target.can_close(self))
        {
            self.dismiss_close();
        }
    }

    fn present_close_request(
        &mut self, request: Request, window: &mut gpui::Window, cx: &mut Context<Self>,
    ) {
        let scope = request.scope;
        self.paste_prompt = None;
        if !request.busy.is_empty() || !request.header.as_ref().is_some_and(|target| {
            self.focused_pane().is_some_and(|pane| pane.id != target.pane)
        }) {
            self.ime_preedit = None;
        }
        // A Find field belongs to its pane. A background close or a
        // cancelled popover must not send the next keystroke to the PTY.
        if !matches!(self.overlay, ActiveOverlay::Find { .. } | ActiveOverlay::EditHost(_)) {
            self.overlay = ActiveOverlay::None;
        }
        self.close_prompt = None;
        self.closing_prompt = None;
        if request.busy.is_empty() {
            self.perform_close(request, window, cx);
        } else {
            if scope == Quit {
                quit_alert::show(self, &request, window, cx);
            }
            self.close_prompt = Some(request);
        }
        cx.notify();
    }

    pub(super) fn confirm_close(&mut self, window: &mut gpui::Window, cx: &mut Context<Self>) {
        let Some(old) = self.close_prompt.take() else {
            return;
        };
        if old.header.as_ref().is_some_and(|target| !target.can_close(self)) {
            self.retire_close(old);
            cx.notify();
            return;
        }
        let mut now = self.close_request(old.scope, cx);
        now.header = old.header.clone();
        if (old.scope == Quit && now.busy.is_empty())
            || (now.targets == old.targets && now.busy.iter().all(|p| old.busy.contains(p)))
        {
            if !matches!(old.scope, WindowClose | Quit) {
                self.retire_close(old);
            }
            self.perform_close(now, window, cx);
        } else if (old.scope == Quit && !now.busy.is_empty()) || now.targets == old.targets {
            self.close_prompt = Some(Request {
                fallback: old.fallback,
                ..now
            });
        }
        cx.notify();
    }

    fn perform_close(
        &mut self,
        request: Request,
        window: &mut gpui::Window,
        cx: &mut Context<Self>,
    ) {
        let previous = self.focused_pane().map(|pane| pane.id);
        match request.scope {
            WindowClose => {
                if Rc::strong_count(&self.mirrors) == 1 {
                    self.save_before_quit(cx, true);
                    self.detach_all_for_shutdown();
                }
                close_native(window, cx);
            }
            Quit => {
                self.save_before_quit(cx, false);
                self.detach_all_for_shutdown();
                cx.quit();
            }
            // A sidebar menu may belong to a different session. Closing by ID
            // preserves both the active session and its live terminal focus.
            Session(id) => self.close_session_or_window(id, window, cx),
            Tab(id) | Pane(id) => {
                let is_tab = matches!(request.scope, Tab(_));
                if let Some(owner) = self.sessions.iter_mut().find(|s| {
                    if is_tab {
                        s.tabs.iter().any(|t| t.id == id)
                    } else {
                        s.panes.contains_key(&id)
                    }
                }) {
                    let empty = if is_tab {
                        owner.close_tab(id)
                    } else {
                        owner.close_pane(id)
                    };
                    if empty {
                        let owner_id = owner.id;
                        self.close_session_or_window(owner_id, window, cx);
                    }
                }
            }
            OtherTabs(keep) => {
                if let Some(s) = self
                    .active_session_mut()
                    .filter(|s| s.selected_tab == keep && s.tabs.iter().any(|t| t.id == keep))
                {
                    let ids = s
                        .tabs
                        .iter()
                        .filter(|t| t.id != keep)
                        .map(|t| t.id)
                        .collect::<Vec<_>>();
                    for id in ids {
                        s.close_tab(id);
                    }
                }
            }
            OtherPanes(keep) => {
                if let Some(s) = self
                    .active_session_mut()
                    .filter(|s| s.active_tab().is_some_and(|t| t.focused_pane == keep))
                {
                    for id in request.targets {
                        s.close_pane(id);
                    }
                    if let Some(tab) = s.active_tab_mut() {
                        tab.zoomed_pane = None;
                    }
                }
            }
        }
        if !matches!(request.scope, WindowClose | Quit) {
            self.follow_pane_change(previous);
        }
    }

    pub(super) fn go_to_busy(
        &mut self,
        index: usize,
        window: &mut gpui::Window,
        cx: &mut Context<Self>,
    ) {
        let Some(p) = self.close_prompt.as_ref().and_then(|r| r.busy.get(index)).cloned() else {
            return;
        };
        self.dismiss_close();
        if let Some(s) = self.sessions.iter_mut().find(|s| s.id == p.session) {
            if s.tabs.iter().any(|t| t.id == p.tab && t.pane_ids().contains(&p.pane)) {
                self.active_session = p.session;
                // goToBusyProgram explicitly selects even the currently zoomed pane.
                s.select_tab_unzoomed(p.tab);
                s.collapsed = false;
                if let Some(tab) = s.active_tab_mut() {
                    tab.focus(p.pane);
                }
                self.tab_preview.clear();
                self.dismiss_activity_panel();
                self.filter_focused = false;
                self.focus_navigation_target(window);
                self.focus_handle.focus(window);
            }
        }
        cx.notify();
    }
}

impl FugueWorkspace {
    fn close_motion(&self) -> bool {
        self.prefs.motion != Motion::Off && !crate::config::reduce_motion()
    }

    pub(super) fn close_prompt_key(
        &mut self,
        event: &gpui::KeyDownEvent,
        window: &mut gpui::Window,
        cx: &mut Context<Self>,
    ) {
        use quit_alert::AlertKey;
        let Some(request) = self.close_prompt.as_mut() else {
            return;
        };
        if request.scope == Quit && request.fallback {
            if event.is_held {
                return;
            }
            request.buttons.cancel();
            match quit_alert::alert_key(&event.keystroke) {
                Some(AlertKey::Toggle) => request.cancel_selected = !request.cancel_selected,
                Some(AlertKey::Activate) if !request.cancel_selected => self.confirm_close(window, cx),
                Some(AlertKey::Activate | AlertKey::Cancel) => self.dismiss_close(),
                None => {}
            }
            cx.notify();
        } else if event.keystroke.key == "escape" {
            self.dismiss_close();
            cx.notify();
        }
    }

    pub(super) fn dismiss_close(&mut self) {
        let Some(request) = self.close_prompt.take() else {
            return;
        };
        self.retire_close(request);
    }

    fn retire_close(&mut self, request: Request) {
        request.cancel_press();
        if request.scope != Quit && self.close_motion() {
            self.closing_prompt = Some(Dismissal {
                started: Instant::now(),
                from: opening(request.opened.elapsed().as_secs_f32()),
                request,
                #[cfg(all(windows, feature = "visual-tests"))]
                elapsed: None,
            });
        }
    }

    pub(super) fn render_close_prompt(
        &mut self,
        window: &mut gpui::Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let (req, live, alpha) = if let Some(request) = &self.close_prompt {
            let alpha = if self.close_motion() {
                opening(request.opened.elapsed().as_secs_f32())
            } else {
                1.
            };
            (request, true, alpha)
        } else {
            let closing = self.closing_prompt.as_ref()?;
            let alpha = closing.alpha();
            if alpha <= 0.
                || !self.close_motion()
                || !self.window_active
                || self.paste_prompt.is_some()
                || !matches!(self.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. })
            {
                self.closing_prompt = None;
                return None;
            }
            (&closing.request, false, alpha)
        };
        if !live || alpha < 1. {
            window.request_animation_frame();
        }
        let quit = req.scope == Quit;
        if quit && !req.fallback {
            return None;
        }
        let t = self.theme();
        let (question, confirm) = req.scope.labels();
        let (question, confirm, cancel) = (self.tr(question), self.tr(confirm), self.tr("Cancel"));
        let measure = |s: &str, size: f32, bold: bool| {
            let mut font = window.text_style().font();
            if bold {
                font.weight = FontWeight::SEMIBOLD;
            }
            let run = gpui::TextRun {
                len: s.len(),
                font,
                color: t.foreground.into(),
                background_color: None,
                underline: None,
                strikethrough: None,
            };
            f32::from(
                window
                    .text_system()
                    .shape_line(s.to_owned().into(), px(size), &[run], None)
                    .width,
            )
            .ceil()
        };
        let viewport = window.viewport_size();
        let (w, h) = (f32::from(viewport.width), f32::from(viewport.height));
        let mut lines = if quit {
            quit_alert::details(&req.busy, self.prefs.language)
        } else {
            req.busy
                .iter()
                .map(|p| format!("{} {}", p.name, self.tr(p.reason)))
                .collect::<Vec<_>>()
        };
        let widest = lines
            .iter()
            .map(|s| measure(s, 11., false))
            .fold(0., f32::max);
        let width = (measure(question, 12., true) + 30.)
            .max(2. * (measure(confirm, 12., false).max(measure(cancel, 12., false)) + 24.) + 29.)
            .max((widest + 72.).min(if quit { 350. } else { 200. }))
            .min((w - 16.).max(1.));
        // Leave the navigation glyph fully visible even with a long program name.
        let text_width = (width - if quit { 34. } else { 72. }).max(0.);
        for line in &mut lines {
            if measure(line, 11., false) > text_width {
                let shaped = window.text_system().shape_line(
                    line.clone().into(),
                    px(11.),
                    &[gpui::TextRun {
                        len: line.len(),
                        font: window.text_style().font(),
                        color: t.foreground.into(),
                        background_color: None,
                        underline: None,
                        strikethrough: None,
                    }],
                    None,
                );
                let end = shaped
                    .closest_index_for_x(px((text_width - measure("…", 11., false) - 4.).max(0.)));
                line.truncate(end);
                line.push('…');
            }
        }
        let list_height = (lines.len() as f32 * 19. - 4.)
            .max(15.)
            .min((h - 145.).clamp(30., 380.));
        let height = 82. + list_height;
        let target = match req.scope {
            WindowClose => (!window.is_fullscreen()).then(|| {
                Anchor::window_button(
                    self.prefs.tab_style == TabStyle::Above,
                    self.prefs.pane_style == PaneStyle::Compact,
                )
            }),
            _ => req.anchor,
        };
        let anchor = Anchor::resolve(target, w, h);
        let (left, top, above) = if quit {
            ((w - width) * 0.5, (h - height) * 0.5, false)
        } else {
            anchor.placement(width, height, w, h)
        };
        let x = anchor.x;
        let opened = req.opened;
        let fill = t.palette_surface();
        let red: Hsla = rgb(if t.dark { 0xff453a } else { 0xc6242c }).into();
        let mut buttons = div().flex().gap(px(7.)).mt(px(13.)).w_full();
        for (label, destructive) in [(cancel, false), (confirm, true)] {
            let ink = if destructive { red } else { t.foreground };
            let base = if destructive { 0.14 } else { 0.07 };
            let key = if destructive {
                "confirm-close"
            } else {
                "cancel-close"
            };
            buttons = buttons.child(
                req.buttons
                    .capsule(
                        key,
                        live,
                        cx.listener(move |this, _, win, cx| {
                            cx.stop_propagation();
                            if !this
                                .close_prompt
                                .as_ref()
                                .is_some_and(|r| r.opened == opened)
                            {
                                return;
                            }
                            if destructive {
                                this.confirm_close(win, cx)
                            } else {
                                this.dismiss_close();
                                cx.notify();
                            }
                        }),
                    )
                    .flex_1()
                    .h(px(24.))
                    .when(quit && destructive != req.cancel_selected, |d| {
                        d.border_2().border_color(t.accent_solid)
                    })
                    .bg(Hsla { a: base, ..ink })
                    .text_color(ink)
                    .when(req.buttons.held(key) == Some(true), |d| d.opacity(0.6))
                    .flex()
                    .items_center()
                    .justify_center()
                    .child(label),
            );
        }
        let list = div()
            .id("busy-programs")
            .mt(px(8.))
            .px(px(6.))
            .max_h(px(list_height))
            .when_else(
                live,
                |d| d.overflow_y_scroll().track_scroll(&req.scroll),
                |d| {
                    let frozen = gpui::ScrollHandle::new();
                    frozen.set_offset(req.scroll.offset());
                    d.overflow_hidden().track_scroll(&frozen)
                },
            )
            .flex()
            .flex_col()
            .gap(px(4.))
            .text_size(px(11.))
            .line_height(px(15.))
            .text_color(t.secondary)
            .children(lines.into_iter().enumerate().map(|(i, line)| {
                div()
                    .h(px(15.))
                    .flex_shrink_0()
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .when(!quit, |d| {
                        let icon = req.busy[i].icon;
                        let glyph = if crate::program::shell(icon) {
                            crate::chrome::pane_symbol(">_", t.secondary).into_any_element()
                        } else {
                            crate::program::header(icon, t.secondary)
                                .size(px(12.))
                                .into_any_element()
                        };
                        d.child(
                            div()
                                .size(px(12.))
                                .flex_shrink_0()
                                .flex()
                                .items_center()
                                .justify_center()
                                .child(glyph),
                        )
                    })
                    .child(div().min_w_0().truncate().child(line))
                    .when(!quit, |d| {
                        let key = format!("go-busy-{i}");
                        let held = req.buttons.held(&key) == Some(true);
                        d.child(
                            req.buttons
                                .capsule(
                                    key,
                                    live,
                                    cx.listener(move |this, _, win, cx| {
                                        cx.stop_propagation();
                                        if !this
                                            .close_prompt
                                            .as_ref()
                                            .is_some_and(|r| r.opened == opened)
                                        {
                                            return;
                                        }
                                        this.go_to_busy(i, win, cx);
                                    }),
                                )
                                .size(px(13.))
                                .flex_shrink_0()
                                .rounded_full()
                                .flex()
                                .justify_center()
                                .items_center()
                                .bg(t.secondary)
                                .when(held, |d| d.opacity(0.6))
                                .child(
                                    gpui::canvas(
                                        |_, _, _| (),
                                        move |r, _, win, _| {
                                            let point =
                                                |x, y| r.center() + gpui::point(px(x), px(y));
                                            let mut path = gpui::PathBuilder::stroke(px(1.2));
                                            path.move_to(point(-3.5, 0.));
                                            path.line_to(point(3.25, 0.));
                                            path.move_to(point(0.25, -3.));
                                            path.line_to(point(3.25, 0.));
                                            path.line_to(point(0.25, 3.));
                                            if let Ok(path) = path.build() {
                                                win.paint_path(path, fill);
                                            }
                                        },
                                    )
                                    .size_full(),
                                ),
                        )
                    })
            }));
        let panel = div()
            .id("close-popover")
            .absolute()
            .left(px(left))
            .top(px(top + (if above { 3. } else { -3. }) * (1. - alpha)))
            .w(px(width))
            .rounded(px(13.))
            .shadow(t.palette_shadow())
            .bg(fill)
            .text_size(px(12.))
            .line_height(px(15.))
            .text_color(t.foreground)
            .px(px(11.))
            .pt(px(12.))
            .pb(px(10.))
            .flex()
            .flex_col()
            .when(live, |d| {
                d.on_any_mouse_down(|_, _, cx| cx.stop_propagation())
            })
            .when(!quit, |d| {
                d.child(
                    div()
                        .absolute()
                        .when_else(above, |d| d.bottom(px(-7.)), |d| d.top(px(-7.)))
                        .left(px((x - left - 8.).clamp(7., (width - 23.).max(7.))))
                        .child(
                            gpui::canvas(
                                |_, _, _| {},
                                move |r, _, win, _| {
                                    let mut arrow = gpui::PathBuilder::fill();
                                    let p = r.origin;
                                    let base = if above { 0. } else { 8. };
                                    arrow.move_to(p + gpui::point(px(0.), px(base)));
                                    arrow.line_to(p + gpui::point(px(8.), px(8. - base)));
                                    arrow.line_to(p + gpui::point(px(16.), px(base)));
                                    arrow.close();
                                    if let Ok(path) = arrow.build() {
                                        win.paint_path(path, fill);
                                    }
                                },
                            )
                            .w(px(16.))
                            .h(px(8.)),
                        ),
                )
            })
            .child(
                div()
                    .px(px(4.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .whitespace_nowrap()
                    .child(question),
            )
            .child(list)
            .child(buttons);
        Some(
            div()
                .id("close-popover-shield")
                .absolute()
                .inset_0()
                .opacity(alpha)
                .when(quit, |d| d.bg(hsla(0., 0., 0., 0.1)))
                .when(live, |d| {
                    d.occlude().on_any_mouse_down(cx.listener(move |this, _, _, cx| {
                        cx.stop_propagation();
                        // The fallback quit alert is modal, like NSAlert.
                        if !quit {
                            this.dismiss_close();
                            cx.notify();
                        }
                    }))
                })
                .child(panel)
                .into_any_element(),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn close_transition_does_not_flash_during_early_cancellation() {
        assert_eq!(opening(0.), 0.);
        assert_eq!(opening(DURATION), 1.);
        let from = opening(0.03);
        assert!((from - 0.488).abs() < 0.001);
        assert_eq!(from * (1. - opening(0.)), from);
        assert!(from * (1. - opening(0.03)) < from);
        assert_eq!(from * (1. - opening(1.)), 0.);
    }

    #[test]
    fn animated_tab_control_never_extends_into_another_row_or_caption() {
        let id = Uuid::new_v4();
        let rect = |x, y, w, h| gpui::Bounds::new(
            gpui::point(px(x), px(y)), gpui::size(px(w), px(h)),
        );
        let rows = Anchors::default();
        let close = rect(100., 80., 22., 22.);
        assert_eq!(rows.control_in_row(id, close), None);
        for (row, expected) in [
            (rect(10., 76., 120., 4.), None),
            (rect(10., 76., 120., 8.5), Some(rect(100., 80., 22., 4.5))),
            (rect(60., 75., 38., 32.), None),
            (rect(60., 75., 45., 32.), Some(rect(100., 80., 5., 22.))),
            (rect(60., 75., 70., 32.), Some(close)),
        ] {
            rows.0.borrow_mut().insert(id, row);
            assert_eq!(rows.control_in_row(id, close), expected);
        }
    }

    #[test]
    fn close_anchor_skips_scrolled_out_controls_but_keeps_partial_rows() {
        let rect = |x, y, width, height| {
            gpui::Bounds::new(gpui::point(px(x), px(y)), gpui::size(px(width), px(height)))
        };
        let strip = rect(112., 8., 300., 32.);
        assert_eq!(Anchor::in_strip(rect(412., 12., 22., 22.), strip), None);
        let row = rect(348., 8., 128., 32.);
        assert_eq!(Anchor::in_strip(row, strip), Some(Anchor::from_rect(row)));
        let sidebar = rect(8., 62., 220., 400.);
        assert_eq!(Anchor::in_strip(rect(10., 32., 200., 30.), sidebar), None);
        assert_eq!(Anchor::in_strip(rect(10., 462., 200., 30.), sidebar), None);
        assert!(Anchor::in_strip(rect(10., 33., 200., 30.), sidebar).is_some());
    }

    #[test]
    fn missing_or_offscreen_close_anchor_uses_window_bottom() {
        let offscreen = Anchor { x: 360., top: 805., bottom: 835. };
        for target in [None, Some(offscreen)] {
            let anchor = Anchor::resolve(target, 1280., 800.);
            assert_eq!(anchor.placement(220., 97., 1280., 800.), (530., 651., true));
        }
        let compact = Anchor::window_button(false, true);
        let sidebar = Anchor::window_button(false, false);
        assert_eq!((compact.x, compact.top, compact.bottom), (19., 12., 26.));
        assert_eq!((sidebar.x, sidebar.top, sidebar.bottom), (25., 18., 32.));
        assert_eq!(Anchor::resolve(Some(compact), 640., 480.), compact);
    }

    #[test]
    fn popover_follows_target_and_flips_near_bottom() {
        let anchor = Anchor::window_button(true, false);
        assert_eq!(anchor.placement(220., 97., 1280., 800.), (8., 38., false));
        let anchor = Anchor {
            x: 1253.,
            top: 751.,
            bottom: 783.,
        };
        assert_eq!(
            anchor.placement(220., 97., 1280., 800.),
            (1052., 646., true)
        );
        let anchor = Anchor {
            x: 300.,
            top: 480.,
            bottom: 515.,
        };
        assert_eq!(
            anchor.placement(220., 97., 1280., 800.),
            (190., 523., false)
        );
    }
    #[test]
    fn busy_rows_use_catalog_names_and_clean_executable_paths() {
        assert_eq!(display_program(r"C:\tools\codex.EXE"), "Codex");
        assert_eq!(display_program("/bin/pwsh"), "PowerShell");
        assert_eq!(display_program("助手.exe"), "助手");
        assert_eq!(display_program(""), "Terminal");
    }
    #[test]
    fn busy_unseen_done_and_unrelated_states() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mut prefs = Notifications::default();
        let mut a = BlockActivity::idle(0);
        for (phase, seen, ask) in [
            (Phase::Blocked, true, true),
            (Phase::Working, true, true),
            (Phase::Done, true, false),
            (Phase::Done, false, true),
            (Phase::Error, false, false),
            (Phase::Idle, false, false),
        ] {
            a.phase = phase;
            a.seen = seen;
            *pane.activity.lock().unwrap() = Some(a.clone());
            assert_eq!(close_reason(&pane, &prefs).is_some(), ask);
        }
        prefs.toggle(Some(Status::Done), Some(Channel::Tabs));
        a.phase = Phase::Done;
        a.seen = false;
        *pane.activity.lock().unwrap() = Some(a);
        assert_eq!(close_reason(&pane, &prefs), None);
    }

    #[test]
    fn legacy_reports_are_used_only_when_the_server_has_no_activity() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mut prefs = Notifications::default();
        prefs.toggle(None, Some(Channel::Tabs));
        let raw = fugue_protocol::ProgramStatusRecord {
            id: "worker".into(), state: 1, seen: true, app: String::new(),
            title: String::new(), message: String::new(), progress: -1, kind: 0, updated_at_ms: 0,
        };
        *pane.reports.lock().unwrap() = Some([(raw.id.clone(), raw)].into());
        *pane.activity.lock().unwrap() = None;
        assert_eq!(close_reason(&pane, &prefs), Some("is still working"));
        let mut a = BlockActivity::idle(0);
        *pane.activity.lock().unwrap() = Some(a.clone());
        assert_eq!(close_reason(&pane, &prefs), None);
        a.phase = Phase::Blocked;
        *pane.activity.lock().unwrap() = Some(a);
        assert_eq!(close_reason(&pane, &prefs), Some("is waiting on a response"));
    }
    #[test]
    fn only_targets_that_would_terminate_are_listed() {
        let [s, t, p, other] = std::array::from_fn(|_| Uuid::new_v4());
        for scope in [WindowClose, Quit] {
            assert!(!scope.includes(s, t, p, true, t));
            assert!(scope.includes(s, t, p, false, t));
        }
        for scope in [
            Session(s),
            Tab(t),
            Pane(p),
            OtherTabs(other),
            OtherPanes(other),
        ] {
            assert!(scope.includes(
                s,
                t,
                p,
                true,
                if matches!(scope, OtherTabs(_)) {
                    other
                } else {
                    t
                }
            ));
        }
        for scope in [
            Session(other),
            Tab(other),
            Pane(other),
            OtherTabs(t),
            OtherPanes(p),
        ] {
            assert!(!scope.includes(s, t, p, false, t));
        }
    }
}
