//! Clipboard actions target the pane which received the gesture.
use super::*;
use crate::terminal::remote_attachment::{self, UploadError};
use std::sync::Weak;
use std::time::Instant;
use unicode_segmentation::UnicodeSegmentation;

mod review;
#[cfg(windows)]
pub(super) mod drop_target;

pub(super) struct Request {
    target: Weak<TerminalPane>,
    text: String,
    review: review::Review,
    confirm: bool,
    buttons: settings_switch::Buttons,
    started: Instant,
}
impl Request {
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(super) fn confirm_held(&self) -> bool {
        self.buttons.held("paste-confirm") == Some(true)
    }

    pub(super) fn release(&mut self) {
        self.buttons.cancel();
        self.review.release();
    }
    fn destination(&self, workspace: &FugueWorkspace) -> Option<Arc<TerminalPane>> {
        if workspace.close_prompt.is_some() || workspace.workspace_host.is_some()
            || workspace.path_panel.is_some() || workspace.footer.popup.is_some()
            || workspace.panel_open() || workspace.filter_focused
            || !matches!(workspace.overlay, ActiveOverlay::None)
        {
            return None;
        }
        let pane = workspace.focused_pane()?;
        let tab = workspace.active_session()?.active_tab()?;
        (self.target.ptr_eq(&Arc::downgrade(&pane))
            && tab.presents_pane(pane.id)
            && pane.accepts_input()).then_some(pane)
    }
}

// Retain only the bounded preview while the sheet withdraws. No paste
// payload, target or button gesture survives a decision.
pub(super) struct Dismissal {
    owner: Uuid,
    review: review::Review,
    confirm: bool,
    started: Instant,
    from: f32,
}

fn sheet_progress(seconds: f32) -> f32 {
    1. - (1. - (seconds / 0.16).clamp(0., 1.)).powi(3)
}

fn preview(text: &str) -> String {
    text.graphemes(true)
        .take(4096)
        .collect::<String>()
        .replace("\r\n", "\n")
        .replace('\r', "\n")
        .replace('\x1b', "␛")
}

/// Quote each path separately and leave a space for the next argument.
/// The Windows client normally starts PowerShell, while remote sessions can
/// run POSIX shells. A malformed item rejects the entire drop.
pub(super) fn dropped_paths(paths: &[std::path::PathBuf], program: &str) -> Option<String> {
    let program = program.rsplit(['\\', '/']).next()?.to_ascii_lowercase();
    let program = program.trim_end_matches(".exe");
    let mut text = String::new();
    for path in paths {
        let s = path.to_str()?;
        if !path.is_absolute() || s.chars().any(char::is_control) {
            return None;
        }
        match program {
            "powershell" | "pwsh" => {
                // Curly quotes also delimit PowerShell strings.
                if s.contains(['‘', '’', '‚', '‛']) {
                    return None;
                }
                text.push('\'');
                text.push_str(&s.replace('\'', "''"));
                text.push('\'');
            }
            "cmd" => {
                if s.contains(['"', '%', '!']) {
                    return None;
                }
                text.push('"');
                text.push_str(s);
                text.push('"');
            }
            _ => {
                text.push('\'');
                text.push_str(&s.replace('\'', "'\\''"));
                text.push('\'');
            }
        }
        text.push(' ');
    }
    (!text.is_empty()).then_some(text)
}

/// The picture of a clipboard entry without text.
fn picture(item: &ClipboardItem) -> Option<gpui::Image> {
    if item.text().is_some_and(|text| !text.is_empty()) {
        return None;
    }
    item.entries().iter().find_map(|entry| match entry {
        gpui::ClipboardEntry::Image(image) => Some(image.clone()),
        _ => None,
    })
}

/// A picture as PNG, which every agent reads; Windows puts bitmaps on the clipboard.
fn png(image: gpui::Image) -> Option<Vec<u8>> {
    if image.format() == gpui::ImageFormat::Png {
        return Some(image.bytes().to_vec());
    }
    let mut out = std::io::Cursor::new(Vec::new());
    let decoded = image::load_from_memory(image.bytes()).ok()?;
    decoded.write_to(&mut out, image::ImageFormat::Png).ok()?;
    Some(out.into_inner())
}

