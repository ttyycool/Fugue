//! Terminal window composition. The Agents application never builds this view.
use super::*;

impl FugueWorkspace {
    pub(super) fn poll_terminal_window(window: &mut Window, cx: &mut Context<Self>) {
        // GPUI suspends frame requests when minimized. A hidden HWND can
        // remain active in its input queue, so activation alone isn't enough.
        #[cfg(windows)]
        let hwnd = crate::app_icon::native::hwnd(window);
        // Check terminal revisions and connection events while the window is alive.
        cx.spawn(async move |this, cx| {
            let mut delay = Duration::from_millis(16);
            loop {
                cx.background_executor().timer(delay).await;
                let keep_going = this.update(cx, |view, cx| {
                    let mut changed = view.poll_sessions(cx);
                    #[cfg(windows)]
                    if view.window_active && hwnd.is_some_and(|hwnd| !terminal_window_visible(hwnd)) {
                        view.update_terminal_focus(None);
                        view.presented_grids.hide();
                        view.palette_blink.stop();
                        view.ime_preedit = None;
                        view.window_active = false;
                        changed = true;
                    }
                    changed |= view.tick_handle(cx);
                    changed |= view.session_headers.tick();
                    changed |= view.panel_open() && view.activity_panel.due();
                    changed |= view.activity_sidebar.shown && view.prefs.sidebar_visible && view.prefs.tab_style.is_sidebar() && view.activity_sidebar.age_due();
                    changed |= view.tick_tab_drag(cx);
                    changed |= view.tab_attention.due();
                    changed |= view.tab_input.tick(std::time::Instant::now());
                    changed |= view.tick_toolbar(std::time::Instant::now());
                    changed |= view.tips.tick(std::time::Instant::now());
                    changed |= view.tab_preview.tick(std::time::Instant::now());
                    if let ActiveOverlay::TabMenu(m) = &mut view.overlay {
                        changed |= m.tick(std::time::Instant::now());
                    }
                    if view
                        .status_toast
                        .as_ref()
                        .is_some_and(|(_, time)| time.elapsed() >= Duration::from_secs(3))
                    {
                        view.status_toast = None;
                        changed = true;
                    }
                    let now = std::time::Instant::now();
                    changed |= view.blink.tick(now);
                    delay = view.blink.poll_delay(now);
                    changed |= view.check_terminal_dirty(cx);
                    if changed {
                        cx.notify();
                    }
                });
                if keep_going.is_err() {
                    break;
                }
            }
        })
        .detach();
    }

    pub(super) fn observe_terminal_window(window: &mut Window, cx: &mut Context<Self>) {
        // Windows also sends a bounds notification on focus changes, including
        // when the path panel itself becomes active.
        let mut geometry = (window.bounds(), window.scale_factor());
        cx.observe_window_bounds(window, move |this, window, cx| {
            let next = (window.bounds(), window.scale_factor());
            if geometry != next {
                geometry = next;
                // NativeTabStripView aborts its hover on move and resize.
                // Only the Activity panel card follows its moving owner.
                if this.tab_preview.interrupt_strip() {
                    cx.notify();
                }
                #[cfg(windows)]
                if this.tips.has_frame() || this.panel_open() {
                    cx.notify();
                }
                this.pane_drag.reset();
                #[cfg(windows)]
                this.pane_drag.popup.close(cx);
                this.session_headers.reset();
                // The measured tab slots and the preview's physical origin
                // both belong to the window geometry at mouse-down.
                this.tab_input.cancel_middle();
                if this.tab_input.pending() || this.tab_drag.owns_preview() {
                    this.abort_tab_gesture(window, cx);
                }
                if let Some(frame) = restore::Frame::read(window) {
                    this.restore_frame = frame;
                }
                this.dismiss_path_panel(cx);
            }
        })
        .detach();
        // Release the input stream while the workspace still owns its panes.
        cx.on_release(|this, _cx| {
            #[cfg(windows)]
            {
                this.tips.close_popup(_cx);
                this.tab_preview.popup.close(_cx);
                this.pane_drag.popup.close(_cx);
            }
            this.update_terminal_focus(None);
        }).detach();
        cx.observe_window_activation(window, |this, window, cx| {
            if !window.is_window_active() {
                this.presented_grids.hide();
                this.dismiss_activity_panel();
                this.closing_prompt = None;
                if let Some(req) = &this.close_prompt {
                    req.cancel_press();
                    if req.scope != CloseScope::Quit {
                        this.close_prompt = None;
                    }
                }
                for guide in this.guides.values() { guide.buttons.cancel(); }
                this.host_buttons.cancel();
                if let Some(form) = &mut this.workspace_host {
                    form.deactivate();
                }
                this.update_terminal_focus(None);
                this.ime_preedit = None;
                if let Some(request) = &mut this.paste_prompt {
                    request.release();
                }
                this.footer.dismiss();
                this.toolbar.cancel();
                this.chrome_press = None;
                #[cfg(windows)]
                { this.control_capture = None; }
                this.session_headers.reset();
                this.host_sections.hover = None;
                this.activity_sidebar.hot = None;
                this.abort_tab_gesture(window, cx);
                this.palette_transition.cancel_press();
                this.tab_input = Default::default();
                this.complete_session_name(true);
                this.pane_drag.reset();
                #[cfg(windows)]
                this.pane_drag.popup.close(cx);
                this.dismiss_link();
                this.scroller = Default::default();
                this.finish_binding(true);
                this.palette_blink.stop();
                this.palette_query.blur();
                if matches!(this.overlay, ActiveOverlay::AppMenu(..) | ActiveOverlay::TabMenu(_) | ActiveOverlay::PaneMenu(_)) {
                    this.dismiss_app_menu(true);
                } else if matches!(this.overlay, ActiveOverlay::SessionSwitcher { .. }) {
                    this.overlay = ActiveOverlay::None;
                }
                this.menu_motion = Default::default();
                this.menu_find = None;
                this.lights.reset();
                this.sequence = None;
                this.keymap.hint = None;
                this.end_resize(cx);
                this.hovered_tab = None;
                this.tab_preview.clear();
                this.tips.interrupt(None);
                #[cfg(windows)]
                {
                    this.tips.close_popup(cx);
                    this.tab_preview.popup.close(cx);
                }
            } else if workspace_active(window) {
                if this.text_query().is_some() {
                    this.input_line().restart_blink();
                }
                if !this.search.server_only { this.check_remote_hosts(true); }
                if let Some(session) = this.active_session() {
                    if let Some(tab) = session.active_tab() {
                        for id in tab.pane_ids() {
                            if let Some(pane) = session.panes.get(&id) {
                                pane.claim_server_grid();
                            }
                        }
                    }
                }
            }
            cx.notify();
        })
        .detach();
    }
}

