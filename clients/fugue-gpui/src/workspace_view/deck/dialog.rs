//! A terminal dialog sits above the prompt. Only changes to the highlight
//! preserve a pending action. A new request or tab drops the old action.
use super::*;
use crate::terminal::agent_prompt::{
    dialog::{Dialog, Kind},
    Agent,
};
use std::sync::atomic::AtomicBool;

#[derive(Clone, Copy, Eq, PartialEq)]
enum Status {
    Ready,
    Sending,
    Answered,
    Failed,
}
pub(super) struct Card {
    agent: Agent,
    dialog: Dialog,
    id: uuid::Uuid,
    active: Arc<AtomicBool>,
    status: Status,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    second: std::rc::Rc<std::cell::Cell<Option<gpui::Point<gpui::Pixels>>>>,
}
impl Drop for Card {
    fn drop(&mut self) {
        self.active.store(false, Ordering::Release);
    }
}

fn title(kind: Kind, zh: bool) -> &'static str {
    use Kind::*;
    match (kind, zh) {
        (Trust, true) => "在询问是否信任这个文件夹",
        (Trust, false) => "asks whether you trust this folder",
        (Hooks, true) => "有新的或改过的 hooks 等待审查",
        (Hooks, false) => "has new or changed hooks to review",
        (Update, true) => "有可用的更新",
        (Update, false) => "has an update available",
        (Paused, true) => "暂停了这个会话",
        (Paused, false) => "paused this session",
        (Session, true) => "在等你选择",
        (Session, false) => "is waiting for your choice",
        (Tool, true) => "请求工具权限",
        (Tool, false) => "requests tool permission",
        (_, true) => "在等你确认",
        (_, false) => "is waiting for confirmation",
    }
}
fn note(kind: Kind, zh: bool) -> &'static str {
    use Kind::*;
    match (kind,zh) {
        (Confirm|Numbered,_)=>"",
        (Update,true)=>"选项和终端里的一致，Fugue Agents 会替你按下对应的键。",
        (Update,false)=>"These are the terminal options. Fugue Agents will press the corresponding key for you.",
        (Paused|Session,true)=>"Fugue Agents 不会替你自动选择。点一下会在终端里选中同一项。",
        (Paused|Session,false)=>"Fugue Agents will wait for your choice. Click to select the same option in the terminal.",
        (_,true)=>"这是安全确认，Fugue Agents 不会替你自动选择。选项和终端里的一致。",
        (_,false)=>"This is a security check. Fugue Agents will wait for you to choose one of the terminal options.",
    }
}
fn button(d: &Dialog, i: usize, zh: bool) -> (String, bool, bool) {
    use Kind::*;
    let s = d.choices[i].label.as_str();
    let low = s.to_lowercase();
    let label = match d.kind {
        Tool => {
            let scopes = if zh {
                [
                    "仅允许这一次",
                    "本次会话始终允许",
                    "始终允许并保存到 settings.json",
                    "仅拒绝这一次",
                    "本次会话始终拒绝",
                    "始终拒绝并保存到 settings.json",
                ]
            } else {
                [
                    "Allow once",
                    "Always allow for session",
                    "Always allow and save to settings.json",
                    "Deny once",
                    "Always deny for session",
                    "Always deny and save to settings.json",
                ]
            };
            format!("{}. {}", i + 1, scopes[i])
        }
        Session | Paused => format!("{}. {s}", i + 1),
        Numbered => format!(
            "{}. {}{}",
            i + 1,
            s.chars().take(44).collect::<String>(),
            if s.chars().count() > 44 { "…" } else { "" }
        ),
        Confirm => {
            let action = match (s, zh) {
                ("Enter", true) => "确认",
                ("Enter", false) => "Confirm",
                ("y", true) => "允许",
                ("y", false) => "Allow",
                (_, true) => "取消",
                (_, false) => "Cancel",
            };
            format!("{action} ({s})")
        }
        _ => s.into(),
    };
    let primary = match d.kind {
        Paused | Tool | Session => d.highlighted == Some(i),
        Confirm | Numbered => i == 0,
        Update => {
            d.choices
                .iter()
                .position(|c| c.label.eq_ignore_ascii_case("skip"))
                .or_else(|| {
                    d.choices
                        .iter()
                        .position(|c| c.label.to_lowercase().starts_with("skip"))
                })
                == Some(i)
        }
        _ => [
            "yes",
            "trust all",
            "trust this workspace",
            "trust and continue",
        ]
        .iter()
        .any(|prefix| low.starts_with(prefix)),
    };
    let danger = low == "esc"
        || low == "quit"
        || [
            "no,",
            "open restricted",
            "continue without trusting",
            "deny",
        ]
        .iter()
        .any(|prefix| low.starts_with(prefix))
        || low == "no";
    (label, primary, danger)
}
fn icon(kind: Kind, ink: Hsla, bg: Hsla) -> gpui::AnyElement {
    if kind == Kind::Session {
        return plan::checklist_icon(ink).into_any_element();
    }
    if !matches!(kind, Kind::Update | Kind::Paused) {
        return approval::shield(ink, bg).into_any_element();
    }
    div()
        .relative()
        .size(px(13.))
        .child(plan::arc(13., 1.2, ink, 0., 1.))
        .child(
            gpui::canvas(
                |_, _, _| (),
                move |b, _, w, _| {
                    let mut path = gpui::PathBuilder::stroke(px(1.3));
                    let mut segment = |x, y, a, z| {
                        path.move_to(b.origin + gpui::point(px(x), px(y)));
                        path.line_to(b.origin + gpui::point(px(a), px(z)));
                    };
                    if kind == Kind::Update {
                        segment(6.5, 3., 6.5, 9.5);
                        segment(3.8, 6.4, 6.5, 9.2);
                        segment(9.2, 6.4, 6.5, 9.2);
                    } else {
                        segment(5., 4., 5., 9.);
                        segment(8., 4., 8., 9.);
                    }
                    if let Ok(path) = path.build() {
                        w.paint_path(path, ink)
                    }
                },
            )
            .absolute()
            .inset_0(),
        )
        .into_any_element()
}

