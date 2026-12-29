//! Conversation footer. The working indicator is static here; only the
//! clock needs a repaint. Activity rows keep their animated working dots.
use super::*;
use crate::terminal::transcript::background::Roster;
use conversation::work::icon;
use fugue_protocol::{ApiRetry, BgPhase, BgTaskKind, BlockActivity, WorkingSub};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Status {
    Thinking,
    Compacting,
    Retry(Option<ApiRetry>),
    Waiting,
    Ended,
}
impl Status {
    fn resolve(
        active: bool,
        sub: Option<WorkingSub>,
        retry: Option<ApiRetry>,
        bg: Option<BgPhase>,
    ) -> Option<Self> {
        if active {
            match sub {
                Some(WorkingSub::Compacting) => Some(Self::Compacting),
                Some(WorkingSub::ApiRetry) => Some(Self::Retry(retry)),
                _ if bg == Some(BgPhase::WaitingForAgents) => Some(Self::Waiting),
                Some(WorkingSub::BackgroundOnly) if bg == Some(BgPhase::TurnEnded) => {
                    Some(Self::Ended)
                }
                _ => Some(Self::Thinking),
            }
        } else if bg == Some(BgPhase::TurnEnded) {
            Some(Self::Ended)
        } else {
            None
        }
    }
    fn label(self, zh: bool) -> String {
        match self {
            Self::Thinking => if zh { "思考中" } else { "Thinking" }.into(),
            Self::Compacting => if zh {
                "正在压缩上下文…"
            } else {
                "Compacting context…"
            }
            .into(),
            Self::Retry(retry) => {
                let mut s = if zh {
                    "等待 API 响应"
                } else {
                    "Waiting for API response"
                }
                .to_string();
                if let Some(ApiRetry { seconds, attempt }) = retry {
                    s.push_str(&match (zh, seconds) {
                        (true, 0) => "，正在重试".to_owned(),
                        (true, _) => format!("，{seconds}s 后重试"),
                        (false, 0) => ", retrying".to_owned(),
                        (false, _) => format!(", retrying in {seconds}s"),
                    });
                    s.push_str(&if zh {
                        format!(" · 第 {attempt} 次")
                    } else {
                        format!(" · Attempt {attempt}")
                    });
                }
                s
            }
            _ => String::new(),
        }
    }
}
fn elapsed(secs: u64) -> String {
    if secs < 60 {
        format!("{secs}s")
    } else {
        format!("{}m {}s", secs / 60, secs % 60)
    }
}
fn amount(n: usize, word: &str, zh: bool) -> String {
    if zh {
        format!("{n} 个{word}")
    } else {
        format!("{n} {word}{}", if n == 1 { "" } else { "s" })
    }
}
fn summary(work: &Roster, phase: BgPhase, agent: &str, zh: bool) -> String {
    let n = |kind| work.tasks.iter().filter(|t| t.kind == kind).count();
    let count = n(BgTaskKind::Agent);
    if phase == BgPhase::WaitingForAgents {
        let rest = work.tasks.len() - count;
        let mut s = if zh {
            format!("等待 {count} 个后台 agent 完成")
        } else {
            format!(
                "Waiting for {} to finish",
                amount(count, "background agent", false)
            )
        };
        if rest > 0 {
            s.push_str(&if zh {
                format!("（另有 {rest} 个后台任务）")
            } else {
                format!(" ({} more)", amount(rest, "task", false))
            })
        }
        return s;
    }
    let label = [
        (count, "agent"),
        (n(BgTaskKind::Shell), "shell"),
        (n(BgTaskKind::Other), "task"),
    ]
    .into_iter()
    .filter(|(n, _)| *n > 0)
    .map(|(n, w)| {
        if zh && w != "task" {
            format!("{n} 个 {w}")
        } else {
            amount(n, if zh { "任务" } else { w }, zh)
        }
    })
    .collect::<Vec<_>>()
    .join(if zh { "、" } else { ", " });
    match (phase, zh) {
        (BgPhase::TurnEnded, true) => format!("{agent} 本轮已结束，后台仍有 {label} 在运行"),
        (BgPhase::TurnEnded, false) => {
            format!("{agent} finished this turn · Still running in the background · {label}")
        }
        (_, true) => format!("后台 {label} 运行中"),
        (_, false) => format!("Running in the background · {label}"),
    }
}

