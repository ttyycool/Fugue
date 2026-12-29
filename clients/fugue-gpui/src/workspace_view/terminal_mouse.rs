//! Secondary buttons retain the originating pane until release.
use super::*;
use crate::terminal::{MouseHover, MousePress};
#[derive(Default)]
pub(super) struct Auxiliary {
    right: Option<MousePress>,
    middle: Option<MousePress>,
    paste: Option<Uuid>,
    hover: Option<MouseHover>,
    #[cfg(windows)]
    capture: Option<std::rc::Rc<std::cell::Cell<bool>>>,
}

// MousePress::drop emits a release using the last pointer position and
// the application's current reporting mode. This must precede DEC focus-out.
fn interrupt_buttons(left: &mut Option<MousePress>, aux: &mut Auxiliary, next: Option<Uuid>) {
    release_buttons(left, aux, |id| Some(id) != next);
    aux.hover = None;
}

fn release_buttons(left: &mut Option<MousePress>, aux: &mut Auxiliary, cancel: impl Fn(Uuid) -> bool) {
    for button in [left, &mut aux.right, &mut aux.middle] {
        if button.as_ref().is_some_and(|p| cancel(p.id)) {
            *button = None;
        }
    }
    if aux.paste.is_some_and(&cancel) {
        aux.paste = None;
    }
    if aux.hover.is_some_and(|hover| cancel(hover.id)) {
        aux.hover = None;
    }
}

impl FugueWorkspace {
    // An explicit history command ends gestures in the target pane. The
    // scrollbar of an unfocused split can move without taking keyboard focus.
    pub(super) fn begin_history_browse(&mut self, id: Uuid) {
        release_buttons(&mut self.reported_left, &mut self.auxiliary, |owner| owner == id);
        if self.focused_pane().is_some_and(|p| p.id == id) {
            self.retain_local_drag(None);
        }
    }

    // GPUI can deliver a queued up or an autoscroll tick before the async
    // cancellation runs. Check the native token in those paths as well.
    pub(super) fn cancel_interrupted_terminal(&mut self) -> bool {
        #[cfg(windows)]
        if self.auxiliary.capture.as_ref().is_some_and(|live| !live.get()) {
            self.auxiliary.capture = None;
            interrupt_buttons(&mut self.reported_left, &mut self.auxiliary, None);
            self.scroller.cancel_drag();
            self.retain_local_drag(None);
            return true;
        }
        false
    }

    #[cfg(windows)]
    pub(super) fn watch_terminal_press(
        &mut self,
        button: MouseButton,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(hwnd) = crate::app_icon::native::hwnd(window) else { return };
        let Some(cancelled) = crate::chrome::capture_buttons(hwnd, button, &mut self.auxiliary.capture)
        else { return };
        cx.spawn_in(window, async move |owner, cx| {
            if cancelled.await.is_ok() {
                let _ = owner.update_in(cx, |v, _, cx| {
                    if v.cancel_interrupted_terminal() {
                        cx.notify();
                    }
                });
            }
        }).detach();
    }

    pub(super) fn focus_terminal_press(
        &mut self,
        id: Uuid,
        button: MouseButton,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<Arc<TerminalPane>> {
        self.cancel_interrupted_terminal();
        let tab = self.active_session_mut()?.active_tab_mut()?;
        if !tab.presents_pane(id) {
            return None;
        }
        tab.focus(id);
        self.filter_focused = false;
        self.blur_find();
        if button != MouseButton::Left || matches!(self.overlay, ActiveOverlay::AppMenu(..)) {
            self.overlay = ActiveOverlay::None;
        }
        self.focus_handle.focus(window);
        self.auxiliary.hover = None;
        // Finish the old pane's gesture and send DEC focus-in before
        // the first click. An exited pane still allows local selection.
        self.window_active = workspace_active(window);
        self.sync_terminal_target(window, cx);
        self.focused_pane().filter(|p| p.id == id)
    }

    pub(super) fn update_terminal_focus(&mut self, next: Option<Arc<TerminalPane>>) -> bool {
        if next
            .as_ref()
            .is_some_and(|pane| self.terminal_focus.owns(pane))
        {
            return false;
        }
        if next.is_none() {
            // Minimized windows can stop rendering before the next blink sync.
            self.blink.park();
            self.cursor_overlay.reset();
        }
        let id = next.as_ref().map(|pane| pane.id);
        interrupt_buttons(&mut self.reported_left, &mut self.auxiliary, id);
        self.retain_local_drag(id);
        self.terminal_focus.update(next)
    }

    // TerminalInputController acknowledges on left and right press.
    // Middle press is reserved for reporting or pasting.
    pub(super) fn acknowledge_terminal(&self, pane: &TerminalPane) {
        if let Some(local) = &pane.local_status {
            local.acknowledge();
        } else if matches!(pane.activity_phase(), Some(Phase::Done | Phase::Error)) {
            if let (Some(client), Some(block)) = (
                self.active_session().and_then(|s| s.client.clone()),
                pane.block_id.clone(),
            ) {
                crate::remote::runtime().spawn(async move {
                    if let Err(err) = client
                        .call_rpc_async("block.acknowledge", serde_json::json!({"block_id":block}))
                        .await
                    {
                        tracing::warn!("Could not acknowledge activity: {err}");
                    }
                });
            }
        }
    }

    // A Find field keeps the keyboard, but only its own hitbox and search
    // results occlude the canvas. Workspace-wide panels block both paths.
    pub(super) fn terminal_motion_allowed(&self) -> bool {
        self.window_active
            && matches!(self.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. })
            && self.workspace_host.is_none()
            && self.path_panel.is_none()
            && self.close_prompt.is_none()
            && self.paste_prompt.is_none()
            && self.footer.popup.is_none()
            && !self.panel_open()
            && !self.settings_sheet_visible()
            && !self.imports.alert(false)
    }