impl Agents {
    pub(in crate::workspace_view::deck) fn sync_dialog(
        &mut self,
        pane: &TerminalPane,
        cx: &mut Context<Self>,
    ) {
        self.sync_questions(pane, cx);
        let state = &self.thread.snapshot;
        let fresh = pane.agent().and_then(|agent| {
            if self.thread.side_panel
                || self.thread.screen_question.is_some()
                || state.questions.as_ref().is_some_and(|q| q.picker.is_none())
                || state.approval.is_some()
            {
                return None;
            }
            let dialog = Dialog::detect(&agent.program, &self.screen.text)?;
            if (state.pending_question && dialog.kind != Kind::Tool)
                || (state.hosted.is_some() && matches!(dialog.kind, Kind::Confirm | Kind::Numbered))
            {
                return None;
            }
            Some((agent, dialog))
        });
        let Some((agent, dialog)) = fresh else {
            if self.thread.dialog.take().is_some() {
                self.thread.dialog_text = Default::default();
                cx.notify();
            }
            return;
        };
        if let Some(old) = self
            .thread
            .dialog
            .as_mut()
            .filter(|c| c.agent == agent && c.dialog.same(&dialog))
        {
            if old.dialog.highlighted != dialog.highlighted {
                old.dialog.highlighted = dialog.highlighted;
                cx.notify();
            }
            return;
        }
        self.thread.dialog_text = conversation::Timeline::document(markdown::Document {
            pieces: vec![markdown::Piece::dialog(&dialog.prompt)],
            ..Default::default()
        });
        self.thread.dialog = Some(Card {
            agent,
            dialog,
            id: uuid::Uuid::new_v4(),
            active: Arc::new(AtomicBool::new(true)),
            status: Status::Ready,
            #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
            second: Default::default(),
        });
        cx.notify();
    }

