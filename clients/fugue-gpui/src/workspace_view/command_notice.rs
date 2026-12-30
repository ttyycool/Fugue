//! A failed launch is a property of one terminal. Place it after link
//! approvals but before update and session recovery notices, as on macOS.
use super::*;
use crate::model::TabModel;
use fugue_protocol::AgentCommandRun;

#[derive(Default)]
pub(super) struct Notice {
    pane: Option<Uuid>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(super) retry: std::rc::Rc<std::cell::Cell<Option<gpui::Point<gpui::Pixels>>>>,
    outgoing: Option<Arc<AgentCommandRun>>,
    pub(super) transition: update_notice::Transition,
}

fn explanation(run: &AgentCommandRun, lang: Language) -> (String, String) {
    let tr = |s: &'static str| lang.text(s);
    let title = tr(if run.resume_id.is_some() {
        "Could not reopen the %@ session"
    } else {
        "%@ did not start"
    })
    .replacen("%@", &run.name, 1);
    let parts = run.details.as_ref();
    let pair = |template: &'static str| {
        let mut fields = tr(template).split("%@");
        let registered = parts
            .and_then(|d| d.registered.as_deref())
            .unwrap_or_default();
        let found = parts.and_then(|d| d.found.as_deref()).unwrap_or_default();
        [
            fields.next().unwrap_or_default(),
            registered,
            fields.next().unwrap_or_default(),
            found,
            fields.next().unwrap_or_default(),
        ]
        .concat()
    };
    let (reason,advice)=match run.code.as_deref(){
        Some("agent_command_not_registered")=>(tr("The command is no longer registered.").to_owned(),"Register it again in Settings."),
        Some("agent_command_missing")=>(tr("Command not found: %@.").replacen("%@",parts.and_then(|d|d.word.as_deref()).unwrap_or(&run.name),1),"It may have been renamed or deleted. Enter its present name in Settings, then try again."),
        Some("agent_command_other_agent")=>(pair("It is registered for %@, but starts %@."),"Check the command in Settings, then try again."),
        Some("agent_command_config_dir")=>(pair("The config folder is not the registered one: %@ is registered, this launch would use %@."),"Check whether the command was changed, or update the config folder in Settings, then try again."),
        Some("agent_command_config_dir_unreadable")=>(tr("Its config folder could not be read, so it was not started.").to_owned(),"Check the command in Settings. Without a config folder there, it starts unchecked."),
        _=>(tr("The command ended before its agent had started.").to_owned(),"Run the command in a terminal to see why, then try again."),
    };
    let mut lines = vec![reason.as_str()];
    if run.resume_id.is_some() {
        lines.push(tr("The conversation is still there."));
    }
    lines.push(tr(advice));
    (title, lines.join(if lang.is_chinese() { "" } else { " " }))
}

// GPUI measures an unconstrained flex label as one line even if its
// max-width later forces wrapping. Reserve the actual shaped line heights.
fn text_height(w: &Window, text: &str, size: f32, line: f32, width: f32, medium: bool) -> f32 {
    let mut run = w.text_style().to_run(text.len());
    if medium {
        run.font.weight = FontWeight::MEDIUM;
    }
    let rows = w
        .text_system()
        .shape_text(
            text.to_owned().into(),
            px(size),
            &[run],
            Some(px(width - 1.)),
            None,
        )
        .map(|lines| {
            lines
                .iter()
                .map(|l| 1 + l.wrap_boundaries.len())
                .sum::<usize>()
        })
        .unwrap_or(1);
    line * rows.max(1) as f32
}

fn triangle(dark: bool) -> impl IntoElement {
    let ink = rgb(if dark { 0xff453a } else { 0xc6242c });
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let pt = |x, y| b.origin + gpui::point(px(x), px(y));
            let mut path = gpui::PathBuilder::stroke(px(1.45));
            path.move_to(pt(8., 2.));
            path.curve_to(pt(10., 2.), pt(9., 0.35));
            path.line_to(pt(17., 14.5));
            path.curve_to(pt(16., 16.3), pt(18., 16.2));
            path.line_to(pt(2., 16.3));
            path.curve_to(pt(1., 14.5), pt(0., 16.2));
            path.close();
            if let Ok(path) = path.build() {
                w.paint_path(path, ink);
            }
            for (y, height) in [(5.8, 5.), (12.2, 1.7)] {
                w.paint_quad(gpui::fill(
                    gpui::Bounds::new(pt(8.14, y), gpui::size(px(1.72), px(height))),
                    ink,
                ));
            }
        },
    )
    .size(px(18.))
    .flex_shrink_0()
}