    pub(super) fn terminal_hover(
        &mut self,
        pane: &Arc<TerminalPane>,
        e: &MouseMoveEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let id = pane.id;
        if e.pressed_button.is_some()
            || !self.terminal_motion_allowed()
            || !window.is_window_active()
            || !self.active_session().is_some_and(|s| {
                s.panes.get(&id).is_some_and(|p| Arc::ptr_eq(p, pane))
                    && s.active_tab().is_some_and(|t| t.presents_pane(id))
            })
        {
            self.auxiliary.hover = None;
            return;
        }
        // Only the terminal surface can take focus, never its header or
        // controls. DEC focus reports precede the first any-motion report.
        if self.prefs.behavior.follow_mouse
            && self.reported_left.is_none() && self.selection_drag.is_none()
            && self.auxiliary.right.is_none() && self.auxiliary.middle.is_none()
            && self.auxiliary.paste.is_none() && !self.pane_drag.pressed()
            && !self.tab_input.pending() && !self.tab_drag.owns_preview()
            && !self.session_headers.moving() && !cx.has_active_drag()
            && self.settings_window.is_none()
            && self.terminal_is_target(window) && workspace_active(window)
        {
            if let Some(tab) = self.active_session_mut().and_then(|s| s.active_tab_mut()) {
                if tab.focused_pane != id {
                    tab.focus(id);
                    self.sync_terminal_target(window, cx);
                    cx.notify();
                }
            }
        }
        let Some(m) = self.pane_metrics.get(&id) else {
            self.auxiliary.hover = None;
            return;
        };
        let metrics = *m.lock().unwrap();
        if metrics.hit(e.position.x.into(), e.position.y.into()).is_none() {
            self.auxiliary.hover = None;
            return;
        }
        let previous = self.auxiliary.hover;
        self.auxiliary.hover = pane.report_hover(metrics.mouse_at(e.position), e.modifiers, previous);
    }
    pub(super) fn aux_down(
        &mut self,
        id: Uuid,
        e: &MouseDownEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        cx.stop_propagation();
        if self.close_prompt.is_some() || self.paste_prompt.is_some() {
            return;
        }
        let Some(metrics) = self.pane_metrics.get(&id) else { return };
        let m = *metrics.lock().unwrap();
        let Some(pane) = self.focus_terminal_press(id, e.button, window, cx) else {
            return;
        };
        let location = m.mouse_at(e.position);
        if e.button == MouseButton::Right {
            self.acknowledge_terminal(&pane);
            self.retain_local_drag(None);
            self.auxiliary.right = None;
            self.auxiliary.right = pane.report_button(e.button, location, e.modifiers);
            if self.auxiliary.right.is_none() {
                self.open_terminal_menu(&pane, e.position, window, cx);
            }
        } else {
            self.auxiliary.middle = None;
            self.auxiliary.middle = pane.report_button(e.button, location, e.modifiers);
            self.auxiliary.paste = (self.auxiliary.middle.is_none()
                && m.hit(e.position.x.into(), e.position.y.into()).is_some()).then_some(id);
        }
        #[cfg(windows)]
        if (e.button == MouseButton::Right && self.auxiliary.right.is_some())
            || (e.button == MouseButton::Middle
                && (self.auxiliary.middle.is_some() || self.auxiliary.paste.is_some()))
        {
            self.watch_terminal_press(e.button, window, cx);
        }
        cx.notify();
    }
    pub(super) fn aux_motion(&mut self, e: &MouseMoveEvent) -> bool {
        let press = match e.pressed_button {
            Some(MouseButton::Middle) => self.auxiliary.middle.as_mut(),
            Some(MouseButton::Right) => self.auxiliary.right.as_mut(),
            None => {
                self.auxiliary.middle = None;
                self.auxiliary.right = None;
                self.auxiliary.paste = None;
                return false;
            }
            _ => return false,
        };
        if let Some(press) = press {
            if let Some(m) = self.pane_metrics.get(&press.id) {
                press.motion(m.lock().unwrap().mouse_at(e.position), e.modifiers);
            }
        }
        true
    }
    pub(super) fn aux_up(&mut self, e: &MouseUpEvent, window: &mut Window, cx: &mut Context<Self>) {
        self.cancel_interrupted_terminal();
        let press = if e.button == MouseButton::Middle {
            self.auxiliary.middle.take()
        } else {
            self.auxiliary.right.take()
        };
        if let Some(press) = press {
            if let Some(m) = self.pane_metrics.get(&press.id) {
                press.release(m.lock().unwrap().mouse_at(e.position), e.modifiers);
            }
            return;
        }
        if e.button != MouseButton::Middle {
            return;
        }
        let Some(id) = self.auxiliary.paste.take() else {
            return;
        };
        if self.prefs.pastes_on_middle_click
            && matches!(self.overlay, ActiveOverlay::None)
            && self.focused_pane().is_some_and(|p| p.id == id)
            && self.pane_metrics.get(&id).is_some_and(|m| {
                m.lock()
                    .unwrap()
                    .hit(e.position.x.into(), e.position.y.into())
                    .is_some()
            })
        {
            self.paste_clipboard(window, cx);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(col: f32) -> crate::terminal::MouseLocation {
        TerminalCanvasMetrics {
            cell_w: 8.,
            line_h: 16.,
            cols: 100,
            rows: 24,
            ..Default::default()
        }
        .mouse_at(gpui::point(px(col * 8. + 4.), px(8.)))
    }

    #[test]
    fn interrupt_releases_held_buttons_once_at_their_latest_positions_before_blur() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"\x1b[?1002h\x1b[?1004h\x1b[?1006h");
        let mut focus = crate::terminal::TerminalFocus::default();
        focus.update(Some(pane.clone()));
        let mut left = pane.report_button(MouseButton::Left, at(0.), Default::default());
        let mut aux = Auxiliary {
            right: pane.report_button(MouseButton::Right, at(1.), Default::default()),
            middle: pane.report_button(MouseButton::Middle, at(2.), Default::default()),
            ..Default::default()
        };
        left.as_mut().unwrap().motion(at(4.), Default::default());
        interrupt_buttons(&mut left, &mut aux, None);
        focus.update(None);
        interrupt_buttons(&mut left, &mut aux, None);
        pane.expect_input(
            &mut wire,
            &[
                b"\x1b[I",
                b"\x1b[<0;1;1M",
                b"\x1b[<2;2;1M",
                b"\x1b[<1;3;1M",
                b"\x1b[<32;5;1M",
                b"\x1b[<0;5;1m",
                b"\x1b[<2;2;1m",
                b"\x1b[<1;3;1m",
                b"\x1b[O",
            ],
        );
    }