impl FugueWorkspace {
    pub(super) fn clipboard_text(&self, cx: &gpui::App) -> Option<String> {
        #[cfg(feature = "visual-tests")]
        if std::env::var_os("FUGUE_GPUI_CAPTURE").is_some() {
            return self.fixture_copy.clone().filter(|s| !s.is_empty());
        }
        cx.read_from_clipboard()?.text().filter(|s| !s.is_empty())
    }
    pub(super) fn copy_text(&mut self, text: String, cx: &mut Context<Self>) {
        #[cfg(feature = "visual-tests")]
        if std::env::var_os("FUGUE_GPUI_CAPTURE").is_some() {
            self.fixture_copy = Some(text);
            return;
        }
        cx.write_to_clipboard(ClipboardItem::new_string(text));
    }
    pub(super) fn paste_clipboard(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.paste_prompt.is_some() || self.close_prompt.is_some() || self.footer.popup.is_some() {
            return;
        }
        let Some(text) = self.clipboard_text(cx) else {
            self.paste_remote_picture(window, cx);
            return;
        };
        if self.panel_open() || self.filter_editing() || !matches!(self.overlay, ActiveOverlay::None) {
            self.insert_committed_text(&text);
            cx.notify();
            return;
        }
        if !self.prepare_terminal_input(window, cx) {
            return;
        }
        let Some(pane) = self.focused_pane().filter(|p| p.accepts_input()) else {
            return;
        };
        // CF_UNICODETEXT uses CRLF. Convert once before Ghostty's LF-to-CR step.
        let text = if text.contains("\r\n") {
            text.replace("\r\n", "\n")
        } else {
            text
        };
        self.request_paste(pane, text, window, cx);
    }
    /// A picture alone on the clipboard, for a terminal on a remote host: its
    /// server keeps the picture and its path there is pasted, which the agents
    /// take as the picture. False when this is not such a paste.
    pub(super) fn paste_remote_picture(&mut self, window: &mut Window, cx: &mut Context<Self>) -> bool {
        if self.paste_prompt.is_some() || self.close_prompt.is_some() || self.footer.popup.is_some()
            || self.panel_open() || self.filter_editing() || !matches!(self.overlay, ActiveOverlay::None)
        {
            return false;
        }
        let Some((pane, client)) = self.focused_pane().filter(|p| p.accepts_input())
            .and_then(|pane| Some((pane.clone(), pane.remote_client()?)))
        else {
            return false;
        };
        let Some(image) = cx.read_from_clipboard().and_then(|item| picture(&item)) else {
            return false;
        };
        if !self.prepare_terminal_input(window, cx) {
            return true;
        }
        let job = crate::remote::runtime().spawn_blocking(move || {
            let bytes = png(image).ok_or(UploadError::Failed)?;
            remote_attachment::upload(&client, "pasted.png", &bytes)
        });
        cx.spawn(async move |view, cx| {
            let sent = job.await.unwrap_or(Err(UploadError::Failed));
            let _ = view.update(cx, |v, cx| {
                match sent {
                    Ok(path) => v.deliver_paste(&pane, &path, false),
                    Err(error) => {
                        let text = error.message(v.prefs.language.is_chinese());
                        v.status_toast = Some((text.into(), Instant::now()));
                    }
                }
                cx.notify();
            });
        })
        .detach();
        true
    }

    // OLE uses screen coordinates while the source window owns the pointer.
    // Mirror GPUI occlusion in the same frame as each interactive surface.
    pub(super) fn block_terminal_drop<E: gpui::ParentElement>(&self, element: E) -> E {
        #[cfg(windows)]
        let element = element.child(self.native_drop.measure(drop_target::Area::Obscured));
        element
    }

    fn accepts_terminal_drop(&self) -> bool {
        self.accepts_pane_header() && self.footer.popup.is_none()
    }

    pub(super) fn drop_pane(&self, id: Uuid, position: Point<Pixels>) -> Option<Arc<TerminalPane>> {
        if !self.accepts_terminal_drop()
            || self.find_bars.get(&id).is_some_and(|b| b.bounds.get().contains(&position))
        {
            return None;
        }
        let session = self.active_session()?;
        session.active_tab()?.presents_pane(id).then_some(())?;
        session.panes.get(&id).filter(|p| p.accepts_input()).cloned()
    }

