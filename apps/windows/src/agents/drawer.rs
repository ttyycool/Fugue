//! Agents' bottom terminal mirrors the selected pane. The command line and
//! micro keys never write through the conversation editor.
use super::composer::Draft;
use super::*;

const KEYS: [(&str, &str); 7] = [
    ("Esc", "\x1b"),
    ("Tab", "\t"),
    ("Ctrl+C", "\x03"),
    ("Ctrl+D", "\x04"),
    ("↑", "\x1b[A"),
    ("↓", "\x1b[B"),
    ("↵", "\r"),
];

#[derive(Default)]
pub(super) struct Drawer {
    pub shown: bool,
    pub editing: bool,
    pub command: Draft,
    pub(super) output: conversation::Timeline,
    pane: Weak<TerminalPane>,
    epoch: u64,
    failed: bool,
    blink: settings_line::CaretTimer,
    scroll: ScrollHandle,
    transition: Option<(Instant, f32)>,
    pub(super) height: f32,
}

// Match Swift String.count. Recoloring or overwriting a progress line
// must not steal scroll position from someone reading earlier output.
fn output_length_changed(old: &str, new: &str) -> bool {
    use unicode_segmentation::UnicodeSegmentation;
    if old.is_ascii() && new.is_ascii() {
        old.len() != new.len()
    } else {
        old.graphemes(true).count() != new.graphemes(true).count()
    }
}

fn drawer_target(shown: bool, full: bool, preferred: f32, space: f32) -> f32 {
    if full {
        space
    } else if shown {
        preferred
            .clamp(140., 480.)
            .min((space - GRIP - 40.).max(140.))
            .min(space)
    } else {
        0.
    }
}

impl Drawer {
    pub fn bind(&mut self, pane: Option<&Arc<TerminalPane>>) {
        let weak = pane.map(Arc::downgrade).unwrap_or_default();
        let epoch = pane.map(|p| p.input_epoch()).unwrap_or(0);
        self.epoch = epoch;
        if !self.pane.ptr_eq(&weak) {
            self.blur();
            self.command = Draft::filter();
            self.pane = weak;
            self.failed = false;
            self.output = Default::default();
            self.scroll = ScrollHandle::new();
        }
    }
    pub(super) fn refresh(&mut self, old: &str, new: &str) {
        if old == new {
            return;
        }
        self.output.plain_buffer(new);
        if output_length_changed(old, new) {
            self.scroll.scroll_to_bottom();
        }
    }
    pub fn blur(&mut self) {
        self.output.clear();
        self.blur_input();
    }
    pub(super) fn blur_input(&mut self) {
        self.command.line.blur();
        self.command.line.release();
        self.editing = false;
        self.blink.stop();
    }
    fn animate(&mut self) {
        self.transition = Some((Instant::now(), self.height));
    }
    pub fn moved(&mut self, e: &MouseMoveEvent) -> bool {
        self.editing && self.command.line.drag(&self.command.text, e)
    }
    pub fn release(&mut self) {
        self.output.release();
        self.command.line.release();
    }
}

impl Agents {
    pub(super) fn set_terminal(&mut self, full: bool, shown: bool, cx: &mut Context<Self>) {
        if full {
            self.thread.opening.buffer.clear();
        }
        self.finish_resize();
        if (shown || full) && !(self.drawer.shown || self.terminal) {
            self.drawer.scroll.scroll_to_bottom();
        }
        self.terminal = full;
        self.drawer.shown = shown;
        if !full && !shown {
            self.drawer.blur();
        }
        self.drawer.animate();
        cx.notify();
    }

