//! Read-only selections use the same shaped text for hit testing and drawing.
//! A row can move while the registry refreshes, so never key a selection by row index.
use super::*;
use super::super::host_editor::Surface;
use std::{cell::RefCell, rc::Rc};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(in crate::workspace_view::server_ui) enum HostLabel {
    Address(Uuid),
    Relay,
    Deploy,
    Pairing,
    Validation,
    RegistryError,
    EditorError(Surface, Uuid),
}

impl HostLabel {
    fn surface(self) -> Surface {
        match self {
            Self::EditorError(surface, _) => surface,
            _ => Surface::Settings,
        }
    }
}

pub(super) struct SelectedLabel {
    id: HostLabel,
    text: String,
    line: Rc<RefCell<settings_line::Line>>,
}

pub(super) fn public_address(address: &str) -> &str {
    address.split(['?', '#']).next().unwrap_or_default()
}

// The server may include a full request URL or an arbitrary registration
// reply. Only display known causes in the selectable status label.
fn relay_cause(error: &str) -> Option<&'static str> {
    let lower = error.to_ascii_lowercase();
    let any = |items: &[&str]| items.iter().any(|item| lower.contains(*item));
    if any(&["unauthorized", "http error: 401"]) {
        Some("the relay refused the access token. Paste the token its deploy script printed.")
    } else if any(&["connection refused", "os error 10061"]) {
        Some("nothing answers at that address and port.")
    } else if any(&["certificate", "unknownissuer", "invalidcert"]) {
        Some("the relay certificate could not be verified.")
    } else if any(&["dns error", "failed to lookup address", "name resolution",
                    "no such host", "os error 11001", "name or service not known"]) {
        Some("the relay host name could not be resolved.")
    } else if any(&["timed out", "timeout", "stopped answering", "os error 10060"]) {
        Some("the relay did not respond in time.")
    } else if lower.starts_with("relay refused the tunnel") {
        Some("the relay refused to register this machine.")
    } else if lower.starts_with("relay closed before registration reply") {
        Some("the relay closed the connection before registration finished.")
    } else {
        None
    }
}

impl HostPage {
    pub(super) fn clear_pairing_selection(&mut self) {
        if self.selected.as_ref().is_some_and(|s| s.id == HostLabel::Pairing) {
            self.selected = None;
        }
    }

    pub(in crate::workspace_view::server_ui) fn selecting(&self) -> bool {
        self.selected.is_some()
    }
}

impl State {
    pub(in crate::workspace_view) fn drag_host_text(&self, event: &MouseMoveEvent) -> bool {
        self.hosts
            .selected
            .as_ref()
            .is_some_and(|s| s.line.borrow_mut().drag(&s.text, event))
    }

    pub(in crate::workspace_view) fn release_host_text(&self) {
        if let Some(s) = &self.hosts.selected {
            s.line.borrow_mut().release();
        }
    }
}

impl FugueWorkspace {
    pub(super) fn relay_problem(&self) -> Option<String> {
        let page = &self.services.hosts;
        page.validation.map(|key| self.tr(key).to_owned())
            .or_else(|| page.message().map(str::to_owned))
    }

    pub(super) fn relay_status_text(&self, c: &HostSettings) -> String {
        let (label, color) = c.status();
        if color == 0xe74840 {
            c.relay.error.as_deref().and_then(relay_cause).map(|reason| {
                self.tr("Cannot connect: %@").replace("%@", self.tr(reason))
            })
        } else if color == 0x34c759 {
            c.relay.public_url.as_ref().filter(|u|!u.is_empty()).map(|u| {
                format!(
                    "{} · {}",
                    self.tr(label),
                    u.split(['?', '#']).next().unwrap_or_default()
                )
            })
        } else {
            None
        }
        .unwrap_or_else(|| self.tr(label).into())
    }