    pub(super) fn drop_paths(
        &mut self,
        id: Uuid,
        paths: &[std::path::PathBuf],
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(pane) = self.drop_pane(id, window.mouse_position()) else {
            return;
        };
        let Some(text) = dropped_paths(paths, &pane.program_name.lock().unwrap()) else {
            return;
        };
        self.drop_into_terminal(pane, text, window, cx);
    }

    fn drop_into_terminal(
        &mut self,
        pane: Arc<TerminalPane>,
        text: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let id = pane.id;
        let Some(tab) = self.active_session_mut().and_then(|s| s.active_tab_mut())
            .filter(|t| t.presents_pane(id))
        else {
            return false;
        };
        tab.focus(id);
        self.focus_handle.focus(window);
        self.filter_focused = false;
        self.blur_find();
        self.reported_left = None;
        self.auxiliary = Default::default();
        self.retain_local_drag(None);
        #[cfg(windows)]
        {
            self.native_drop.pending = None;
            // Dragging in from another app does not activate the receiving
            // HWND. GPUI posts activation, so wait for focus-in before input.
            if !window.is_window_active() {
                let owner = Arc::downgrade(&pane);
                let deadline = Instant::now() + Duration::from_secs(1);
                window.activate_window();
                self.native_drop.pending = Some(cx.spawn_in(window, async move |view, cx| {
                    let mut text = Some(text);
                    loop {
                        cx.background_executor().timer(Duration::from_millis(16)).await;
                        if Instant::now() >= deadline {
                            return;
                        }
                        let done = view.update_in(cx, |v, w, cx| {
                            let Some(pane) = v.focused_pane().filter(|p|
                                owner.ptr_eq(&Arc::downgrade(p)) && p.accepts_input()
                            ) else {
                                return true;
                            };
                            if !v.accepts_terminal_drop() || v.filter_focused
                                || !matches!(v.overlay, ActiveOverlay::None)
                                || !v.active_session().and_then(|s| s.active_tab())
                                    .is_some_and(|t| t.presents_pane(id))
                            {
                                return true;
                            }
                            if !w.is_window_active() {
                                return false;
                            }
                            if v.prepare_terminal_input(w, cx) {
                                v.request_paste(pane, text.take().unwrap(), w, cx);
                            }
                            true
                        }).unwrap_or(true);
                        if done {
                            return;
                        }
                    }
                }));
                cx.notify();
                return true;
            }
        }
        if !self.prepare_terminal_input(window, cx) {
            return false;
        }
        self.request_paste(pane, text, window, cx);
        true
    }