    fn direct_input(&mut self, bytes: &[u8], cx: &mut Context<Self>) -> bool {
        let pane = self
            .current()
            .filter(|r| r.pane.ptr_eq(&self.drawer.pane))
            .and_then(|r| r.pane.upgrade());
        let ok = pane.is_some_and(|p| {
            let ok = p.agents_input(self.drawer.epoch, bytes);
            self.drawer.epoch = p.input_epoch();
            ok
        });
        self.drawer.failed = !ok;
        cx.notify();
        ok
    }
    pub(super) fn drawer_key(
        &mut self,
        e: &KeyDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let k = &e.keystroke;
        if k.modifiers.control && k.key == "j" && !k.modifiers.alt && !k.modifiers.shift {
            if !e.is_held && self.selection.is_some() {
                self.set_terminal(self.terminal, !self.drawer.shown, cx);
                self.read_current(cx);
            }
        } else if !self.drawer.editing {
            if !(self.drawer.shown || self.terminal)
                || self.composer.focused
                || self.inspector.editing
                || !k.modifiers.control
                || k.modifiers.alt
                || k.modifiers.shift
            {
                return false;
            }
            // Only the explicit Ctrl+C keycap writes an interrupt to the PTY.
            let handled = match k.key.as_str() {
                "a" => self.drawer.output.select_message(),
                "c" => self.drawer.output.copy_selection(cx),
                _ => false,
            };
            if !handled {
                return false;
            }
        } else {
            #[cfg(windows)]
            crate::terminal::ime::finish_if_ended(self, w, cx);
            let d = &mut self.drawer.command;
            if d.line.composition_id().is_some() {
                return true;
            }
            match k.key.as_str() {
                "l" if k.modifiers.control => {
                    self.drawer.blur();
                    return false;
                }
                "w" | "b" | "d" if k.modifiers.control => return false,
                "escape" => self.drawer.blur(),
                "enter" => {
                    if !e.is_held && !d.text.trim().is_empty() {
                        let mut cmd = d.text.clone();
                        // Only the explicit keycaps can send control characters.
                        if cmd.chars().any(char::is_control) {
                            self.drawer.failed = true;
                        } else {
                            cmd.push('\r');
                            if self.direct_input(cmd.as_bytes(), cx) {
                                self.drawer.command = Draft::filter();
                            }
                        }
                    }
                }
                _ => {
                    if d.line.key(&mut d.text, k, false, cx).is_none() {
                        return true;
                    }
                    self.drawer.failed = false;
                }
            }
        }
        cx.notify();
        cx.stop_propagation();
        true
    }
    fn output(&self, p: Palette, cx: &mut Context<Self>) -> gpui::AnyElement {
        let dark = self.theme.dark;
        let empty = self.screen.text.is_empty();
        let display = div()
            .id("agents-screen")
            .size_full()
            .overflow_y_scroll()
            .track_scroll(&self.drawer.scroll)
            .font_family("Consolas")
            .text_size(px(12.))
            .line_height(px(17.))
            .bg(rgb(if dark { 0x090a0c } else { 0xf9fafb }))
            .text_color(rgb(if dark { 0xe5e7eb } else { 0x181a20 }));
        let body = div().w_full().px(px(14.)).py(px(12.)).flex_shrink_0();
        let output = display
            .child(if empty {
                body.text_color(p.tertiary())
                    .child(if self.language.is_chinese() {
                        "等待终端输出…"
                    } else {
                        "Waiting for terminal output…"
                    })
            } else {
                body.child(self.drawer_detail(p, cx))
            });
        div().relative().size_full().child(output)
            .child(Self::rail(&self.drawer.scroll, RailAxis::Vertical, p, cx))
            .into_any_element()
    }