#[derive(Default)]
pub(super) struct Progress {
    state: Option<Status>,
    roster: Option<Roster>,
    started: Option<Instant>,
    seconds: u64,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    replaying: bool,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    first: std::rc::Rc<std::cell::Cell<Option<gpui::Bounds<Pixels>>>>,
}
impl Progress {
    pub(super) fn own_turn(&self) -> bool {
        matches!(
            self.state,
            Some(Status::Thinking | Status::Compacting | Status::Retry(_))
        )
    }
    fn update(
        &mut self,
        activity: Option<&BlockActivity>,
        snapshot: &crate::terminal::transcript::composer::Snapshot,
    ) -> bool {
        let detail = activity.and_then(|a| a.working.as_ref());
        let work = match activity {
            Some(a) => a.background.as_ref().and_then(|b| {
                Roster::live(
                    b,
                    snapshot.background.as_ref(),
                    detail.map_or("", |w| &w.message),
                )
            }),
            None => snapshot.background.clone(),
        };
        let active = activity.map_or(snapshot.working, |a| {
            a.phase == Phase::Working || (a.phase == Phase::Idle && snapshot.working)
        });
        let state = Status::resolve(
            active,
            detail.map(|w| w.sub),
            detail.and_then(|w| w.retry),
            work.as_ref().map(|w| w.phase),
        );
        let seconds = if state.is_some() && state != Some(Status::Ended) {
            let start = self.started.get_or_insert_with(Instant::now);
            if let Some(ms) = activity
                .filter(|a| a.phase == Phase::Working && a.since_ms > 0)
                .map(|a| a.since_ms)
            {
                let now = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_millis() as i64;
                (now.saturating_sub(ms).max(0) / 1000) as u64
            } else {
                start.elapsed().as_secs()
            }
        } else {
            self.started = None;
            0
        };
        let changed = self.state != state || self.seconds != seconds || self.roster != work;
        self.state = state;
        self.roster = work;
        self.seconds = seconds;
        changed
    }
}

fn glyph(name: &'static str, color: Hsla) -> gpui::AnyElement {
    if name == "Thought" {
        return icon(name, color);
    }
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let at = |x: f32, y: f32| b.origin + gpui::point(px(x), px(y));
            let mut path = gpui::PathBuilder::stroke(px(1.1));
            let mut line = |pts: &[(f32, f32)]| {
                path.move_to(at(pts[0].0, pts[0].1));
                for &(x, y) in &pts[1..] {
                    path.line_to(at(x, y))
                }
            };
            match name {
                "branch" => {
                    line(&[(6., 11.), (6., 7.), (2., 3.)]);
                    line(&[(6., 7.), (10., 3.)]);
                    line(&[(2., 5.5), (2., 2.5), (5., 2.5)]);
                    line(&[(7., 2.5), (10., 2.5), (10., 5.5)]);
                }
                "done" => {
                    line(&[(3., 6.), (5., 8.), (8.8, 4.)]);
                    let circle: Vec<_> = (0..=28)
                        .map(|i| {
                            let a = i as f32 * std::f32::consts::TAU / 28.;
                            (6. + a.cos() * 5., 6. + a.sin() * 5.)
                        })
                        .collect();
                    line(&circle)
                }
                "compact" => {
                    line(&[(1., 1.), (5., 5.), (1., 5.)]);
                    line(&[(5., 1.), (5., 5.)]);
                    line(&[(11., 11.), (7., 7.), (11., 7.)]);
                    line(&[(7., 11.), (7., 7.)])
                }
                "retry" => {
                    line(&[(0., 4.), (2., 2.8), (5., 2.), (8., 2.8)]);
                    line(&[(1.5, 6.5), (3., 5.5), (5., 5.), (7.5, 5.7)]);
                    line(&[(3., 9.), (5., 8.), (6.8, 9.)]);
                    line(&[(10., 3.), (10., 8.)]);
                    line(&[(10., 9.5), (10., 11.)]);
                }
                _ => {
                    for i in 0..8 {
                        let a = i as f32 * std::f32::consts::TAU / 8.;
                        line(&[
                            (6. + a.cos() * 4., 6. + a.sin() * 4.),
                            (6. + a.cos() * 5., 6. + a.sin() * 5.),
                        ])
                    }
                }
            }
            if let Ok(path) = path.build() {
                w.paint_path(path, color)
            }
        },
    )
    .size(px(12.))
    .into_any_element()
}