    fn request_paste(
        &mut self,
        pane: Arc<TerminalPane>,
        text: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.closing_paste = None;
        let review = self.prefs.confirm_unsafe_paste;
        if review && pane.paste_needs_confirmation(&text) {
            self.paste_prompt = Some(Request {
                target: Arc::downgrade(&pane),
                review: review::Review::new(preview(&text)),
                text,
                confirm: true,
                buttons: Default::default(),
                started: Instant::now(),
            });
            self.retain_local_drag(None);
            // Deliver DEC focus-out before another event can dismiss the
            // sheet, including a decision made before the next paint.
            self.sync_terminal_target(window, cx);
        } else {
            self.deliver_paste(&pane, &text, !review);
        }
        cx.notify();
    }
    fn deliver_paste(&mut self, pane: &TerminalPane, text: &str, approved: bool) {
        if pane.paste(text, approved) {
            self.retain_local_drag(None);
            self.copy_shine.remove(&pane.id);
            self.ime_preedit = None;
            self.blink.restart(Instant::now());
        } else {
            self.status_toast = Some((
                self.tr("Could not paste into this terminal.").into(),
                Instant::now(),
            ));
        }
    }
    pub(super) fn resolve_paste(&mut self, confirm: bool, window: &mut Window, cx: &mut Context<Self>) {
        let Some(mut request) = self.paste_prompt.take() else {
            return;
        };
        request.release();
        if let Some(p) = request.destination(self) {
            // A DEC 1004 client needs focus-in before the paste bytes.
            // Restore focus on Cancel too, without writing any text.
            let ready = self.prepare_terminal_input(window, cx);
            if ready && confirm {
                self.deliver_paste(&p, &request.text, true);
            }
            if self.prefs.motion != Motion::Off && !crate::config::reduce_motion() {
                self.closing_paste = Some(Dismissal {
                    owner: p.id,
                    review: request.review,
                    confirm: request.confirm,
                    started: Instant::now(),
                    from: sheet_progress(request.started.elapsed().as_secs_f32()),
                });
            }
        }
        cx.notify();
    }
    pub(super) fn paste_key(&mut self, ev: &KeyDownEvent, window: &mut Window, cx: &mut Context<Self>) {
        if self.paste_prompt.as_ref().is_some_and(|req| req.destination(self).is_none()) {
            self.paste_prompt = None;
            cx.notify();
            return;
        }
        let Some(req) = self.paste_prompt.as_mut() else {
            return;
        };
        req.release();
        let key = &ev.keystroke;
        let plain = !key.modifiers.modified();
        match key.key.as_str() {
            "escape" => self.resolve_paste(false, window, cx),
            // An IME toggle (Ctrl+Space) or a held key must never authorize a paste.
            "enter" | "space" if plain && !ev.is_held => {
                let confirm = req.confirm;
                self.resolve_paste(confirm, window, cx)
            }
            "tab" if !ev.is_held && !key.modifiers.control && !key.modifiers.alt
                && !key.modifiers.platform => req.confirm = !req.confirm,
            "left" | "right" if plain && !ev.is_held => req.confirm = !req.confirm,
            "c" if key.modifiers.control && !req.review.selected().is_empty() => {
                let selected = req.review.selected().to_owned();
                self.copy_text(selected, cx);
            }
            _ => req.review.key(key),
        }
        cx.notify();
    }
    pub(super) fn render_paste_prompt(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let motion = self.prefs.motion != Motion::Off && !crate::config::reduce_motion();
        let inert = settings_switch::Buttons::default();
        let (review, selected, controls, opened, ease) = if let Some(req) = &self.paste_prompt {
            if req.destination(self).is_none() {
                self.paste_prompt = None;
                // The native caption was blocked before this render pass.
                cx.notify();
                return None;
            }
            let alpha = if motion { sheet_progress(req.started.elapsed().as_secs_f32()) } else { 1. };
            (&req.review, req.confirm, &req.buttons, Some(req.started), alpha)
        } else {
            let closing = self.closing_paste.as_ref()?;
            let alpha = closing.from * (1. - sheet_progress(closing.started.elapsed().as_secs_f32()));
            if !motion || alpha <= 0. || self.close_prompt.is_some()
                || self.focused_pane().is_none_or(|p| p.id != closing.owner)
                || !matches!(self.overlay, ActiveOverlay::None)
            {
                self.closing_paste = None;
                return None;
            }
            (&closing.review, closing.confirm, &inert, None, alpha)
        };
        let live = opened.is_some();
        if !live || ease < 1. {
            window.request_animation_frame();
        }
        let t = self.theme();
        let content = review.view(self, opened, cx);
        let mut buttons = div().flex().w_full().gap(px(8.));
        for (label, confirm) in [("Cancel", false), ("Paste", true)] {
            let primary = confirm == selected;
            let key = if confirm { "paste-confirm" } else { "paste-cancel" };
            let bg = if primary {
                t.accent_solid
            } else {
                t.capsule_fill()
            };
            buttons = buttons.child(
                controls
                    .capsule(key, live, cx.listener(move |v, _, w, cx| {
                        cx.stop_propagation();
                        if v.paste_prompt.as_ref().is_some_and(|r| Some(r.started) == opened) {
                            v.resolve_paste(confirm, w, cx);
                        }
                    }))
                    .flex_1()
                    .flex()
                    .justify_center()
                    .items_center()
                    .h(px(28.))
                    .bg(if controls.held(key) == Some(true) { bg.blend(t.fg_alpha(0.16)) } else { bg })
                    .text_color(if primary {
                        t.accent_on_solid
                    } else {
                        t.foreground
                    })
                    .when(live && controls.held(key).is_none(), |d| {
                        d.hover(move |s| s.bg(bg.blend(t.fg_alpha(0.08))))
                    })
                    .child(self.tr(label)),
            );
        }
        let sheet =
            div()
                .w(px(380.))
                .max_w_full()
                .flex()
                .flex_col()
                .gap(px(12.))
                .p(px(20.))
                .bg(t.palette_surface())
                .border_1()
                .border_color(t.border)
                .rounded(px(18.))
                .shadow(t.palette_shadow())
                .text_size(px(13.))
                .line_height(px(17.))
                .child(div().flex().justify_center().flex_shrink_0().child(quit_alert::warning()))
                .child(
                    div()
                        .text_center()
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_size(px(15.))
                        .child(self.tr("Paste Unsafe Text?")),
                )
                .child(div().text_center().text_size(px(12.)).child(self.tr(
                    "This paste could run commands before you can review them. Paste it anyway?",
                )))
                .child(content)
                .child(buttons);
        Some(
            div()
                .id("paste-alert")
                .absolute()
                .inset_0()
                .when_some(opened, |d, opened| d.occlude()
                    .on_mouse_move(cx.listener(move |v, e, _, cx| v.move_review(opened, e, cx)))
                    .on_mouse_up(MouseButton::Left, cx.listener(move |v, e, _, cx| v.release_review(opened, e, cx)))
                    .on_mouse_up_out(MouseButton::Left, cx.listener(move |v, e, _, cx| v.release_review(opened, e, cx))))
                .flex()
                .items_center()
                .justify_center()
                // Keep the sheet attached to this workspace as it slides in.
                // Offset the content only, leaving the backdrop full size.
                .pb(px(80. * (1. - ease)))
                .px(px(8.))
                .opacity(ease)
                .bg(hsla(0., 0., 0., 0.16))
                .child(sheet)
                .into_any_element(),
        )
    }
}