impl Render for FugueWorkspace {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        self.imports.animate_alert(false, window, self.prefs.motion);
        self.reconcile_copy_shine();
        let layout = HeaderLayout::new(&self.prefs, self.activity_sidebar.mode());
        if let Some(old) = self.header_layout.replace(layout).filter(|old| *old != layout) {
            #[cfg(windows)]
            self.pane_drag.captions.invalidate();
            self.tab_input.cancel_middle();
            if self.tab_input.pending() || self.tab_drag.owns_preview() {
                self.abort_tab_gesture(window, cx);
            }
            self.toolbar.cancel();
            self.chrome_press = None;
            self.pane_drag.reset();
            self.session_headers.reset();
            // A hidden sidebar cannot keep routing keystrokes to a session
            // name or filter. A shared preference may have hidden it here.
            if old.sidebar.is_some() && layout.sidebar.is_none()
                && (self.filter_focused || matches!(self.overlay, ActiveOverlay::InlineSession { .. }))
            {
                self.complete_session_name(true);
                self.filter_focused = false;
                self.focus_navigation_target(window);
            }
            // Changes in available width do not reset scrolling or tab animations.
            if old.style != layout.style {
                self.tab_strip = Default::default();
                self.sidebar_strips.clear();
            }
        }
        if self.prefs.tab_style.is_sidebar() || !matches!(self.overlay, ActiveOverlay::None) {
            self.dismiss_activity_panel();
        }
        self.reconcile_session_press();
        self.reconcile_tab_middle();
        if self.lost_tab_source() {
            self.abort_tab_gesture(window, cx);
        }
        // A sheet can arrive between drag events. Retire the chip, drop
        // preview and pending tab switch before drawing its first frame.
        if !self.accepts_pane_header() {
            self.pane_drag.reset();
        } else if self.tips.button_held() {
            // PaneHeaderView only shows the move affordance with no buttons
            // held. Keep tracking action hover for drag-out and re-entry.
            self.pane_drag.handle = None;
        }
        self.tab_attention.begin();
        self.tab_drag.remember_window(window);
        self.tab_drag.layout_started(window, self.prefs.motion);
        self.window_active = workspace_active(window);
        if self.window_active {
            self.presented_grids.begin_frame();
        } else {
            self.presented_grids.hide();
        }
        // Windows may exit the sizing loop without another bounds event.
        if !self.prefs.smooth_terminal_resizing && self.window_active && native_resize() {
            window.request_animation_frame();
        }
        for pane in self.sessions.iter().flat_map(|s| s.panes.values()) {
            pane.prefer_generated(self.prefs.prefer_generated_titles);
        }
        self.sync_window_title(window);
        if self.menu_windows.is_empty() && matches!(self.overlay, ActiveOverlay::AppMenu(..)) {
            self.collect_menu_windows(cx);
        }
        self.validate_history();
        self.find_bars
            .retain(|id, _| self.sessions.iter().any(|s| s.panes.contains_key(id)));
        if matches!(self.overlay, ActiveOverlay::Find{pane,..} if self.pane_behind_alert().is_none_or(|p|p.id!=pane))
        {
            self.blur_find();
        }
        if !self.window_active {
            // The close popover is transient. The app-wide quit alert is modal.
            self.closing_paste = None;
            if self.close_prompt.as_ref().is_some_and(|r| r.scope != CloseScope::Quit) {
                self.close_prompt = None;
            }
            self.gesture = Default::default();
            self.tab_input = Default::default();
        }
        for tab in self
            .sessions
            .iter_mut()
            .flat_map(|session| &mut session.tabs)
        {
            tab.autobalance = self.prefs.behavior.autobalance;
        }
        let activity_anchor = self.toolbar.activity_bounds();
        let tab_preview = self.render_tab_preview(window, cx);
        #[cfg(windows)]
        if tab_preview.is_none() {
            self.tab_preview.popup.close(cx);
        }
        self.tab_preview.rows.clear();
        self.close_anchors.clear();
        #[cfg(windows)]
        self.begin_caption_frame();
        self.close_controls.clear();
        self.toolbar.begin(window.mouse_position());
        self.pane_drag.cards.clear();
        #[cfg(windows)]
        self.native_drop.clear();
        hotkey::remember(window, cx);
        self.app_icon.sync(self.prefs.app_icon, window, cx);
        desktop::sync_window(self, window, cx);
        let workspace_minimum = self.workspace_minimum(window.scale_factor(), self.prefs.sidebar_visible);
        #[cfg(windows)]
        self.size_limit.sync(workspace_minimum, window, cx);
        interface_ui::set_material(window, &mut self.interface.glass, self.prefs.glass);
        // GPUI accepts input handlers only during paint, after layout is known.
        let entity = cx.entity();
        let focus = self.focus_handle.clone();
        let ime = gpui::canvas(
            |_, _, _| (),
            move |bounds, _, window, cx| {
                window.handle_input(&focus, ElementInputHandler::new(bounds, entity), cx);
            },
        )
        .absolute()
        .inset_0();