    fn current_host_text(&self, id: HostLabel) -> Option<String> {
        let page = &self.services.hosts;
        Some(match id {
            HostLabel::Address(id) => {
                let host = self.remote_hosts.iter().find(|host| host.record.id == id)?;
                public_address(&host.record.address).to_owned()
            }
            HostLabel::Relay => match &page.report {
                Some(report) => self.relay_status_text(report),
                None if self.services.loading => self.tr("Reading Fugue Server's settings…").into(),
                None => return None,
            },
            HostLabel::Deploy if page.deploy => page.command(),
            HostLabel::Deploy => return None,
            HostLabel::Pairing => {
                let link = page.report.as_ref()?.mobile_pairing.url.as_deref()?;
                if page.reveal_link {
                    link.to_owned()
                } else {
                    masked_link(link)
                }
            }
            HostLabel::Validation => self.relay_problem()?,
            HostLabel::RegistryError if self.registry.borrow().sync_failed => self
                .tr("Could not sync remote hosts with Fugue Server.")
                .into(),
            HostLabel::RegistryError => return None,
            HostLabel::EditorError(surface, generation) => {
                let editor = surface.form(self)?.editor.as_ref()?;
                if editor.generation != generation {
                    return None;
                }
                self.tr(editor.error?).into()
            }
        })
    }

    // Invalidating at both repaint and keyboard dispatch also covers a new
    // report arriving between mouse-up and Copy.
    pub(in crate::workspace_view::server_ui) fn reconcile_host_text(&mut self, surface: Surface) {
        let Some(form) = surface.form(self) else { return };
        if form
            .hosts
            .selected
            .as_ref()
            .is_some_and(|s| self.current_host_text(s.id).as_deref() != Some(s.text.as_str()))
        {
            if let Some(form) = surface.form_mut(self) {
                form.hosts.selected = None;
            }
        }
    }

    pub(in crate::workspace_view::server_ui) fn host_label_key(
        &mut self,
        surface: Surface,
        key: &gpui::Keystroke,
        cx: &mut Context<Self>,
    ) -> bool {
        self.reconcile_host_text(surface);
        let Some(form) = surface.form_mut(self) else { return false };
        let Some(s) = &form.hosts.selected else {
            return false;
        };
        let mods = key.modifiers;
        match key.key.as_str() {
            "escape" => form.hosts.selected = None,
            "a" if mods == gpui::Modifiers::control() => s.line.borrow_mut().focus(&s.text, true),
            "c" if mods == gpui::Modifiers::control() => {
                let range = s.line.borrow().selected(&s.text);
                if !range.is_empty() {
                    let text = s.text[range].to_owned();
                    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                    if std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() {
                        form.hosts.test_selection = Some(text);
                        return true;
                    }
                    cx.write_to_clipboard(ClipboardItem::new_string(text));
                }
            }
            "left" | "right" | "home" | "end" if !mods.alt && !mods.platform => s
                .line
                .borrow_mut()
                .move_key(&s.text, &key.key, mods.control, mods.shift),
            "tab" => {
                form.hosts.selected = None;
                return false;
            }
            _ => return false,
        }
        cx.notify();
        true
    }