impl Agents {
    pub(super) fn refresh_progress(&mut self, pane: &TerminalPane, cx: &mut Context<Self>) {
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if self.thread.progress.replaying {
            return;
        }
        let a = pane.activity.lock().unwrap();
        let t = &mut self.thread;
        if t.progress.update(a.as_ref(), &t.snapshot) {
            cx.notify()
        }
    }
    pub(super) fn work_status(
        &self,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let r = &self.thread.progress;
        let state = r.state?;
        if !self.thread.transcript_read {
            return None;
        }
        let zh = self.language.is_chinese();
        let name = match self.thread.snapshot.name.as_str() {
            "" => "Agent",
            n => n,
        };
        let clock = || {
            div()
                .text_color(p.tertiary())
                .flex_shrink_0()
                .font_family("Consolas")
                .text_size(px(10.5))
                .child(elapsed(r.seconds))
        };
        let mut body = div()
            .flex()
            .w_full()
            .flex_col()
            .flex_shrink_0()
            .line_height(px(15.));
        let header = || {
            div()
                .flex()
                .items_center()
                .pl(px(14.))
                .w_full()
                .gap(px(7.))
                .text_size(px(12.))
                .text_color(p.muted)
        };
        let mark = |el| {
            div()
                .flex()
                .justify_center()
                .w(px(14.))
                .flex_shrink_0()
                .child(el)
        };
        if r.own_turn() {
            let (symbol, ink, label) = match state {
                Status::Retry(_) => {
                    let amber = Hsla::from(rgb(if self.theme.dark { 0xfbbf24 } else { 0xb45309 }));
                    ("retry", amber, amber)
                }
                Status::Compacting => ("compact", p.tertiary(), p.muted),
                _ => ("Thought", p.tertiary(), p.muted),
            };
            body = body.child(
                header()
                    .py(px(5.5))
                    .child(mark(glyph(symbol, ink)))
                    .child(
                        div()
                            .min_w_0()
                            .text_color(label)
                            .truncate()
                            .child(state.label(zh)),
                    )
                    .child(clock()),
            );
        }
        if let Some(work) = &r.roster {
            let phase = match state {
                Status::Ended => BgPhase::TurnEnded,
                Status::Waiting => BgPhase::WaitingForAgents,
                _ => BgPhase::Alongside,
            };
            let beside = phase == BgPhase::Alongside;
            let help = match (phase, zh) {
                (BgPhase::WaitingForAgents, true) => {
                    format!("{name} 自己这一步已完成，正在等后台 agent 跑完再继续")
                }
                (BgPhase::TurnEnded, true) => {
                    format!("这些任务完成时，{name} 会收到通知并可能继续工作")
                }
                (_, true) => format!("{name} 在工作，这些任务在后台同时运行"),
                (BgPhase::WaitingForAgents, false) => format!(
                    "{name} is waiting for the background agents to finish before continuing."
                ),
                (BgPhase::TurnEnded, false) => {
                    format!("{name} may resume when these tasks finish.")
                }
                (_, false) => format!("These tasks run alongside {name}’s current turn."),
            };
            let theme = self.theme;
            let mut stack = div()
                .w_full()
                .flex()
                .flex_col()
                .gap(px(4.))
                .py(px(if beside { 0. } else { 5. }))
                .child(
                    header()
                        .id("agents-background-header")
                        .py(px(if beside { 1. } else { 2. }))
                        .when_else(
                            beside,
                            |s| s.text_size(px(11.5)).text_color(p.tertiary()),
                            |s| s.font_weight(FontWeight::MEDIUM),
                        )
                        .child(mark(glyph(
                            if state == Status::Ended {
                                "done"
                            } else {
                                "branch"
                            },
                            p.tertiary(),
                        )))
                        .child(
                            div()
                                .min_w_0()
                                .truncate()
                                .child(summary(work, phase, name, zh)),
                        )
                        .when(state == Status::Waiting, |s| s.child(clock()))
                        .tooltip(move |_, cx| {
                            super::super::update_notice::detail(help.clone(), theme, cx)
                        }),
                );
            for (i, task) in work.tasks.iter().take(5).enumerate() {
                let log = task
                    .log
                    .as_deref()
                    .and_then(|path| self.subagent_path(path));
                let title = if task.title.is_empty() {
                    if zh {
                        "后台任务"
                    } else {
                        "Background task"
                    }
                    .to_string()
                } else {
                    task.title.clone()
                };
                let (symbol, kind) = match task.kind {
                    BgTaskKind::Agent => (icon("Agent", p.accent()), "subagent"),
                    BgTaskKind::Shell => (icon("Bash", p.tertiary()), "shell"),
                    _ => (
                        glyph("other", p.tertiary()),
                        if zh { "任务" } else { "task" },
                    ),
                };
                let row = div()
                    .id(("agents-background-task", i))
                    .w_full()
                    .flex()
                    .items_center()
                    .relative()
                    .gap(px(7.))
                    .rounded(px(6.))
                    .pl(px(21. + task.depth.saturating_sub(1) as f32 * 23.))
                    .pr(px(6.))
                    .py(px(2.5))
                    .text_size(px(11.5))
                    .text_color(p.tertiary())
                    .when(task.depth > 0, |s| {
                        s.child(
                            div()
                                .w(px(16.))
                                .text_size(px(11.))
                                .font_family("Consolas")
                                .child("└"),
                        )
                    })
                    .child(div().w(px(16.)).flex().justify_center().child(symbol))
                    .child(
                        div()
                            .min_w_0()
                            .truncate()
                            .when(log.is_some(), |s| s.text_color(p.muted))
                            .child(title.clone()),
                    )
                    .child(div().text_size(px(10.)).flex_shrink_0().child(kind))
                    .child(div().flex_1().min_w(px(6.)))
                    .when_some(log, |s, log| {
                        s.cursor_pointer()
                            .hover(move |s| s.bg(p.hover))
                            .active(move |s| s.bg(p.selected))
                            .child(crate::chrome::chevron("right", 9.))
                            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                            .on_click(cx.listener(move |v, _, _, cx| {
                                cx.stop_propagation();
                                v.open_subagent(log.clone(), title.clone(), cx)
                            }))
                    });
                #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                let row = row.when(i == 0, |s| {
                    let rect = r.first.clone();
                    s.child(
                        gpui::canvas(|_, _, _| (), move |b, _, _, _| rect.set(Some(b)))
                            .absolute()
                            .inset_0(),
                    )
                });
                stack = stack.child(row);
            }
            if work.tasks.len() > 5 {
                let n = work.tasks.len() - 5;
                stack = stack.child(
                    div()
                        .pl(px(37.))
                        .text_size(px(11.))
                        .text_color(p.tertiary())
                        .child(if zh {
                            format!("还有 {n} 项")
                        } else {
                            format!("{n} more")
                        }),
                );
            }
            body = body.child(stack);
        }
        Some(body.into_any_element())
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    // Replay status changes without invoking an external agent. Keep normal
    // transcript reads live, including the server's subagent polling RPC.
    pub(in crate::workspace_view) fn replay_status(
        &mut self,
        a: BlockActivity,
        cx: &mut Context<Self>,
    ) {
        let mut snapshot = self.thread.snapshot.clone();
        let nested = fugue_feishu::deck_log::background_view(
            &serde_json::json!(a.background),
            snapshot.source_path.as_deref().map(std::path::Path::new),
        );
        snapshot.background = crate::terminal::transcript::composer::Snapshot::read(
            &serde_json::json!({"background":nested}),
        )
        .background;
        self.thread.progress.update(Some(&a), &snapshot);
        self.thread.progress.replaying = true;
        cx.notify();
    }
    pub(in crate::workspace_view) fn first_task(&self) -> Option<(f32, f32)> {
        let b = self.thread.progress.first.get()?;
        Some((b.center().x.into(), b.center().y.into()))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn retry_and_compaction_take_precedence_over_waiting() {
        let waiting = Some(BgPhase::WaitingForAgents);
        assert_eq!(
            Status::resolve(true, None, None, waiting),
            Some(Status::Waiting)
        );
        assert_eq!(
            Status::resolve(true, Some(WorkingSub::Compacting), None, waiting),
            Some(Status::Compacting)
        );
        assert_eq!(
            Status::resolve(true, Some(WorkingSub::ApiRetry), None, waiting),
            Some(Status::Retry(None))
        );
        assert_eq!(Status::resolve(false, None, None, waiting), None);
        assert_eq!(
            Status::resolve(
                true,
                Some(WorkingSub::BackgroundOnly),
                None,
                Some(BgPhase::TurnEnded)
            ),
            Some(Status::Ended)
        );
        assert_eq!(
            Status::resolve(true, Some(WorkingSub::Turn), None, Some(BgPhase::TurnEnded)),
            Some(Status::Thinking)
        );
    }
    #[test]
    fn elapsed_time_and_retry_labels_match_the_turn_clock() {
        assert_eq!(elapsed(59), "59s");
        assert_eq!(elapsed(60), "1m 0s");
        assert_eq!(elapsed(125), "2m 5s");
        assert_eq!(
            Status::Retry(Some(ApiRetry {
                attempt: 2,
                seconds: 3
            }))
            .label(true),
            "等待 API 响应，3s 后重试 · 第 2 次"
        );
        assert_eq!(
            Status::Retry(Some(ApiRetry {
                attempt: 1,
                seconds: 0
            }))
            .label(false),
            "Waiting for API response, retrying · Attempt 1"
        );
    }
    #[test]
    fn summaries_count_all_tasks_beyond_the_first_five() {
        let bg = fugue_protocol::Background {
            phase: BgPhase::WaitingForAgents,
            agents: 3,
            shells: 2,
            other: 1,
            own_turn_over: true,
            tasks: vec![],
        };
        let r = Roster::live(&bg, None, "").unwrap();
        assert_eq!(
            summary(&r, r.phase, "Claude", true),
            "等待 3 个后台 agent 完成（另有 3 个后台任务）"
        );
        assert_eq!(
            summary(&r, BgPhase::TurnEnded, "Claude", true),
            "Claude 本轮已结束，后台仍有 3 个 agent、2 个 shell、1 个任务 在运行"
        );
    }
}
