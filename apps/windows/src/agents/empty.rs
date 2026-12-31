//! The first transcript read has its own reveal delay. Ordinary polls
//! leave the current conversation visible, even over a slow connection.
use super::*;
const REVEAL: Duration = Duration::from_millis(800);
#[derive(Default)]
pub(super) struct Opening {
    pub(super) started: Option<Instant>,
    pub(super) buffer: conversation::Timeline,
    scroll: ScrollHandle,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum State {
    Covered,
    Syncing,
    Agent,
    Hosted,
    Buffer,
}
fn state(elapsed: Option<Duration>, read: bool, source: &str, hosted: bool) -> State {
    if let Some(elapsed) = elapsed {
        if elapsed < REVEAL {
            State::Covered
        } else {
            State::Syncing
        }
    } else if hosted || source == "track_a_app_server" {
        State::Hosted
    } else if read && source.starts_with("track_a") {
        State::Agent
    } else {
        State::Buffer
    }
}
impl Conversation {
    fn empty_state(&self) -> State {
        state(
            self.opening.started.map(|s| s.elapsed()),
            self.transcript_read,
            &self.snapshot.tail.source,
            self.snapshot.hosted.is_some(),
        )
    }
}

fn spinner(start: Instant, ink: Hsla, motion: Motion) -> impl IntoElement {
    progress_wheel(start, ink, motion, 15.)
}
pub(super) fn progress_wheel(
    start: Instant,
    ink: Hsla,
    motion: Motion,
    side: f32,
) -> impl IntoElement {
    let scale = side / 15.;
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let animate =
                motion != Motion::Off && !crate::config::reduce_motion() && w.is_window_active();
            if animate {
                w.request_animation_frame();
            }
            let phase = if animate {
                (start.elapsed().as_secs_f32() * 12.) as usize % 12
            } else {
                0
            };
            for i in 0..12 {
                let a = std::f32::consts::TAU * (i as f32 / 12.);
                let point = |r: f32| b.center() + gpui::point(px(a.sin() * r), px(-a.cos() * r));
                let mut spoke = gpui::PathBuilder::stroke(px((1.45 * scale).max(1.)));
                spoke.move_to(point(3.35 * scale));
                spoke.line_to(point(6.9 * scale));
                if let Ok(path) = spoke.build() {
                    w.paint_path(
                        path,
                        ink.opacity(1. - ((phase + 12 - i) % 12) as f32 * 0.071),
                    );
                }
            }
        },
    )
    .size(px(side))
    .flex_shrink_0()
}
impl Agents {
    pub(super) fn begin_opening(&mut self, cx: &mut Context<Self>) {
        let start = Instant::now();
        self.thread.opening.started = Some(start);
        cx.spawn(async move |weak, cx| {
            cx.background_executor().timer(REVEAL).await;
            let _ = weak.update(cx, |v, cx| {
                if v.thread.opening.started == Some(start) {
                    cx.notify()
                }
            });
        })
        .detach();
    }
    pub(super) fn sync_buffer(&mut self) {
        let t = &mut self.thread;
        if !t.messages.is_empty() || t.empty_state() != State::Buffer {
            t.opening.buffer.clear();
            return;
        }
        let text = if self.screen.text.is_empty() {
            if self.language.is_chinese() {
                "等待输出…"
            } else {
                "Waiting for output…"
            }
        } else {
            &self.screen.text
        };
        t.opening.buffer.plain_buffer(text);
    }
    pub(super) fn sync_launch(&mut self) {
        let Some(key) = self.selection else { return };
        let Some((start, m)) = self.pending.launches.get(&key) else {
            return;
        };
        if self.pending_tab().is_some() {
            if self.thread.messages.is_empty() {
                let messages = vec![m.clone()];
                self.thread.timeline.update(&[], &messages);
                self.thread.messages = messages;
            }
            return;
        }
        let expired = start.elapsed() >= Duration::from_secs(600);
        if !expired && (self.thread.target.is_none() || self.composer.draft().is_none()) {
            if self.thread.messages.is_empty() && start.elapsed() < Duration::from_secs(15) {
                let messages = vec![m.clone()];
                self.thread.timeline.update(&[], &messages);
                self.thread.messages = messages;
            } else if start.elapsed() >= Duration::from_secs(15)
                && self
                    .thread
                    .messages
                    .first()
                    .is_some_and(|item| item.id == m.id)
            {
                self.thread.timeline.update(&self.thread.messages, &[]);
                self.thread.messages.clear();
            }
            return;
        }
        let (_, m) = self.pending.launches.remove(&key).unwrap();
        if !expired && !m.text.trim_start().starts_with('/') {
            self.composer.adopt_launch(m);
            self.refresh_prompts(None);
        }
    }
    pub(super) fn launch_status(&self, p: Palette) -> Option<gpui::AnyElement> {
        let (at, _) = self.pending.launches.get(&self.selection?)?;
        let name = self.pending_tab()?.name();
        let title = if self.language.is_chinese() {
            format!("正在启动 {name}…")
        } else {
            format!("Starting {name}…")
        };
        Some(
            div()
                .flex()
                .items_center()
                .gap(px(8.))
                .text_size(px(12.5))
                .text_color(p.muted)
                .child(spinner(*at, p.muted, self.motion))
                .child(title)
                .into_any_element(),
        )
    }
    fn empty_agent(&self, hosted: bool, p: Palette) -> gpui::AnyElement {
        let zh = self.language.is_chinese();
        let row = self.current().expect("selected conversation");
        let agent = self.handoff_tab();
        let name = agent
            .map(|t| t.name())
            .or_else(|| {
                (!self.thread.snapshot.name.is_empty())
                    .then_some(self.thread.snapshot.name.as_str())
            })
            .unwrap_or(if hosted { "Codex" } else { "Agent" });
        let icon = agent.map_or(row.icon, |t| crate::program::program(t.cli()));
        let cwd = row
            .pane
            .upgrade()
            .and_then(|pane| pane.cwd.lock().ok().map(|s| s.clone()))
            .unwrap_or_else(|| row.directory.clone());
        let hint=match (zh,hosted){
            (true,true)=>"直接在下方输入任务目标，可在工具栏切换模型、推理强度、权限等级与 Plan 模式。",
            (false,true)=>"Enter a task below. Use the toolbar to change the model, reasoning effort, permissions or Plan mode.",
            (true,false)=>"在下方输入任务，输入 @ 引用文件，或 / 使用命令。",
            (false,false)=>"Enter a task below. Type @ to reference a file or / to use a command.",
        };
        div()
            .w_full()
            .pt(px(84.))
            .flex()
            .flex_col()
            .items_center()
            .gap(px(10.))
            .child(crate::program::tile(icon, self.theme.dark, false, true).size(px(40.)))
            .child(
                div()
                    .text_size(px(16.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(p.ink)
                    .line_height(px(21.))
                    .child(if zh {
                        format!("新的 {name} 对话")
                    } else {
                        format!("New {name} conversation")
                    }),
            )
            .when(!cwd.is_empty(), |s| {
                s.child(
                    div()
                        .text_center()
                        .max_w_full()
                        .truncate()
                        .font_family("Consolas")
                        .text_size(px(11.5))
                        .text_color(p.tertiary())
                        .child(cwd),
                )
            })
            .child(
                div()
                    .max_w(px(420.))
                    .text_size(px(12.5))
                    .text_color(p.muted)
                    .text_center()
                    .whitespace_normal()
                    .child(hint),
            )
            .into_any_element()
    }
    fn terminal_buffer(&self, p: Palette, cx: &mut Context<Self>) -> gpui::AnyElement {
        let dark = self.theme.dark;
        div()
            .w_full()
            .flex()
            .flex_col()
            .gap(px(10.))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .text_size(px(12.))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(p.muted)
                    .child(conversation::work::icon("Bash", p.tertiary()))
                    .child(if self.language.is_chinese() {
                        "当前会话尚未产生结构化对话，已实时接入终端缓冲"
                    } else {
                        "No conversation yet. Showing live terminal output."
                    }),
            )
            .child(
                div()
                    .w_full()
                    .p(px(14.))
                    .rounded(px(10.))
                    .border_1()
                    .border_color(p.ink.opacity(0.08))
                    .bg(rgb(if dark { 0x111215 } else { 0xf7f8fa }))
                    .font_family("Consolas")
                    .text_size(px(12.))
                    .line_height(px(17.))
                    .text_color(rgb(if dark { 0xe5e7eb } else { 0x181a20 }))
                    .whitespace_normal()
                    .child(self.buffer_detail(p, cx)),
            )
            .into_any_element()
    }
    fn sync_line(&self, at: Instant, top: f32, p: Palette) -> gpui::AnyElement {
        div()
            .w_full()
            .pt(px(top))
            .flex()
            .items_center()
            .justify_center()
            .gap(px(9.))
            .text_color(p.muted)
            .text_size(px(13.))
            .child(spinner(at, p.muted, self.motion))
            .child(if self.language.is_chinese() {
                "正在同步线程上下文…"
            } else {
                "Syncing conversation…"
            })
            .into_any_element()
    }
    pub(super) fn carried_sync(&self, p: Palette) -> Option<gpui::AnyElement> {
        let at = self.thread.opening.started?;
        (!self.thread.carried.is_empty()
            && self.current_turns().is_empty()
            && at.elapsed() >= REVEAL)
            .then(|| self.sync_line(at, 8., p))
    }
    pub(super) fn empty_content(&self, p: Palette, cx: &mut Context<Self>) -> gpui::AnyElement {
        let opening = &self.thread.opening;
        let view = match self.thread.empty_state() {
            State::Covered => return div().size_full().into_any_element(),
            State::Syncing => self.sync_line(opening.started.unwrap(), 56., p),
            kind @ (State::Agent | State::Hosted) => self.empty_agent(kind == State::Hosted, p),
            State::Buffer => self.terminal_buffer(p, cx),
        };
        let list = div()
            .id("agents-empty")
            .size_full()
            .overflow_y_scroll()
            .track_scroll(&opening.scroll)
            .flex()
            .flex_col()
            .items_start()
            .child(
                self.column.body()
                    .child(view)
                    .children(self.work_status(p, cx)),
            );
        div().relative().size_full().child(list)
            .child(Self::rail(&opening.scroll, RailAxis::Vertical, p, cx))
            .into_any_element()
    }
}
#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    // Replay slow and empty responses after the private server has supplied
    // the real thread. Do not change its log, agent process or preferences.
    pub(in crate::workspace_view) fn sample_opening(
        &mut self,
        source: Option<&str>,
        history: bool,
        cx: &mut Context<Self>,
    ) {
        let target = self.thread.target.clone();
        assert!(target.is_some());
        let key = self.selection.unwrap();
        assert!(!self.pending.switches.history.contains_key(&key));
        let agent = self
            .current()
            .unwrap()
            .pane
            .upgrade()
            .and_then(|p| p.agent())
            .and_then(|a| crate::program::display_name(&a.program))
            .unwrap_or("Agent");
        self.thread = Conversation {
            target,
            loaded: Some(Instant::now()),
            ..Default::default()
        };
        if let Some(source) = source {
            self.thread.transcript_read = true;
            self.thread.snapshot.name = agent.into();
            self.thread.snapshot.tail.source = source.into();
        } else {
            if history {
                self.thread.messages = vec![Message {
                    id: "previous".into(),
                    role: Role::User,
                    text: "Review the previous changes".into(),
                    images: vec![],
                }];
                self.thread.timeline.update(&[], &self.thread.messages);
                self.thread.carried = vec![(1, handoff_history::Switch::new("Previous agent", agent))];
            }
            self.begin_opening(cx);
        }
        cx.notify();
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn first_read_masks_the_terminal_until_the_reveal_deadline() {
        assert_eq!(
            state(Some(Duration::ZERO), false, "", false),
            State::Covered
        );
        assert_eq!(
            state(Some(REVEAL - Duration::from_millis(1)), false, "", false),
            State::Covered
        );
        assert_eq!(state(Some(REVEAL), false, "", false), State::Syncing);
        assert_eq!(state(None, false, "", false), State::Buffer);
    }
    #[test]
    fn an_empty_log_and_a_live_terminal_have_different_presentations() {
        assert_eq!(state(None, true, "track_a_claude", false), State::Agent);
        assert_eq!(
            state(None, true, "track_a_app_server", false),
            State::Hosted
        );
        assert_eq!(state(None, false, "", true), State::Hosted);
        assert_eq!(state(None, true, "track_b", false), State::Buffer);
        assert_eq!(state(None, false, "track_a_codex", false), State::Buffer);
    }
}