    pub(in crate::workspace_view::server_ui) fn host_label(
        &self,
        id: HostLabel,
        text: String,
        ink: Hsla,
        cx: &Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let surface = id.surface();
        let line = surface.form(self)
            .and_then(|form| form.hosts.selected.as_ref())
            .filter(|s| s.id == id && s.text == text)
            .map(|s| s.line.clone())
            .unwrap_or_default();
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if id == HostLabel::Pairing {
            self.services.hosts.test_pairing.replace(Some(line.clone()));
        }
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if matches!(id, HostLabel::EditorError(..)) {
            surface.form(self).unwrap().hosts.test_editor_error.replace(Some(line.clone()));
        }
        let highlight = self.theme().accent_solid.opacity(0.3);
        let label = div()
            .min_w_0()
            .cursor_text()
            .text_color(ink)
            .text_size(px(11.))
            .line_height(px(14.));
        let label = match id {
            HostLabel::Address(_) => label
                .h(px(14.))
                .w_full()
                .overflow_hidden()
                .font_family("Consolas")
                .child(line.borrow().readonly_label(
                    &text,
                    11.,
                    ink,
                    highlight,
                    gpui::TextAlign::Left,
                )),
            HostLabel::Relay => {
                label
                    .flex_1()
                    .h(px(28.))
                    .overflow_hidden()
                    .child(line.borrow().readonly_label(
                        &text,
                        10.5,
                        ink,
                        highlight,
                        gpui::TextAlign::Left,
                    ))
            }
            HostLabel::Pairing => label
                .flex_1()
                .font_family("Consolas")
                .relative()
                .overflow_hidden()
                // Short links retain their natural height. The canvas owns
                // the ellipsis and selection on the last visible row.
                .child(div().invisible().max_h(px(42.)).overflow_hidden().child(text.clone()))
                .child(div().absolute().inset_0().child(line.borrow().readonly_label(
                    &text,
                    11.,
                    ink,
                    highlight,
                    gpui::TextAlign::Left,
                ))),
            _ => label
                .flex_1()
                .when(id == HostLabel::Deploy, |d| d.font_family("Consolas"))
                .when(
                    matches!(id, HostLabel::Validation | HostLabel::RegistryError),
                    |d| d.text_size(px(10.5)).line_height(px(13.)),
                )
                .child(line.borrow().wrapped_label(&text, highlight)),
        };
        label
            .id(SharedString::from(format!("host-label-{id:?}")))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |this, e: &MouseDownEvent, _, cx| {
                    if this.current_host_text(id).as_deref() != Some(text.as_str()) {
                        return;
                    }
                    if surface == Surface::Settings {
                        this.search.blur();
                    }
                    let Some(form) = surface.form_mut(this) else { return };
                    form.blur_line();
                    form.focus = None;
                    line.borrow_mut().down(&text, e);
                    form.hosts.selected = Some(SelectedLabel {
                        id,
                        text: text.clone(),
                        line: line.clone(),
                    });
                    cx.notify();
                }),
            )
            .on_mouse_down_out(cx.listener(move |this, _, _, cx| {
                let Some(form) = surface.form_mut(this) else { return };
                let page = &mut form.hosts;
                if page.selected.as_ref().is_some_and(|s| s.id == id) {
                    page.selected = None;
                    cx.notify();
                }
            }))
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl State {
    pub(in crate::workspace_view) fn fixture_host_error_bounds(&self) -> gpui::Bounds<gpui::Pixels> {
        let line = self.hosts.test_editor_error.borrow().clone().expect("host error rendered");
        let bounds = line.borrow().wrapped_bounds();
        bounds
    }

    pub(in crate::workspace_view) fn take_host_selection(&mut self) -> String {
        self.hosts
            .test_selection
            .take()
            .expect("No host label copied")
    }
}

#[test]
fn relay_failure_explanations_are_localized_without_echoing_the_reply() {
    for (error, expected) in [
        ("relay refused the tunnel (unauthorized)", "access token"),
        ("IO error: os error 10061", "address and port"),
        ("invalid peer certificate: UnknownIssuer", "certificate"),
        ("failed to lookup address information", "host name"),
        ("the relay stopped answering for 60 s", "in time"),
        ("relay refused the tunnel (conflict)", "register this machine"),
        ("relay closed before registration reply", "registration finished"),
    ] {
        let reason = relay_cause(&format!("{error} https://example.org/?token=private")).unwrap();
        assert!(reason.contains(expected) && !reason.contains("private"));
        assert_ne!(Language::SimplifiedChinese.text(reason), reason);
    }
    assert_eq!(relay_cause("unexpected relay reply: private"), None);
}

#[test]
fn address_omits_pairing_parameters_even_when_fully_selected() {
    for suffix in ["?token=private#fragment", "#fragment?token=private", ""] {
        let base = "https://studio.example/t/studio";
        assert_eq!(public_address(&format!("{base}{suffix}")), base);
    }
}