    fn choose_dialog(&mut self, id: uuid::Uuid, index: usize, cx: &mut Context<Self>) {
        let Some(pane) = self.current().and_then(|r| r.pane.upgrade()) else {
            return;
        };
        let Some(card) = self.thread.dialog.as_mut() else {
            return;
        };
        if card.id != id
            || !card.dialog.enabled(index)
            || matches!(card.status, Status::Sending | Status::Answered)
        {
            return;
        }
        let (agent, dialog, active) =
            (card.agent.clone(), card.dialog.clone(), card.active.clone());
        let epoch = pane.input_epoch();
        card.status = Status::Sending;
        cx.notify();
        let job = crate::remote::runtime()
            .spawn_blocking(move || pane.choose_dialog(&agent, epoch, &dialog, index, &active));
        cx.spawn(async move |weak, cx| {
            let ok = job.await.unwrap_or(false);
            let _ = weak.update(cx, |v, cx| {
                if let Some(c) = v.thread.dialog.as_mut().filter(|c| c.id == id) {
                    c.status = if ok { Status::Answered } else { Status::Failed };
                    v.thread.loaded = None;
                    v.read_current(cx);
                    cx.notify();
                }
            });
        })
        .detach();
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn dialog_point(&self) -> Option<(f32, f32)> {
        self.thread
            .dialog
            .as_ref()?
            .second
            .get()
            .map(|p| (p.x.into(), p.y.into()))
    }

    pub(super) fn dialog_card(
        &self,
        width: f32,
        occupied: f32,
        p: Palette,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> (f32, Option<gpui::AnyElement>) {
        use questions::text_height;
        let Some(c) = self
            .thread
            .dialog
            .as_ref()
            .filter(|c| c.status != Status::Answered)
        else {
            return (0., None);
        };
        let d = &c.dialog;
        let id = c.id;
        let zh = self.language.is_chinese();
        let theme = self.theme;
        let color = |light, dark| Hsla::from(rgb(if theme.dark { dark } else { light }));
        let amber = color(0xd97706, 0xfbbf24);
        let red = color(0xdc2626, 0xf87171);
        let available = width - 34.;
        let name = crate::program::display_name(&c.agent.program).unwrap_or(&c.agent.program);
        let busy = c.status == Status::Sending;
        let header = div()
            .flex()
            .flex_shrink_0()
            .items_center()
            .gap(px(6.))
            .h(px(16.))
            .text_size(px(11.5))
            .font_weight(gpui::FontWeight::SEMIBOLD)
            .text_color(amber)
            .child(icon(d.kind, amber, p.raised()))
            .child(div().flex_1().min_w_0().truncate().child(format!(
                "{} {}",
                name,
                title(d.kind, zh)
            )))
            .when(busy, |s| {
                s.child(if zh { "提交中…" } else { "Sending…" })
            });
        let mut body = div()
            .id(gpui::ElementId::Name(format!("dialog-{id}").into()))
            .flex()
            .flex_col()
            .gap(px(8.))
            .w_full()
            .flex_shrink_0()
            .overflow_y_scroll()
            .whitespace_normal()
            .text_color(p.ink)
            .child(header);
        let mut full = 16.;
        if !d.heading.is_empty() {
            let h = text_height(&d.heading, 13., 18., available, true, w);
            full += h + 8.;
            body = body.child(
                div()
                    .flex_shrink_0()
                    .text_size(px(13.))
                    .font_weight(gpui::FontWeight::SEMIBOLD)
                    .line_height(px(18.))
                    .child(d.heading.clone()),
            );
        }
        if !d.prompt.is_empty() {
            full += text_height(&d.prompt, 12.3, 17., available, false, w) + 8.;
            body = body.child(
                div()
                    .flex_shrink_0()
                    .w_full()
                    .text_size(px(12.3))
                    .line_height(px(17.))
                    .child(self.dialog_detail(p, cx)),
            );
        }
        if let Some(text) = &d.details {
            let details = format!("{} {}", if zh { "详情" } else { "Details" }, text);
            full += text_height(&details, 11., 15., available, false, w) + 8.;
            body = body.child(
                div()
                    .flex_shrink_0()
                    .text_size(px(11.))
                    .line_height(px(15.))
                    .text_color(p.muted)
                    .font_family("Consolas")
                    .child(details),
            );
        }
        let labels: Vec<_> = (0..d.choices.len()).map(|i| button(d, i, zh)).collect();
        let mut measured = 0.;
        for (label, _, _) in &labels {
            let mut run = w.text_style().to_run(label.len());
            run.font.weight = gpui::FontWeight::SEMIBOLD;
            measured += 35.
                + f32::from(
                    w.text_system()
                        .shape_line(label.clone().into(), px(12.), &[run], None)
                        .width,
                );
        }
        let stacked = measured - 8. > available || d.kind == Kind::Numbered && labels.len() > 3;
        let mut buttons = div()
            .flex()
            .flex_shrink_0()
            .w_full()
            .gap(px(8.))
            .when(stacked, |s| s.flex_col().gap(px(6.)));
        let mut action_h = 0f32;
        for (i, (label, primary, danger)) in labels.into_iter().enumerate() {
            let (bg, fg, border) = if primary {
                (
                    color(0x141518, 0xf3f4f6),
                    color(0xffffff, 0x0a0a0c),
                    p.ink.opacity(0.),
                )
            } else {
                (
                    p.hover,
                    if danger { red } else { p.ink },
                    p.ink.opacity(0.14),
                )
            };
            let enabled = !busy && d.enabled(i);
            let tooltip = d.choices[i].label.clone();
            let h = if stacked {
                text_height(&label, 12., 16., available - 26., true, w) + 13.
            } else {
                29.
            };
            if stacked {
                action_h += h + if i > 0 { 6. } else { 0. }
            } else {
                action_h = h
            }
            let btn = div()
                .id(gpui::ElementId::Name(format!("dialog-{id}-{i}").into()))
                .relative()
                .flex()
                .items_center()
                .justify_center()
                .flex_shrink_0()
                .px(px(12.))
                .h(px(h))
                .rounded(px(8.))
                .border_1()
                .border_color(border)
                .bg(bg)
                .text_color(fg)
                .text_size(px(12.))
                .line_height(px(16.))
                .font_weight(gpui::FontWeight::SEMIBOLD)
                .child(label)
                .when(!enabled, |s| s.opacity(0.5))
                .tooltip(move |_, cx| {
                    super::super::update_notice::detail(tooltip.clone(), theme, cx)
                })
                .when(enabled, |s| {
                    s.cursor_pointer()
                        .hover(|s| s.opacity(0.82))
                        .active(|s| s.opacity(0.67))
                        .on_click(cx.listener(move |v, _, _, cx| v.choose_dialog(id, i, cx)))
                });
            #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
            let btn = btn.when(i == 1, |s| {
                let second = c.second.clone();
                s.child(
                    gpui::canvas(|_, _, _| (), move |b, _, _, _| second.set(Some(b.center())))
                        .absolute()
                        .inset_0(),
                )
            });
            buttons = buttons.child(btn);
        }
        full += 8. + action_h;
        body = body.child(buttons);
        let failed = c.status == Status::Failed;
        let foot = if failed {
            if zh {
                "终端选择未确认，请核对当前选项。"
            } else {
                "Choice unconfirmed. Check the terminal."
            }
        } else {
            note(d.kind, zh)
        };
        if !foot.is_empty() {
            full += 8. + text_height(foot, 10.5, 14., available, false, w);
            body = body.child(
                div()
                    .flex_shrink_0()
                    .text_size(px(10.5))
                    .line_height(px(14.))
                    .text_color(if failed { red } else { p.tertiary() })
                    .child(foot),
            );
        }
        let visible = full.min((f32::from(w.viewport_size().height) - occupied - 215.).max(86.));
        let card = div()
            .relative()
            .w(px(width))
            .h(px(visible + 26.))
            .mb(px(8.))
            .pl(px(18.))
            .pr(px(14.))
            .py(px(12.))
            .bg(p.raised())
            .border_1()
            .border_color(amber.opacity(0.45))
            .rounded(px(12.))
            .shadow(vec![gpui::BoxShadow {
                color: hsla(0., 0., 0., if theme.dark { 0.3 } else { 0.06 }),
                offset: gpui::point(px(0.), px(2.)),
                blur_radius: px(10.),
                spread_radius: px(0.),
            }])
            .child(
                div()
                    .absolute()
                    .left(px(8.))
                    .top(px(10.))
                    .bottom(px(10.))
                    .w(px(3.))
                    .rounded_full()
                    .bg(amber),
            )
            .child(body.h(px(visible)));
        (visible + 34., Some(card.into_any_element()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn terminal_text_preserves_commands_and_only_links_web_addresses() {
        let text = "**git status** C:/repo\nhttps://example.org/releases.";
        let piece = markdown::Piece::dialog(text);
        assert_eq!(piece.text, text);
        assert_eq!(piece.links.len(), 1);
        assert_eq!(
            &text[piece.links[0].0.clone()],
            "https://example.org/releases"
        );
    }
    #[test]
    fn update_emphasizes_skip_and_keeps_the_original_command() {
        let menu=Dialog::detect("codex","Update available!\n› 1. Update now (npm install)\n  2. Skip\n  3. Skip until next version").unwrap();
        assert_eq!(
            button(&menu, 0, false),
            ("Update now (npm install)".to_owned(), false, false)
        );
        assert!(button(&menu, 1, true).1);
        assert!(!button(&menu, 2, true).1);
    }
}
