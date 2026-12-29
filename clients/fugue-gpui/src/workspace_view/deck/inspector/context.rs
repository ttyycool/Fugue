//! Worktree context below the composer. The label can be shortened
//! for display, but copying always uses this pane's original directory.
use super::*;
pub(in crate::workspace_view::deck) const HEIGHT: f32 = 26.;

pub(super) fn git_interval(cost: Duration) -> Duration {
    Duration::from_millis(2500).max(cost.saturating_mul(12))
}
fn branch<'a>(git: Option<&'a Changes>, fallback: Option<&'a str>) -> Option<&'a str> {
    git.filter(|s| s.repo)
        .map(|s| s.branch.trim())
        .filter(|s| !matches!(*s, "" | "HEAD" | "HEAD (no branch)"))
        .or_else(|| fallback.map(str::trim).filter(|s| !s.is_empty()))
}

pub(in crate::workspace_view::deck) fn strip(width: f32, p: Palette) -> gpui::Div {
    div()
        .w(px(width))
        .h(px(HEIGHT))
        .pt(px(8.))
        .px(px(8.))
        .flex()
        .items_center()
        .gap(px(10.))
        .whitespace_nowrap()
        .text_size(px(11.))
        .line_height(px(16.))
        .text_color(p.tertiary())
}
#[derive(Clone, Copy)]
enum Icon {
    Local,
    Remote,
    Branch,
}
fn icon(kind: Icon, color: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let mut path = gpui::PathBuilder::stroke(px(1.));
            let mut line = |pts: &[(f32, f32)]| {
                let p = |(x, y): (f32, f32)| b.origin + gpui::point(px(x), px(y));
                path.move_to(p(pts[0]));
                for &pt in &pts[1..] {
                    path.line_to(p(pt));
                }
            };
            match kind {
                Icon::Branch => {
                    line(&[(3., 3.5), (3., 8.5)]);
                    line(&[
                        (3., 7.),
                        (3.6, 6.),
                        (4.6, 5.5),
                        (7., 5.5),
                        (8.2, 5.),
                        (9., 3.5),
                    ]);
                    for (x, y) in [(3., 2.3), (9., 2.3), (3., 9.8)] {
                        let pts: Vec<_> = (0..=12)
                            .map(|i| {
                                let a = i as f32 * std::f32::consts::TAU / 12.;
                                (x + 1.25 * a.cos(), y + 1.25 * a.sin())
                            })
                            .collect();
                        line(&pts);
                    }
                }
                Icon::Local => {
                    line(&[(1.5, 9.), (1.5, 2.5), (10.5, 2.5), (10.5, 9.)]);
                    line(&[(0., 9.5), (12., 9.5)]);
                }
                Icon::Remote => {
                    for y in [1.5, 6.5] {
                        line(&[(1., y), (11., y), (11., y + 3.5), (1., y + 3.5), (1., y)]);
                        line(&[(2.5, y + 1.75), (4., y + 1.75)]);
                    }
                }
            }
            if let Ok(path) = path.build() {
                w.paint_path(path, color);
            }
        },
    )
    .size(px(12.))
    .flex_shrink_0()
}
pub(in crate::workspace_view::deck) fn host_icon(remote: bool, color: Hsla) -> impl IntoElement {
    icon(if remote { Icon::Remote } else { Icon::Local }, color)
}
pub(in crate::workspace_view::deck) fn host_label(
    remote: bool,
    label: String,
    width: f32,
    color: Hsla,
) -> gpui::Div {
    div()
        .flex()
        .items_center()
        .gap(px(4.))
        .min_w_0()
        .max_w(px(width))
        .text_color(color)
        .child(host_icon(remote, color))
        .child(div().min_w_0().truncate().child(label))
}
pub(in crate::workspace_view::deck) fn path_label(w: &Window, display: &str, width: f32) -> String {
    let mut font = w.text_style().font();
    font.family = "Consolas".into();
    caption::middle_with_font(w, display, 11., width.max(12.), font)
}
fn text_width(w: &Window, text: &str) -> f32 {
    let run = gpui::TextRun {
        len: text.len(),
        font: w.text_style().font(),
        color: gpui::black(),
        background_color: None,
        underline: None,
        strikethrough: None,
    };
    w.text_system()
        .shape_line(text.to_owned().into(), px(11.), &[run], None)
        .width
        .into()
}
impl Agents {
    pub(in crate::workspace_view::deck) fn show_host_label(&self, cx: &App) -> bool {
        self.current().is_some_and(|r| {
            r.key.host.is_some()
                || r.window.read(cx).is_ok_and(|v| {
                    !v.remote_hosts.is_empty()
                        || v.sessions.iter().any(|s| s.remote_host_id.is_some())
                })
        })
    }
    fn context_host(&self, cx: &App) -> Option<String> {
        if !self.show_host_label(cx) {
            return None;
        }
        let r = self.current()?;
        if let Some(id) = r.key.host {
            let v = r.window.read(cx).ok()?;
            return v
                .remote_hosts
                .iter()
                .find(|h| h.record.id == id)
                .map(|h| h.record.label.clone())
                .or_else(|| {
                    v.sessions
                        .iter()
                        .find(|s| s.remote_host_id == Some(id))
                        .and_then(|s| s.remote_host_name.clone())
                });
        }
        let local = if self.language.is_chinese() {
            "本机 Windows"
        } else {
            "Local Windows"
        };
        let s = &self.thread.snapshot;
        Some(if s.hosted.is_some() && !s.name.is_empty() {
            format!("{local} · {}", s.name)
        } else {
            local.to_owned()
        })
    }
    fn context_control(&self, branch: bool, p: Palette) -> gpui::Stateful<gpui::Div> {
        let button = div()
            .id(if branch {
                "thread-branch"
            } else {
                "thread-directory"
            })
            .relative()
            .h(px(18.))
            .flex()
            .items_center()
            .gap(px(5.))
            .min_w_0()
            .text_color(p.tertiary())
            .hover(move |s| s.text_color(p.ink));
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        let button = {
            let record = self.inspector.data.context_bounds[branch as usize].clone();
            button.child(
                gpui::canvas(|_, _, _| (), move |b, _, _, _| record.set(Some(b)))
                    .absolute()
                    .inset_0(),
            )
        };
        button
    }
    pub(in crate::workspace_view::deck) fn thread_footer(
        &self,
        width: f32,
        p: Palette,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let row = self.current()?;
        let key = row.key;
        let data = &self.inspector.data;
        if !data.pane.ptr_eq(&row.pane) {
            return None;
        }
        let host = self.context_host(cx);
        let cwd = &data.cwd;
        let git = data.git.as_ref();
        let name = branch(git, self.thread.snapshot.git_branch.as_deref());
        if cwd.is_empty() && name.is_none() && host.is_none() {
            return None;
        }
        let mut footer = strip(width, p);
        let mut remaining = width - 16.;
        if let Some(host) = host {
            let size = (text_width(w, &host) + 18.).min(width * 0.26);
            remaining -= size + 10.;
            footer = footer.child(host_label(key.host.is_some(), host, size, p.tertiary()));
        }
        let (a, d) = git.map(Changes::totals).unwrap_or_default();
        let stat_width = [a, d]
            .into_iter()
            .filter(|n| *n > 0)
            .map(|n| 6. * (1 + n.to_string().len()) as f32 + 4.)
            .sum::<f32>();
        let branch_width = name.map_or(0., |s| {
            (text_width(w, s) + 24. + stat_width).min((remaining * 0.48).max(stat_width + 38.))
        });
        if !cwd.is_empty() {
            let label = path_label(w, &row.directory, remaining - branch_width - 20.);
            let theme = self.theme;
            let tip: SharedString = if self.language.is_chinese() {
                format!("点击复制：{cwd}")
            } else {
                format!("Click to copy: {cwd}")
            }
            .into();
            let original = cwd.clone();
            footer = footer.child(
                self.context_control(false, p)
                    .font_family("Consolas")
                    .child(div().truncate().child(label))
                    // Leaving the pointer on the path after a click must not
                    // let the hover hint cover the copy confirmation.
                    .when(self.inspector.toast.is_none(), |s| {
                        s.tooltip(move |_, cx| update_notice::detail(tip.clone(), theme, cx))
                    })
                    .on_click(cx.listener(move |v, _, _, cx| {
                        if v.selection == Some(key) && v.inspector.data.cwd == original {
                            v.copy_preview(
                                gpui::ClipboardItem::new_string(original.clone()),
                                Copied::Directory,
                                cx,
                            );
                        }
                    })),
            );
        }
        footer = footer.child(div().flex_1());
        if let Some(name) = name {
            let colors = colors(self.theme.dark);
            let mut button = self
                .context_control(true, p)
                .max_w(px(branch_width))
                .child(icon(Icon::Branch, p.tertiary()))
                .child(div().min_w_0().truncate().child(name.to_owned()));
            if a + d > 0 {
                button = button.child(
                    div()
                        .flex()
                        .flex_shrink_0()
                        .gap(px(3.))
                        .font_family("Consolas")
                        .font_weight(FontWeight::MEDIUM)
                        .text_size(px(10.5))
                        .when(a > 0, |s| {
                            s.child(div().text_color(colors.green).child(format!("+{a}")))
                        })
                        .when(d > 0, |s| {
                            s.child(div().text_color(colors.red).child(format!("-{d}")))
                        }),
                );
            }
            footer = footer.child(button.on_click(cx.listener(move |v, _, _, cx| {
                if v.selection != Some(key) {
                    return;
                }
                if !v.inspector.visible {
                    v.toggle_inspector(cx);
                }
                v.choose_tab(Tab::Changes, cx);
            })));
        }
        Some(footer.into_any_element())
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn context_sample(
        &self,
        branch_button: bool,
    ) -> Option<(f32, f32, String, usize, usize)> {
        let data = &self.inspector.data;
        let point = data.context_bounds[branch_button as usize].get()?.center();
        let g = data.git.as_ref()?;
        let (a, d) = g.totals();
        Some((
            point.x.into(),
            point.y.into(),
            if branch_button {
                g.branch.clone()
            } else {
                data.cwd.clone()
            },
            a,
            d,
        ))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn branch_prefers_a_live_worktree_and_hides_detached_head() {
        let mut g = Changes {
            repo: true,
            branch: "topic/changes".into(),
            ..Default::default()
        };
        assert_eq!(branch(Some(&g), Some("main")), Some("topic/changes"));
        g.branch = "HEAD (no branch)".into();
        assert_eq!(branch(Some(&g), None), None);
        g.branch = "HEAD".into();
        assert_eq!(branch(Some(&g), Some("main")), Some("main"));
        assert_eq!(branch(None, Some(" ")), None);
    }
    #[test]
    fn slow_repositories_back_off_without_delaying_the_initial_query() {
        assert_eq!(git_interval(Duration::ZERO), Duration::from_millis(2500));
        assert_eq!(
            git_interval(Duration::from_millis(700)),
            Duration::from_millis(8400)
        );
    }
}