#[test]
fn paste_sheet_cancellation_starts_from_visible_opacity() {
    assert_eq!(sheet_progress(0.), 0.);
    assert_eq!(sheet_progress(0.16), 1.);
    let start = sheet_progress(0.04);
    assert!(start > 0. && start < 1.);
    let dismiss = |time| start * (1. - sheet_progress(time));
    assert_eq!(dismiss(0.), start);
    assert!(dismiss(0.08) > 0. && dismiss(0.08) < start);
    assert_eq!(dismiss(0.16), 0.);
}

#[test]
fn preview_keeps_whole_graphemes_and_makes_escapes_visible() {
    let value = "e\u{301}".repeat(4096);
    assert_eq!(preview(&format!("{value}extra")), value);
    assert_eq!(preview("one\r\ntwo\r\x1b[201~"), "one\ntwo\n␛[201~");
}

#[cfg(all(windows, test))]
#[test]
fn multi_file_drag_quotes_for_the_destination_shell_or_rejects_everything() {
    let paths = [
        r"C:\code files\O'Brien".into(),
        r"D:\中文\sample.txt".into(),
    ];
    assert_eq!(
        dropped_paths(&paths, "PowerShell.exe").unwrap(),
        r"'C:\code files\O''Brien' 'D:\中文\sample.txt' "
    );
    assert_eq!(
        dropped_paths(&paths, "bash").unwrap(),
        r"'C:\code files\O'\''Brien' 'D:\中文\sample.txt' "
    );
    assert_eq!(
        dropped_paths(&paths, "cmd.exe").unwrap(),
        r#""C:\code files\O'Brien" "D:\中文\sample.txt" "#
    );
    for invalid in ["relative", "D:\\multi\nline", r"D:\smart’quote"] {
        assert!(dropped_paths(&[paths[0].clone(), invalid.into()], "pwsh").is_none());
    }
    assert!(dropped_paths(&[], "pwsh").is_none());
}

#[cfg(test)]
mod picture_tests {
    use super::*;

    #[test]
    fn only_a_picture_without_text_is_pasted_as_one_and_it_goes_as_png() {
        let mut bmp = std::io::Cursor::new(Vec::new());
        image::DynamicImage::new_rgb8(3, 2).write_to(&mut bmp, image::ImageFormat::Bmp).unwrap();
        let shot = gpui::Image::from_bytes(gpui::ImageFormat::Bmp, bmp.into_inner());
        let item = ClipboardItem::new_image(&shot);
        let found = png(picture(&item).unwrap()).unwrap();
        assert_eq!(image::guess_format(&found).unwrap(), image::ImageFormat::Png);
        let size = image::load_from_memory(&found).unwrap();
        assert_eq!((size.width(), size.height()), (3, 2));
        // PNG goes as it is.
        let same = gpui::Image::from_bytes(gpui::ImageFormat::Png, found.clone());
        assert_eq!(png(same), Some(found));
        assert!(picture(&ClipboardItem::new_string("copied".into())).is_none());
        assert!(png(gpui::Image::from_bytes(gpui::ImageFormat::Bmp, vec![1, 2])).is_none());
    }
}