    pub(super) fn draw_terminal(
        &mut self,
        left: f32,
        right: f32,
        bottom: f32,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> (f32, Option<gpui::AnyElement>) {
        let Some(owner) = self.selection.filter(|_| self.pending_tab().is_none()) else {
            return (0., None);
        };
        let space = (f32::from(w.viewport_size().height) - bottom - 44.).max(0.);
        let full = self.terminal;
        let drawer = &mut self.drawer;
        let target = drawer_target(drawer.shown, full, self.inspector.bottom, space);
        drawer.height = target;
        if let Some((time, from)) = drawer.transition {
            let dt = time.elapsed().as_secs_f32();
            if dt < 0.16 && self.motion != Motion::Off && !crate::config::reduce_motion() {
                drawer.height = from + (target - from) * Motion::ease_in_out(dt / 0.16);
                w.request_animation_frame();
            } else {
                drawer.transition = None;
            }
        }
        let height = drawer.height.min(space);
        if height < 0.1 {
            return (0., None);
        }
        drawer.output.plain_buffer(&self.screen.text);
        let editing = drawer.editing;
        let d = &drawer.command;
        let next = if editing && w.is_window_active() {
            d.line.caret_phase().1
        } else {
            None
        };
        drawer.blink.schedule(next, cx);
        let dark = self.theme.dark;
        let zh = self.language.is_chinese();
        let border = p.card_border();
        let red = Hsla::from(rgb(if dark { 0xf87171 } else { 0xdc2626 }));
        let mut theme = self.theme;
        theme.foreground = p.ink;
        theme.secondary = p.tertiary();
        theme.accent_solid = p.accent();
        let hint = if zh {
            "向终端直发命令或按键…"
        } else {
            "Send a command or key to the terminal…"
        };
        let focus = self.focus.clone();
        let entity = cx.entity();
        let input = div()
            .id("agents-direct")
            .h(px(26.))
            .min_w_0()
            .flex_1()
            .flex()
            .items_center()
            .cursor_text()
            .px(px(9.))
            .gap(px(6.))
            .rounded(px(6.))
            .border_1()
            .border_color(if drawer.failed { red } else { border })
            .bg(p.card())
            .child(div().font_weight(FontWeight::BOLD).text_color(p.tertiary()).child("$"))
            .child(
                div()
                    .relative()
                    .flex_1()
                    .min_w_0()
                    .h_full()
                    .overflow_hidden()
                    .child(
                        d.line
                            .field(&d.text, hint, editing, false, false, 11.5, theme),
                    )
                    .when(editing, |s| {
                        s.child(
                            gpui::canvas(
                                |_, _, _| (),
                                move |b, _, w, cx| {
                                    w.handle_input(&focus, ElementInputHandler::new(b, entity), cx);
                                },
                            )
                            .absolute()
                            .inset_0(),
                        )
                    }),
            )
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|v, e: &MouseDownEvent, w, cx| {
                    v.inspector.blur();
                    v.composer.blur();
                    v.focus.focus(w);
                    v.drawer.output.clear();
                    v.drawer.editing = true;
                    let d = &mut v.drawer.command;
                    d.line.down(&d.text, e);
                    cx.notify();
                }),
            );
        let compact = f32::from(w.viewport_size().width) - left - right < 460.;
        let mut keys = div()
            .flex()
            .items_center()
            .gap(px(if compact { 2. } else { 4. }))
            .flex_shrink_0();
        for (i, (label, seq)) in KEYS.iter().copied().enumerate() {
            keys = keys.child(
                div()
                    .id(("agents-quick-key", i))
                    .h(px(22.))
                    .flex()
                    .items_center()
                    .justify_center()
                    .text_size(px(10.5))
                    .font_weight(FontWeight::MEDIUM)
                    .px(px(if compact { 3. } else { 7. }))
                    .rounded(px(5.))
                    .border_1()
                    .border_color(border)
                    .bg(p.pill())
                    .text_color(if label == "Ctrl+C" { red } else { p.muted })
                    .hover(move |s| s.bg(p.selected))
                    .active(move |s| s.bg(p.muted.opacity(0.24)))
                    .child(label)
                    .on_click(cx.listener(move |v, _, _, cx| {
                        if v.selection == Some(owner) && (v.drawer.shown || v.terminal) {
                            v.direct_input(seq.as_bytes(), cx);
                        }
                    })),
            );
        }
        let footer = div()
            .w_full()
            .h(px(41.))
            .flex_shrink_0()
            .flex()
            .items_center()
            .gap(px(8.))
            .px(px(12.))
            .bg(p.sidebar)
            .border_t_1()
            .border_color(border)
            .font_family("Consolas")
            .text_size(px(11.5))
            .child(input)
            .child(keys);
        let program = drawer
            .pane
            .upgrade()
            .and_then(|p| p.program_name.lock().ok().map(|s| s.clone()))
            .unwrap_or_default();
        let button = move |id: &'static str, help: &'static str| {
            div()
                .id(id)
                .deck_help(help)
                .flex()
                .items_center()
                .justify_center()
                .flex_shrink_0()
                .size(px(24.))
                .rounded(px(5.))
                .hover(move |s| s.bg(p.hover))
                .active(move |s| s.bg(p.selected))
        };
        let copy = if zh { "复制终端纯文本输出" } else { "Copy plain terminal output" };
        let zoom = match (full, zh) {
            (true, true) => "还原为对话分栏视图",
            (true, false) => "Restore split view",
            (false, true) => "全屏展开终端视图",
            (false, false) => "Expand terminal",
        };
        let close = if zh { "收起终端抽屉 (Ctrl+J)" } else { "Hide terminal drawer (Ctrl+J)" };
        let header = div()
            .w_full()
            .h(px(34.))
            .flex_shrink_0()
            .px(px(12.))
            .bg(p.sidebar)
            .border_b_1()
            .border_color(border)
            .flex()
            .items_center()
            .gap(px(8.))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .child(crate::chrome::pane_symbol(">_", p.muted))
                    .child(
                        div()
                            .text_size(px(11.5))
                            .font_weight(FontWeight::SEMIBOLD)
                            .child("Terminal"),
                    ),
            )
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .overflow_hidden()
                    .when(drawer.failed, |s| {
                        s.text_color(red).text_size(px(11.)).child(if zh {
                            "未发送"
                        } else {
                            "Not sent"
                        })
                    })
                    .when(!drawer.failed && !program.is_empty(), |s| {
                        s.child(
                            div()
                                .truncate()
                                .text_color(p.tertiary())
                                .font_family("Consolas")
                                .text_size(px(10.5))
                                .line_height(px(13.))
                                .py(px(1.5))
                                .bg(p.pill())
                                .rounded_full()
                                .px(px(6.))
                                .child(program),
                        )
                    }),
            )
            .child(
                button("agents-copy-output", copy)
                    .child(about::copy_symbol(false, p.muted))
                    .on_click(cx.listener(|v, _, _, cx| {
                        v.copy_preview(
                            gpui::ClipboardItem::new_string(v.screen.text.clone()),
                            inspector::Copied::Terminal,
                            cx,
                        );
                    })),
            )
            .child(
                button("agents-maximize-terminal", zoom)
                    .child(crate::chrome::toolbar::sized_glyph(
                        if full { "restore-pane" } else { "zoom-pane" },
                        p.muted,
                        false,
                        14.,
                    ))
                    .on_click(cx.listener(|v, _, _, cx| v.set_terminal(!v.terminal, true, cx))),
            )
            .child(
                button("agents-close-terminal", close)
                    .child(crate::chrome::toolbar::sized_glyph(
                        "close-pane",
                        p.muted,
                        false,
                        14.,
                    ))
                    .on_click(cx.listener(|v, _, _, cx| v.set_terminal(false, false, cx))),
            );
        // The input, header and keycaps share one terminal identity. A
        // release after switching tabs must not complete the old press.
        let body = div()
            .id(gpui::SharedString::from(format!("agents-terminal-{owner:?}")))
            .absolute()
            .bottom(px(bottom))
            .left(px(left))
            .right(px(right))
            .h(px(height))
            .overflow_hidden()
            .bg(p.sidebar)
            .flex()
            .flex_col()
            .child(header)
            .child(
                div()
                    .min_h_0()
                    .flex_1()
                    .overflow_hidden()
                    .child(self.output(p, cx))
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(|v, _, _, cx| {
                            v.composer.blur();
                            v.drawer.blur();
                            v.inspector.blur();
                            cx.notify();
                        }),
                    ),
            )
            .child(footer);
        let gap = if full {
            0.
        } else {
            (space - height).clamp(0., GRIP).min(height)
        };
        let layer = div().absolute().inset_0().child(body).when(
            !full && self.drawer.shown && self.drawer.transition.is_none() && gap == GRIP,
            |s| {
                s.child(
                    self.splitter(Edge::Terminal, height, p, cx)
                        .left(px(left))
                        .right(px(right))
                        .bottom(px(bottom + height)),
                )
            },
        );
        (height + gap, Some(transition::layer(layer, self.drawer.shown || full)))
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn terminal_state(&self) -> (bool, f32, String) {
        (
            self.drawer.shown,
            self.drawer.height,
            self.drawer.command.text.clone(),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn scrolling_follows_new_output_but_not_equal_length_repaints() {
        assert!(output_length_changed("Ready", "Ready\nnext"));
        assert!(output_length_changed("就绪", ""));
        assert!(!output_length_changed("10%", "25%"));
        assert!(!output_length_changed("A🙂", "好e\u{301}"));
        assert!(!output_length_changed("👩‍💻", "💻"));
    }

    #[test]
    fn drawer_limits_keep_the_conversation_visible() {
        assert_eq!(drawer_target(false, false, 236., 692.), 0.);
        assert_eq!(drawer_target(true, false, 236., 692.), 236.);
        assert_eq!(drawer_target(true, false, 520., 692.), 480.);
        assert_eq!(drawer_target(true, false, 480., 275.), 228.);
        assert_eq!(drawer_target(true, true, 236., 692.), 692.);
    }
    #[test]
    fn micro_keys_send_terminal_sequences() {
        assert_eq!(
            KEYS.map(|(_, seq)| seq),
            ["\x1b", "\t", "\x03", "\x04", "\x1b[A", "\x1b[B", "\r"]
        );
    }
}