    #[test]
    fn browsing_history_ends_reports_and_pending_paste_only_in_that_pane() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"\x1b[?1003h\x1b[?1006h");
        let hover = pane.report_hover(at(2.), Default::default(), None);
        pane.expect_input(&mut wire, &[b"\x1b[<35;3;1M"]);
        pane.fixture_output(b"[?1002h[?1006h");
        let mut left = pane.report_button(MouseButton::Left, at(2.), Default::default());
        let mut aux = Auxiliary {
            paste: Some(pane.id),
            hover,
            ..Default::default()
        };
        let peer = Uuid::new_v4();
        release_buttons(&mut left, &mut aux, |id| id == peer);
        assert!(left.is_some() && aux.paste == Some(pane.id) && aux.hover.is_some());
        release_buttons(&mut left, &mut aux, |id| id == pane.id);
        assert!(left.is_none() && aux.paste.is_none() && aux.hover.is_none());
        pane.expect_input(&mut wire, &[b"[<0;3;1M", b"[<0;3;1m"]);
    }

    #[test]
    fn focus_transfer_preserves_a_new_press_and_cancels_only_the_old_gestures() {
        let (old, mut wire) = TerminalPane::fixture_focus();
        let (new, mut other) = TerminalPane::fixture_focus();
        for pane in [&old, &new] {
            pane.fixture_output(b"\x1b[?1002h\x1b[?1006h");
        }
        let mut left = new.report_button(MouseButton::Left, at(1.), Default::default());
        let mut aux = Auxiliary {
            right: old.report_button(MouseButton::Right, at(2.), Default::default()),
            paste: Some(old.id),
            ..Default::default()
        };
        old.fixture_output(b"\x1b[?1002l");
        interrupt_buttons(&mut left, &mut aux, Some(new.id));
        assert!(aux.right.is_none() && aux.paste.is_none());
        old.expect_input(&mut wire, &[b"\x1b[<2;3;1M"]);
        new.expect_input(&mut other, &[b"\x1b[<0;2;1M"]);
        left.take().unwrap().release(at(6.), Default::default());
        new.expect_input(&mut other, &[b"\x1b[<0;7;1m"]);
        aux.paste = Some(new.id);
        interrupt_buttons(&mut left, &mut aux, Some(new.id));
        assert_eq!(aux.paste, Some(new.id));
    }
}