impl FugueWorkspace {
    pub(super) fn tab_caption(
        &self,
        session: &SessionModel,
        tab: &TabModel,
        activity: bool,
        show_path: bool,
    ) -> (String, String) {
        let pane = session.panes.get(&tab.focused_pane);
        if let Some(words) = pane
            .and_then(|p| p.command_caption(tab.label.as_deref(), activity, self.prefs.language))
        {
            return words;
        }
        let path = pane
            .filter(|_| !activity && show_path)
            .map(|p| p.title_directory())
            .unwrap_or_default();
        (tab.display_title(&session.panes), path)
    }
    pub(super) fn dismiss_command_notice(&self) -> bool {
        let Some(pane) = self.focused_pane() else {
            return false;
        };
        pane.failed_command()
            .is_some_and(|(run, _)| pane.dismiss_command(&run))
    }
    fn current_failure(
        &self,
        id: Uuid,
        expected: &Arc<AgentCommandRun>,
    ) -> Option<Arc<TerminalPane>> {
        self.focused_pane().filter(|p| {
            p.id == id
                && p.failed_command()
                    .is_some_and(|(r, _)| Arc::ptr_eq(&r, expected))
        })
    }
    pub(super) fn render_command_notice(
        &mut self,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let pane = self.focused_pane();
        let state = &mut self.command_notice;
        if state.pane != pane.as_ref().map(|p| p.id) {
            *state = Notice {
                pane: pane.as_ref().map(|p| p.id),
                ..Default::default()
            };
        }
        let pane = pane?;
        let id = pane.id;
        let current = pane.failed_command();
        if let Some((run, _)) = &current {
            state.outgoing = Some(run.clone());
        }
        let run = state.outgoing.clone()?;
        let showing = current.is_some();
        let progress = state.transition.frame(showing, self.prefs.motion, w);
        if !showing && progress <= 0. {
            state.outgoing = None;
            return None;
        }
        let pending = current.is_some_and(|(_, pending)| pending);
        let local = self
            .active_session()
            .is_some_and(|s| s.remote_host_id.is_none());
        let (title, message) = explanation(&run, self.prefs.language);
        let t = self.theme();
        let button = |key: &'static str, label: &'static str, primary: bool| {
            div()
                .id(key)
                .rounded_full()
                .flex_shrink_0()
                .text_size(px(12.))
                .line_height(px(15.))
                .px(px(9.))
                .py(px(4.))
                .when(primary, |s| {
                    s.font_weight(FontWeight::MEDIUM)
                        .bg(t.accent_alpha(0.18))
                        .hover(move |s| s.bg(t.accent_alpha(0.26)))
                })
                .when(!primary, |s| {
                    s.bg(t.fg_alpha(0.055)).hover(move |s| s.bg(t.hover_fill()))
                })
                .child(label)
        };
        let button_width = |label: &'static str, medium: bool| {
            let mut run = w.text_style().to_run(label.len());
            if medium {
                run.font.weight = FontWeight::MEDIUM;
            }
            f32::from(
                w.text_system()
                    .shape_line(label.into(), px(12.), &[run], None)
                    .width,
            )
            .ceil()
                + 18.
        };
        // Padding, border, warning, close control and three 12 pt gaps.
        let mut fixed = 26. + 24. + 22. + 36. + button_width(self.tr("Try Once More"), true);
        if local {
            fixed += 12. + button_width(self.tr("Open Settings…"), false);
        }
        let available = (f32::from(w.viewport_size().width) - 24.).min(640.);
        let width = (available - fixed - 4.).clamp(80., 300.);
        let heading = text_height(w, &title, 12., 15., width, true);
        let body = text_height(w, &message, 11., 14., width, false);
        let height = 26. + heading + 2. + body;
        let retry = run.clone();
        let open = run.clone();
        let tip = format!("{}  Ctrl+Shift+.", self.tr("Dismiss Notice"));
        let pill = div()
            .id("workspace-agent-command-notice")
            .occlude()
            .max_w(px(640.))
            .min_w_0()
            .rounded(px(26.))
            .p(px(12.))
            .flex()
            .items_center()
            .gap(px(12.))
            .bg(t.raised_surface)
            .text_color(t.foreground)
            .border_1()
            .border_color(t.border)
            .shadow(vec![gpui::BoxShadow {
                color: hsla(0., 0., 0., 0.12),
                blur_radius: px(12.),
                spread_radius: px(0.),
                offset: gpui::point(px(0.), px(4.)),
            }])
            .child(
                div()
                    .ml(px(6.))
                    .size(px(18.))
                    .flex_shrink_0()
                    .child(triangle(t.dark)),
            )
            .child(
                div()
                    .min_w_0()
                    .w(px(width))
                    .h(px(heading + 2. + body))
                    .flex_shrink_0()
                    .flex()
                    .flex_col()
                    .gap(px(2.))
                    .child(
                        div()
                            .w_full()
                            .h(px(heading))
                            .font_weight(FontWeight::MEDIUM)
                            .text_size(px(12.))
                            .line_height(px(15.))
                            .child(title),
                    )
                    .child(
                        div()
                            .w_full()
                            .h(px(body))
                            .text_size(px(11.))
                            .line_height(px(14.))
                            .text_color(t.secondary)
                            .child(message),
                    ),
            )
            .child(
                button("retry-agent-command", self.tr("Try Once More"), true)
                    .when(pending, |s| s.opacity(0.55))
                    .map(|b| {
                        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                        let b = {
                            let retry = self.command_notice.retry.clone();
                            b.relative().child(
                                gpui::canvas(
                                    |_, _, _| (),
                                    move |bounds, _, _, _| retry.set(Some(bounds.center())),
                                )
                                .absolute()
                                .inset_0(),
                            )
                        };
                        b
                    })
                    .on_click(cx.listener(move |v, _, w, cx| {
                        if let Some(pane) = v.current_failure(id, &retry) {
                            pane.retry_command(&retry);
                            v.focus_handle.focus(w);
                            cx.notify();
                        }
                    })),
            )
            .when(local, |s| {
                s.child(
                    button("agent-command-settings", self.tr("Open Settings…"), false).on_click(
                        cx.listener(move |v, _, _, cx| {
                            if v.current_failure(id, &open).is_some() {
                                v.overlay =
                                    ActiveOverlay::Settings(Some(SettingsTab::AgentCommands));
                                cx.notify();
                            }
                        }),
                    ),
                )
            })
            .child(
                div()
                    .id("dismiss-agent-command")
                    .size(px(22.))
                    .rounded_full()
                    .flex_shrink_0()
                    .flex()
                    .justify_center()
                    .items_center()
                    .text_color(t.secondary)
                    .hover(move |s| s.bg(t.hover_fill()))
                    .text_size(px(16.))
                    .child("×")
                    .tooltip(move |_, cx| update_notice::detail(tip.clone(), t, cx))
                    .on_click(cx.listener(move |v, _, w, cx| {
                        if let Some(pane) = v.current_failure(id, &run) {
                            pane.dismiss_command(&run);
                            v.focus_handle.focus(w);
                            cx.notify();
                        }
                    })),
            );
        Some(
            update_notice::layer_with_height(self.prefs.notifications.position, progress, height)
                .child(pill)
                .into_any_element(),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn localized_message_retains_the_commands_own_details_and_resume_context() {
        let mut run = AgentCommandRun {
            name: "Project".into(),
            code: Some("agent_command_other_agent".into()),
            details: Some(fugue_protocol::AgentCommandDetails {
                registered: Some("Claude".into()),
                found: Some("Codex".into()),
                ..Default::default()
            }),
            ..Default::default()
        };
        let (title, body) = explanation(&run, Language::English);
        assert_eq!(title, "Project did not start");
        assert!(body.starts_with("It is registered for Claude, but starts Codex."));
        assert!(!body.contains("still there"));
        run.resume_id = Some("thread".into());
        let (title, body) = explanation(&run, Language::SimplifiedChinese);
        assert_eq!(title, "没有接回 Project 的会话");
        assert!(
            body.contains("Claude") && body.contains("Codex") && body.contains("对话记录还在。")
        );
        assert!(!body.contains("%@") && !body.contains("Settings"));
    }
}