        self.validate_sidebar_resize(cx);
        self.validate_divider(window, cx);
        self.validate_layer(window, cx);
        if let ActiveOverlay::EditHost(id) = self.overlay {
            if self.workspace_host.is_none() {
                self.edit_workspace_host(id, cx);
                self.ime_preedit = None;
                self.sequence = None;
                self.toolbar.cancel();
                self.chrome_press = None;
                self.tab_input.cancel_press();
                self.palette_query.blur();
                self.retain_local_drag(None);
                self.lights.reset();
                self.focus_handle.focus(window);
            }
        }
        // A quit prompt can temporarily supersede the overlay. The sheet
        // still owns its dismissal clock and input until the last frame.
        if let Some(form) = &mut self.workspace_host {
            form.animate_host_editor(window, self.prefs.motion);
            if !form.has_sheet() {
                self.workspace_host = None;
            }
        }
        if self.workspace_host.is_none() && matches!(self.overlay, ActiveOverlay::EditHost(_)) {
            self.overlay = ActiveOverlay::None;
            self.focus_navigation_target(window);
        }
        if let ActiveOverlay::Settings(page) = self.overlay {
            self.overlay = ActiveOverlay::None;
            // Reactivate a modal window without replacing its draft or route.
            let page = if self.settings_sheet_visible() { None } else { page };
            if let Some(destination) = page {
                // An external page request ends the current search. Reactivating
                // Settings without a destination keeps the field and route intact.
                if !self.search.query.is_empty() {
                    self.clear_search();
                }
                self.open_settings_page(destination);
                if destination == SettingsTab::Terminal && self.sessions.is_empty() {
                    self.search.target.set(Some("shell"));
                }
            }
            let owner = cx.entity();
            window.defer(cx, move |_, cx| {
                if let Some(handle) = owner.read(cx).settings_window {
                    if handle
                        .update(cx, |_, window, cx| {
                            window.activate_window();
                            cx.notify();
                        })
                        .is_ok()
                    {
                        return;
                    }
                }
                owner.update(cx, |this, _| {
                    if this.search.target.get().is_none() {
                        this.focus_search(false);
                    }
                });
                let result = cx.open_window(
                    server_window::options("Fugue Settings", cx),
                    |window, cx| cx.new(|cx| SettingsWindow::new(&owner, window, cx)),
                );
                match result {
                    Ok(handle) => owner.update(cx, |this, _| this.settings_window = Some(handle)),
                    Err(error) => tracing::error!("Could not open settings: {error}"),
                }
            });
        }
        let theme = self.theme();
        if !self.prefs.sidebar_visible || !self.prefs.tab_style.is_sidebar()
            || !matches!(self.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. })
            || self.settings_sheet_visible() || self.path_panel.is_some()
            || self.paste_prompt.is_some() || self.close_prompt.is_some() {
            self.filter_focused = false;
            self.footer.dismiss();
        }
        self.dismiss_stale_pane_menu();
        self.dismiss_stale_header_close();
        #[cfg(windows)]
        self.pane_drag.captions.route_press(
            self.filter_focused || self.footer.popup.is_some() || self.panel_open()
                || self.close_prompt.is_some()
                || !matches!(self.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. }),
        );
        self.sync_terminal_target(window, cx);
        let viewport = self.focused_pane()
            .and_then(|pane| self.pane_metrics.get(&pane.id))
            .and_then(|metrics| metrics.lock().ok().map(|m| *m));
        if self.terminal_focus.sync_view_blink(
            &mut self.blink,
            if self.ime_preedit.is_none() { self.prefs.blink_ms } else { 0 },
            std::time::Instant::now(),
            viewport,
        ) {
            window.request_animation_frame();
        }
        if self.window_active && matches!(self.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. }) {
            self.mark_visible_activity();
        }
        let above = self.prefs.tab_style == TabStyle::Above;
        let compact = self.prefs.pane_style == PaneStyle::Compact;
        let sidebar_on_left = self.prefs.tab_style == TabStyle::Left;
        let target = if !above && self.prefs.sidebar_visible {
            1.
        } else {
            0.
        };
        let mut sidebar_alpha = 1.;
        self.sidebar_fraction = target;
        if let Some((start, from)) = self.sidebar_motion {
            let elapsed = start.elapsed().as_secs_f32();
            #[cfg(all(windows, feature="visual-tests"))]
            let elapsed = self.footer.elapsed.unwrap_or(elapsed);
            let motion = if above || crate::config::reduce_motion() {
                Motion::Off
            } else {
                self.prefs.motion
            };
            if let Some(fraction) = sidebar_resize::moving_fraction(motion, from, target, elapsed) {
                if !self.prefs.sidebar_visible {
                    sidebar_alpha = 1. - sidebar_activity::curve(elapsed / 0.15, 0., 0., 0.58, 1.);
                }
                self.sidebar_fraction = fraction;
                window.request_animation_frame();
            } else {
                self.sidebar_motion = None;
            }
        }
        let canvas = self.floating_canvas(window);
        self.pane_drag.canvas = Some(canvas);
        self.pane_drag.space = Some(pane_actions::Space::tiled(
            canvas,
            self.prefs.pane_style.gap_px(),
            window.scale_factor(),
            &self.prefs,
        ));
        let sidebar_width = self.prefs.sidebar_width * self.sidebar_fraction.max(0.);
        let show_sidebar = sidebar_width > 0.5;
        let pad = self.prefs.pane_style.gap_px();
        let (light_x, light_y) = crate::chrome::light_origin(above, compact);
        let sidebar = |this: &mut Self, window: &Window, cx: &mut Context<Self>| {
            div()
                .w(px(sidebar_width))
                .h_full()
                .flex_shrink_0()
                .overflow_hidden()
                .flex()
                .when(!sidebar_on_left, |d| d.justify_end())
                .relative()
                .opacity(sidebar_alpha)
                .child(this.render_sidebar(window, sidebar_alpha, cx))
                .when(!this.prefs.sidebar_visible, |d| d.child(div().absolute().inset_0().occlude()))
        };

        if let Some(lift) = self.float_motion {
            if self.prefs.motion == Motion::Off
                || crate::config::reduce_motion()
                || (self.held_floating_motion().is_none()
                    && self.pane_motion.now().saturating_duration_since(lift.start).as_secs_f32() >= 0.6)
            {
                self.float_motion = None;
            } else {
                window.request_animation_frame();
            }
        }
        let canvas_tab = self.active_session().and_then(|s| s.active_tab()).map(|tab| tab.id);
        self.pane_border
            .begin(&self.prefs, &theme, self.window_active, canvas_tab);
        self.validate_restore_press();
        // Render active tab's split layout
        self.guides.retain(|id, _| self.sessions.iter().any(|s| s.tabs.iter().any(|tab| tab.id == *id)));
        let active_guide = self.guide_tab();
        for (id, guide) in &self.guides {
            if Some(*id) != active_guide || !matches!(self.overlay, ActiveOverlay::None) {
                guide.buttons.cancel();
            }
            if Some(*id) != active_guide || guide.page != onboarding::Page::Appearance
                || !self.window_active || self.destination_blocked() || !matches!(self.overlay, ActiveOverlay::None)
            {
                guide.themes.borrow_mut().cancel_scroll();
            }
        }
        self.track_guide_permissions(cx);
        self.track_guide_skill(cx);
        if self.guide_tab().is_some() || self.active_session().and_then(|s| s.active_tab()).is_none() {
            self.pane_motion.begin(None, &[], Motion::Off, self.prefs.glass);
        }
        let canvas_body = if let Some(id) = self.guide_tab() {
            self.render_onboarding(id, !above && !(show_sidebar && sidebar_on_left), window, cx)
        } else if let Some(sess) = self.active_session() {
            if let Some(tab) = sess.active_tab() {
                let focused = tab.zoomed_pane.unwrap_or(tab.focused_pane);
                let zoomed = tab.zoomed_pane;
                let floating_zoom = zoomed.is_some_and(|id| tab.layer_index(id).is_some());
                let layout = tab.layout.clone();
                let tiled_mode = if floating_zoom {
                    pane_motion::Mode::Sibling
                } else if zoomed.is_some() {
                    pane_motion::Mode::Zoomed
                } else {
                    pane_motion::Mode::Normal
                };
                let layers = tab.floating.clone();
                let panes = sess.panes.clone();
                self.pane_motion.begin(Some(tab.id), &layers, self.prefs.motion, self.prefs.glass);
                let base = self.present_panes(
                    None,
                    tiled_mode,
                    &layout,
                    pane_actions::Space::tiled(
                        self.floating_canvas(window),
                        self.prefs.pane_style.gap_px(),
                        window.scale_factor(),
                        &self.prefs,
                    ),
                    focused,
                    &panes,
                    !above && !(show_sidebar && sidebar_on_left),
                    window,
                    cx,
                );
                self.render_layers(base, &layers, focused, zoomed, &panes, window, cx)
            } else {
                div().size_full().into_any_element()
            }
        } else {
            div().size_full().into_any_element()
        };

        // Header text must not set the intrinsic minimum of the whole split
        // canvas. In particular two long working directories can exceed the
        // window width even when both pane titles fit independently.
        let workspace_pane_area = div()
            // Compact pane edges extend one point past each side of the canvas.
            .when(compact && show_sidebar, |d| d.mx(px(-1.)))
            .flex_1()
            .min_w_0()
            .h_full()
            .when(!self.prefs.glass, |d| d.bg(theme.window_surface))
            .flex()
            .flex_col()
            .when(above, |d| d.child(self.render_top_strip(window, cx)))
            .when(!above, |d| {
                d.child(
                    div()
                        .h(px(pad))
                        .flex_shrink_0()
                        .w_full()
                        .map(crate::chrome::draggable),
                )
            })
            .child(
                div()
                    .flex_1()
                    .size_full()
                    .pl(px(if sidebar_on_left && show_sidebar {
                        0.
                    } else {
                        pad
                    }))
                    .pr(px(if !sidebar_on_left && show_sidebar {
                        0.
                    } else {
                        pad
                    }))
                    .pb(px(pad))
                    .overflow_hidden()
                    .child(canvas_body),
            );

        let cursor_layer = self.cursor_effect().and_then(|effect| {
            let session = self.active_session()?;
            let tab = session.active_tab()?;
            Some(self.cursor_overlay.layer(effect, session.id, tab.id, tab.zoomed_pane,
                |id| session.panes.contains_key(&id)))
        });
        if cursor_layer.is_none() {
            self.cursor_overlay.reset();
        }
        let main_row = div()
            .size_full()
            .flex()
            .flex_row()
            .when(show_sidebar && sidebar_on_left, |d| {
                d.child(sidebar(self, window, cx))
            })
            .child(workspace_pane_area)
            .when(show_sidebar && !sidebar_on_left, |d| {
                d.child(sidebar(self, window, cx))
            });

        let next_caret = if self.window_active && !self.imports.alert(false) && self.text_query().is_some()
            && (!self.panel_open() || self.activity_filter_active())
        {
            self.input_line().caret_phase().1
        } else {
            None
        };
        self.palette_blink.schedule(next_caret, cx);
        self.update_choices(cx);
        if self.palette_mouse.is_none()
            || !matches!(
                self.overlay,
                ActiveOverlay::CommandPalette { .. }
                    | ActiveOverlay::SessionSwitcher { .. }
                    | ActiveOverlay::Hosts(_)
                    | ActiveOverlay::Value { .. }
                    | ActiveOverlay::Choices(_) | ActiveOverlay::Shortcuts | ActiveOverlay::Relay(_)
            )
        {
            self.palette_mouse = Some(window.mouse_position());
        }
        if !matches!(
            self.overlay,
            ActiveOverlay::None
                | ActiveOverlay::CommandPalette { .. }
                | ActiveOverlay::SessionSwitcher { .. }
                | ActiveOverlay::Hosts(_)
                | ActiveOverlay::Value { .. }
                | ActiveOverlay::Choices(_) | ActiveOverlay::Shortcuts | ActiveOverlay::Relay(_)
        ) {
            self.palette_transition = Default::default();
        }
        let overlay_el: Option<gpui::AnyElement> = match &self.overlay {
            ActiveOverlay::PaneMenu(_) | ActiveOverlay::TabMenu(_) | ActiveOverlay::Find { .. } => None,
            ActiveOverlay::Relay(_) | ActiveOverlay::Shortcuts | ActiveOverlay::Choices(_)
            | ActiveOverlay::Value { .. }
            | ActiveOverlay::None
            | ActiveOverlay::CommandPalette { .. }
            | ActiveOverlay::SessionSwitcher { .. }
            | ActiveOverlay::Hosts(_) => self.palette_frame(window, cx),
            ActiveOverlay::AppMenu(cat, row) => Some(
                self.render_app_menu_overlay(*cat, *row, window, cx)
                    .into_any_element(),
            ),
            ActiveOverlay::Settings(_) | ActiveOverlay::EditHost(_) | ActiveOverlay::InlineSession { .. } => None,
        };

        let overlay_el = self.context_menu_frame(window, cx).or(overlay_el);
        let dim = self.palette_transition.backdrop();
        if dim == 0. {
            self.palette_material.clear(window);
        }
        let mut reveal = 1.;
        if let Some(time) = self.content_reveal_started {
            let elapsed = time.elapsed().as_secs_f32();
            if elapsed < tearoff::REVEAL_DURATION && self.prefs.motion != Motion::Off && !crate::config::reduce_motion() {
                reveal = tearoff::reveal_progress(elapsed);
                window.request_animation_frame();
            } else {
                self.content_reveal_started = None;
            }
        }
        // A control that occludes the workspace (for example the session
        // switcher button) still belongs to this window's input stream.
        let capture_press = cx.listener(|v, e: &MouseDownEvent, w, cx| {
            if e.button == MouseButton::Left {
                if v.tab_drag.pressed() {
                    v.abort_tab_gesture(w, cx);
                }
                v.chrome_press = None;
                #[cfg(windows)]
                { v.control_capture = None; }
                if v.toolbar.interrupt_press() {
                    cx.notify();
                }
                if v.pane_drag.action.take().is_some() {
                    cx.notify();
                }
            }
            let dismissed = v.tips.interrupt(Some(e.button));
            let cancelled = v.tab_preview.workspace_press(e.button, e.position);
            if v.tab_input.mouse(e.button) || dismissed || cancelled || v.pane_drag.handle.is_some() {
                cx.notify();
            }
        });
        // An active pane drag must keep tracking when the pointer crosses
        // the occluding tab strip or a moving pane. Install this even before
        // mouse-down so a fast first move cannot escape the original handle.
        let track_handle = cx.listener(|v, e: &MouseMoveEvent, w, cx| {
            // Track through occluding controls as well as the strip itself.
            if v.toolbar.motion(e.position) {
                cx.notify();
            }
            if v.tab_input.capture_lost() {
                v.abort_tab_gesture(w, cx);
            }
            // GPUI's on_drag fires after only two points. Keep the pending
            // down until TabReorderController's full threshold is crossed.
            if e.pressed_button == Some(MouseButton::Left)
                && v.tab_input.hold_move(e.position - v.tab_press.get())
            {
                cx.stop_propagation();
                return;
            }
            if e.pressed_button.is_none() && v.tips.end_lost_press() {
                cx.notify();
            }
            // Selection can cross the clear button, sidebar rows or an open
            // Find bar. Keep the original text field in charge of the drag.
            if let Some((line, text)) = v.dragging_workspace_field() {
                if line.drag(text, e) {
                    cx.notify();
                }
                if e.pressed_button == Some(MouseButton::Left) {
                    cx.stop_propagation();
                    return;
                }
            }
            // Track the lifted group across occluding rows and outside the
            // sidebar. A button press still bubbles for hover and re-entry.
            if v.session_headers.pointer_move(e) {
                cx.notify();
                if v.session_headers.moving() {
                    cx.stop_propagation();
                    return;
                }
            }
            if v.handle_motion(e, w, cx) {
                cx.stop_propagation();
            }
        });
        // Rows consume their own releases first. Finish any remaining press
        // even over a separator, outside the window, or before the first
        // menu frame has installed its hitboxes.
        let finish_menu_press = cx.listener(|v, e: &MouseUpEvent, _, _| {
            let press = match &mut v.overlay {
                ActiveOverlay::PaneMenu(menu) => &mut menu.press,
                ActiveOverlay::TabMenu(menu) => &mut menu.press,
                _ => return,
            };
            press.finish(e.button);
        });
        let finish_handle = cx.listener(|v, e: &MouseUpEvent, w, cx| {
            #[cfg(windows)]
            v.finish_control_capture(cx);
            if v.tab_input.capture_lost() {
                v.abort_tab_gesture(w, cx);
            }
            if v.tab_input.pending() {
                // Reconcile the row under the released pointer, even when
                // the click selected the already-active tab.
                cx.notify();
            }
            v.tab_input.release();
            if let Some((line, text)) = v.dragging_workspace_field() {
                // The release may be the only event at this endpoint.
                if line.drag_to(text, e.position) {
                    cx.notify();
                }
                line.release();
                cx.stop_propagation();
                return;
            }
            if v.pane_drag.pressed() {
                v.release_handle(e.position, w, cx);
                cx.stop_propagation();
            }
        });
        div()
            .id("fugue-root")
            .opacity(reveal)
            .on_drag_move(cx.listener(|v, e:&gpui::DragMoveEvent<TabDrag>,_,cx| {
                v.update_tab_drag(e.event.position,cx);
            }))
            .on_drop(
                cx.listener(|this, _: &TabDrag, window, cx| this.drop_tab(window, cx)),
            )
            .size_full()
            .relative()
            .bg(theme.window_surface)
            .text_color(theme.foreground)
            .track_focus(&self.focus_handle)
            .child(gpui::canvas(
                |_, _, _| (),
                move |_, _, w, _| {
                    w.on_mouse_event(move |e: &MouseDownEvent, phase, w, cx| {
                        if phase.capture() {
                            capture_press(e, w, cx);
                        }
                    });
                    w.on_mouse_event(move |e: &MouseMoveEvent, phase, w, cx| {
                        if phase.capture() {
                            track_handle(e, w, cx);
                        }
                    });
                    w.on_mouse_event(move |e: &MouseUpEvent, phase, w, cx| {
                        if phase.capture() && e.button == MouseButton::Left {
                            finish_handle(e, w, cx);
                        } else if phase.bubble() {
                            finish_menu_press(e, w, cx);
                        }
                    });
                },
            ).absolute().inset_0())
            .capture_key_down(cx.listener(|v, e: &KeyDownEvent, _, cx| {
                let dismissed = v.tips.interrupt(None) | v.tab_preview.interrupt_strip();
                let canceled = v.cancel_switcher_press() | v.palette_transition.cancel_press();
                if v.tab_input.key(&e.keystroke) || dismissed || canceled {cx.notify();}
            }))
            .on_modifiers_changed(cx.listener(|this, ev: &gpui::ModifiersChangedEvent, w, cx| {
                this.lights.tiles.modifiers(ev.modifiers.alt, w, cx);
                if this.tab_input.modifiers(ev.modifiers, std::time::Instant::now())
                    || this.terminal_motion_allowed()
                    || this.lights.hovered()
                    || matches!(this.overlay, ActiveOverlay::AppMenu(AppMenuCategory::File, _))
                {
                    cx.notify();
                }
            }))
            .on_key_up(cx.listener(Self::terminal_key_up))
            .on_key_down(cx.listener(|this, ev: &KeyDownEvent, window, cx| {
                #[cfg(windows)]
                crate::terminal::ime::finish_if_ended(this, window, cx);
                // The pointer can return to green while the IME still owns navigation.
                if this.blocks_window_controls(window.is_fullscreen()) {
                    this.lights.reset();
                } else if this.lights.tiles.showing() && this.marked_text_range(window, cx).is_some() {
                    this.lights.interrupt_for_input(window);
                } else if this.lights.key(ev, window, cx) {
                    return;
                }
                // A keystroke handled here must not be inserted a second time by the IME.
                let terminal = !this.filter_focused && matches!(this.overlay, ActiveOverlay::None);
                this.handle_key_down(ev, window, cx);
                if terminal {
                    return;
                }
                if ev.keystroke.key_char.is_some()
                    || matches!(
                        ev.keystroke.key.as_str(),
                        "tab" | "enter" | "escape" | "backspace" | "up" | "down"
                    )
                {
                    cx.stop_propagation();
                }
            }))
            .on_mouse_move(cx.listener(Self::workspace_pointer_move))
            .on_mouse_up(
                MouseButton::Left,
                cx.listener(|this, ev: &MouseUpEvent, w, cx| {
                    if this.workspace_host.is_some() { return; }
                    if this.pane_drag.action.take().is_some() {
                        cx.notify();
                    }
                    if this.chrome_press.take().is_some_and(ChromeControl::shows_press) {
                        cx.notify();
                    }
                    this.footer.line.release();
                    this.release_session(ev.position, w, cx);
                    this.release_toolbar(ev.position, w, cx);
                    this.end_selection(ev, cx);
                    this.finish_history_drag(ev.position, cx);
                    this.finish_resize(ev, w, cx);
                }),
            )
            .on_mouse_up_out(
                MouseButton::Left,
                cx.listener(|this, ev: &MouseUpEvent, w, cx| {
                    if this.workspace_host.is_some() { return; }
                    // GPUI also invokes mouse_up_out during capture when
                    // an occluding child is the actual target. Allow its
                    // bubble handler to finish the press before cancelling.
                    if this.chrome_press.is_some() || this.pane_drag.action.is_some() {
                        let owner = cx.weak_entity();
                        cx.defer(move |cx| {
                            let _ = owner.update(cx, |v, cx| {
                                if v.pane_drag.action.take().is_some() {
                                    cx.notify();
                                }
                                if v.chrome_press.take().is_some_and(ChromeControl::shows_press) {
                                    cx.notify();
                                }
                            });
                        });
                    }
                    // This listener can run before the child canvas checks
                    // capture loss. Don't deliver a stale drop to another HWND.
                    if this.tab_input.capture_lost() {
                        this.abort_tab_gesture(w, cx);
                        this.tab_input.release();
                        return;
                    }
                    // A captured pointer can be released over a different HWND.
                    if this.tab_drag.pressed() && cx.has_active_drag() {
                        this.update_tab_drag(ev.position,cx);
                        this.commit_tab_drag(w,cx);
                        return;
                    }
                    this.footer.line.release();
                    this.release_session(ev.position, w, cx);
                    this.release_toolbar(ev.position, w, cx);
                    this.end_selection(ev, cx);
                    this.finish_history_drag(ev.position, cx);
                    this.finish_resize(ev, w, cx);
                }),
            )
            .on_mouse_up(
                MouseButton::Middle,
                cx.listener(|v, e: &MouseUpEvent, w, cx| v.tab_middle_up(e,w,cx)),
            )
            .on_mouse_up_out(
                MouseButton::Middle,
                cx.listener(|v, e: &MouseUpEvent, w, cx| v.tab_middle_up(e,w,cx)),
            )
            .on_mouse_up(
                MouseButton::Right,
                cx.listener(Self::aux_up),
            )
            .on_mouse_up_out(
                MouseButton::Right,
                cx.listener(Self::aux_up),
            )
            .child(ime)
            .child(main_row)
            .children(cursor_layer)
            .when_some(sidebar_resize::handle(self.prefs.sidebar_width, sidebar_width)
                .filter(|_| show_sidebar && self.prefs.sidebar_visible), |d, (edge, width)| {
                d.child(
                    div()
                        .absolute()
                        .top_0()
                        .h_full()
                        .w(px(width))
                        .when(sidebar_on_left, |d| d.left(px(edge)))
                        .when(!sidebar_on_left, |d| d.right(px(edge)))
                        .cursor(gpui::CursorStyle::ResizeColumn)
                        .on_mouse_down(
                            MouseButton::Left,
                            cx.listener(|this, _: &MouseDownEvent, _, cx| {
                                cx.stop_propagation();
                                this.begin_sidebar_resize(cx);
                            }),
                        ),
                )
            })
            // WorkspaceView dims the workspace, leaving window controls
            // above the dimmer and the actual panel above both.
            .when(dim > 0., |d| d.child(div().absolute().inset_0().bg(hsla(0., 0., 0., dim))))
            .when(!above, |d| d.child(self.sidebar_toggle(sidebar_on_left, compact, cx)))
            .children(self.lights.mount(
                window,
                (light_x, light_y),
                if self.blocks_window_controls(window.is_fullscreen()) {
                    crate::chrome::WindowControls::StandardSheetParent
                } else {
                    crate::chrome::WindowControls::Standard
                },
                self.prefs.motion,
                &theme,
                cx.listener(|this, _, window, cx| {
                    this.execute_command(AppCommand::CloseWindow, window, cx);
                }),
            ))
            .children(self.tab_drag.overlay(window))
            .children(self.retiring_tab.as_ref().map(tearoff::Retiring::overlay))
            .children(self.render_activity(activity_anchor, window, cx))
            .when_some(self.resize_cursor(), |d, cursor| {
                d.child(div().absolute().inset_0().occlude().cursor(cursor)
                    .on_mouse_move(cx.listener(Self::workspace_pointer_move))
                    .on_mouse_up(MouseButton::Left, cx.listener(|v, e: &MouseUpEvent, w, cx| {
                        v.finish_resize(e, w, cx);
                        cx.stop_propagation();
                    })))
            })
            .children(tab_preview)
            .children(self.footer_popover(window, cx))
            .children(self.drag_overlay(window, cx))
            .children(self.sequence_hint(window, cx))
            .children(self.workspace_notice(window, cx))
            .children(overlay_el)
            .children(self.lights.tiles.popup(
                window,
                (light_x, light_y),
                workspace_minimum,
                self.prefs.language,
                self.prefs.motion,
                theme,
            ))
            .children(self.workspace_host_sheet(cx))
            .children(self.render_paste_prompt(window, cx))
            .children(self.render_close_prompt(window, cx))
            .children(self.import_alert(false,cx))
            .child(self.tips.layer(window, theme, self.tip_scope(), cx))
    }
}
