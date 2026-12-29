use super::*;
#[path = "host_save.rs"]
mod submission;
#[path = "host_import_menu.rs"]
mod import_menu;
use import_menu::ImportMenu;
use std::path::PathBuf;
use unicode_segmentation::UnicodeSegmentation;

// Only the standalone helper edits server-owned permissions. Keep the values
// seen when the sheet opened so a stale form cannot restore a revoked permission.
#[derive(PartialEq)]
struct SavedHost {
    address: String,
    name: String,
    had_token: bool,
    peer_control: bool,
}

impl SavedHost {
    fn read(record: &RemoteHostRecord, peer_control: bool) -> Self {
        Self {
            address: record.address.clone(),
            name: record.display_name(),
            had_token: record.token.as_ref().is_some_and(|s| !s.is_empty()),
            peer_control,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) enum Surface {
    #[default]
    Settings,
    Workspace,
}

impl Surface {
    pub(super) fn form(self, v: &FugueWorkspace) -> Option<&State> {
        match self {
            Self::Settings => Some(&v.services),
            Self::Workspace => v.workspace_host.as_deref(),
        }
    }

    pub(super) fn form_mut(self, v: &mut FugueWorkspace) -> Option<&mut State> {
        match self {
            Self::Settings => Some(&mut v.services),
            Self::Workspace => v.workspace_host.as_deref_mut(),
        }
    }

    fn editor_mut(self, v: &mut FugueWorkspace, id: Uuid) -> Option<&mut Editor> {
        self.form_mut(v)?.editor.as_mut().filter(|e| e.generation == id)
    }

    fn buttons(self, v: &FugueWorkspace) -> &settings_switch::Buttons {
        match self {
            Self::Settings => &v.switches.pressed,
            Self::Workspace => &v.host_buttons,
        }
    }
}

// Keep positions in segment units so an interrupted slide starts at the
// painted location even if the window changes DPI during the gesture.
#[derive(Clone, Copy)]
struct RouteSlide {
    from: f32,
    position: f32,
    started: Instant,
}

impl RouteSlide {
    fn advance(&mut self, now: Instant, target: usize) -> bool {
        let t = (now.saturating_duration_since(self.started).as_secs_f32() / 0.16).min(1.);
        self.position = self.from + (target as f32 - self.from) * t * t * (3. - 2. * t);
        t < 1.
    }
}

#[derive(Default)]
pub(super) struct Editor {
    surface: Surface,
    // The terminal owns complete records. Keep the opening revision separate
    // from the redacted permission snapshot used by the standalone helper.
    original: Option<RemoteHostRecord>,
    saved: Option<SavedHost>,
    peer_control: bool,
    pub(super) token_edited: bool,
    pub(super) id: Option<Uuid>,
    pub(super) name: String,
    pub(super) address: String,
    pub(super) token: String,
    routes: Vec<String>,
    route_slide: Option<RouteSlide>,
    pub(super) route_inactive: bool,
    lines: [settings_line::Line; 3],
    optional: bool,
    pub(super) reveal: bool,
    token_revision: usize,
    pub(super) menu: Option<ImportMenu>,
    saving: bool,
    committing: bool,
    note: Option<String>,
    pub(super) error: Option<&'static str>,
    started: Option<Instant>,
    closing: Option<(Instant, f32)>,
    progress: f32,
    pub(super) generation: Uuid,
    pending: Option<Uuid>,
}
#[derive(Clone, Copy, Debug)]
enum EditorButton {
    Cancel,
    Submit,
    Import,
    Reveal(usize),
    Route { index: usize, revision: usize },
}

impl EditorButton {
    fn enabled(self, e: &Editor) -> bool {
        match self {
            Self::Cancel => !e.committing,
            Self::Submit => !e.disabled(),
            Self::Import => !e.saving,
            Self::Reveal(revision) => !e.saving && e.token_revision == revision && e.web(),
            Self::Route { index, revision } => {
                !e.saving && e.token_revision == revision && e.routes.len() > 1 && index < e.routes.len()
            }
        }
    }

    fn key(self, generation: Uuid) -> SharedString {
        format!("host-{generation}-{self:?}").into()
    }

    fn active(self, e: &Editor, generation: Uuid) -> bool {
        e.generation == generation && e.closing.is_none() && self.enabled(e)
            && e.menu.is_none()
    }
}

impl Editor {
    fn index(field: Field) -> usize {
        match field {
            Field::HostAddress => 0,
            Field::HostToken => 1,
            Field::HostName => 2,
            _ => unreachable!(),
        }
    }
    pub(super) fn blur_lines(&mut self) {
        for line in &mut self.lines {
            line.blur()
        }
    }
    // Read-only IME queries must respect the same masking and lifetime as
    // the visible field, including when the token reveal button is held.
    fn input(&self, field: Field) -> Option<(&settings_line::Line, &str, bool)> {
        if self.saving || self.menu.is_some() || self.closing.is_some() { return None; }
        let (text, secret) = match field {
            Field::HostAddress => (self.address.as_str(), self.address.contains('?')),
            Field::HostToken => (self.token.as_str(), true),
            Field::HostName => (self.name.as_str(), false),
            _ => return None,
        };
        Some((&self.lines[Self::index(field)], text, secret))
    }

    pub(super) fn line(
        &mut self,
        field: Field,
    ) -> Option<(&mut settings_line::Line, &mut String, bool)> {
        if self.saving || self.menu.is_some() || self.closing.is_some() {
            return None;
        }
        let (value, secret) = match field {
            Field::HostAddress => {
                let query = self.address.contains('?');
                (&mut self.address, query)
            }
            Field::HostName => (&mut self.name, false),
            Field::HostToken => (&mut self.token, true),
            _ => return None,
        };
        Some((&mut self.lines[Self::index(field)], value, secret))
    }
    pub(super) fn edited_token(&mut self) {
        // Typing after a drop takes precedence over a slow image decode.
        self.pending = None;
        self.token_edited = true;
        self.token_revision = local::next_target();
        self.note = None;
    }
    fn reset_endpoint(&mut self) {
        // A QR decode or paste can complete between mouse-down and release.
        // Keep the editor identity, but retire the old eye button's press.
        self.token_revision = local::next_target();
        self.lines[0].start_edit(&self.address);
        self.lines[0].focus(&self.address, false);
        self.lines[1].start_edit(&self.token);
    }

    // Keep the last rendered position on reversal, including a quick Escape
    // before the opening animation reaches its resting position.
    pub(super) fn advance(&mut self, now: Instant, animate: bool) -> bool {
        if self.menu.as_ref().is_some_and(ImportMenu::cancelled) {
            self.menu = None;
        }
        if let Some((start, from)) = self.closing {
            let t = (now.saturating_duration_since(start).as_secs_f32() / 0.16).min(1.);
            self.progress = if animate { from * (1. - t * t * (3. - 2. * t)) } else { 0. };
            return self.progress > 0.;
        }
        let t = self.started.filter(|_| animate).map_or(1., |at| {
            (now.saturating_duration_since(at).as_secs_f32() / 0.18).min(1.)
        });
        self.progress = 1. - (1. - t).powi(3);
        if self.route_slide.is_some() {
            let target = self.selected_route();
            let moving = animate && !self.route_inactive && target.is_some_and(|index| {
                self.route_slide.as_mut().is_some_and(|slide| slide.advance(now, index))
            });
            if !moving {
                self.route_slide = None;
            }
        }
        animate && (t < 1. || self.saving || self.route_slide.is_some())
    }

    fn dismiss(&mut self, now: Instant) {
        self.closing = Some((now, self.progress));
        self.route_slide = None;
        self.pending = None;
        self.saved = None;
        self.menu = None;
        self.reveal = false;
        self.lines = Default::default();
        // Keep the masked field's shape without retaining its input or undo history.
        self.token = "•".repeat(self.token.graphemes(true).take(48).count());
    }

    fn parsed(&self) -> Option<ParsedRemoteAddress> {
        ParsedRemoteAddress::parse(&self.address).ok()
    }
    fn web(&self) -> bool {
        self.parsed()
            .map_or(!self.token.is_empty(), |v| v.kind != RemoteHostKind::Ssh)
    }
    fn required(&self) -> bool {
        self.id.is_none()
            && self.parsed().is_some_and(|v| {
                v.kind != RemoteHostKind::Ssh
                    && !(self.optional && self.routes.contains(&v.normalized_address))
            })
    }
    fn selected_route(&self) -> Option<usize> {
        let current = self.parsed()?.normalized_address;
        self.routes.iter().position(|endpoint| endpoint == &current)
    }
    // The release of an old segment must not replace an address and token
    // imported while the button was down.
    fn route_button(&self, index: usize) -> EditorButton {
        EditorButton::Route { index, revision: self.token_revision }
    }

    fn route_position(&self, selected: Option<usize>) -> Option<f32> {
        selected.map(|index| self.route_slide.map_or(index as f32, |slide| slide.position))
    }

    fn select_route(&mut self, index: usize) {
        let selected = self.selected_route();
        if selected == Some(index) || !self.route_button(index).active(self, self.generation) {
            return;
        }
        let from = self.route_position(selected);
        let old = std::mem::replace(&mut self.address, self.routes[index].clone());
        self.address_changed(&old, false);
        self.reset_endpoint();
        self.route_slide = from.filter(|&x| x != index as f32).map(|from| RouteSlide {
            from,
            position: from,
            started: Instant::now(),
        });
    }
    fn keeps_saved_token(&self) -> bool {
        (!self.token_edited || self.token.trim().is_empty()) && self.saved.as_ref().is_some_and(|saved| {
            saved.had_token && self.parsed().is_some_and(|p| {
                p.normalized_address == saved.address && p.extracted_token.is_none()
            })
        })
    }

    fn token_missing(&self) -> bool {
        self.required()
            && self.token.trim().is_empty()
            && !self
                .parsed()
                .is_some_and(|v| v.extracted_token.is_some_and(|s| !s.is_empty()))
    }
    fn disabled(&self) -> bool {
        self.saving
            || self.pending.is_some()
            || self.address.trim().is_empty()
            || self.id.is_some() && self.name.trim().is_empty()
            || self.token_missing()
    }
    pub(super) fn fields(&self) -> Vec<Field> {
        use Field::*;
        let mut fields = if self.id.is_some() {
            vec![HostName, HostAddress]
        } else {
            vec![HostAddress]
        };
        if self.web() {
            fields.push(HostToken)
        }
        if self.id.is_none() {
            fields.push(HostName)
        }
        fields
    }
    pub(super) fn address_changed(&mut self, old: &str, pasted: bool) {
        self.route_slide = None;
        self.error = None;
        self.note = None;
        self.pending = None;
        let new = self.parsed();
        let moved = ParsedRemoteAddress::parse(old).ok().map(|p| p.normalized_address)
            != new.as_ref().map(|p| p.normalized_address.clone());
        if moved {
            self.peer_control = false;
        }
        if pasted {
            if let Some(ref endpoint) = new {
                if let Some(token) = &endpoint.extracted_token {
                    self.address = endpoint.normalized_address.clone();
                    self.token = token.clone();
                    self.token_edited = true;
                    self.reveal = false;
                    self.reset_endpoint();
                    return;
                }
            }
        }
        // A token supplied for one host must not follow a manually changed destination.
        if moved {
            self.token_revision = local::next_target();
            self.token.clear();
            self.reveal = false;
            self.lines[1].start_edit(&self.token);
        }
    }
    fn begin_import(&mut self) -> Option<Uuid> {
        if self.saving || self.closing.is_some() {
            return None;
        }
        self.menu = None;
        let request = Uuid::new_v4();
        self.pending = Some(request);
        Some(request)
    }

    fn importing(&self, request: Uuid) -> bool {
        self.pending == Some(request) && !self.saving && self.closing.is_none()
    }

    fn accept_pairing(&mut self, addr: ParsedRemoteAddress, language: Language) -> Option<Field> {
        self.route_slide = None;
        let tr = |key: &'static str| language.text(key);
        let old = self.parsed();
        // URL hosts are normalized. Tunnel identifiers and SSH usernames
        // are case-sensitive, so a case change there is a new destination.
        let same = old.as_ref().is_some_and(|p| p.normalized_address == addr.normalized_address);
        let mut note = if let Some(old) = old.filter(|_| !same) {
            tr("The QR code points to %@, not %@: using the QR code's address.")
                .replacen("%@", &addr.normalized_address, 1)
                .replacen("%@", &old.normalized_address, 1)
        } else {
            tr("Address read from the QR code.").to_owned()
        };
        if !same {
            self.peer_control = false;
            self.token.clear();
            self.token_edited = true;
        }
        self.address = addr.normalized_address;
        let web = addr.kind != RemoteHostKind::Ssh;
        let found = addr.extracted_token.as_deref().map(str::trim).filter(|s| !s.is_empty());
        if let Some(token) = found {
            self.token = token.to_owned();
            self.token_edited = true;
            note.push(' ');
            note.push_str(tr("Token filled in from the QR code."));
        } else if !web {
            self.token.clear();
        } else if self.token.is_empty() {
            note.push(' ');
            note.push_str(tr("It holds no token: enter the server's token."));
        }
        self.note = Some(note);
        self.error = None;
        self.reveal = false;
        self.reset_endpoint();
        // RemoteHostsPage only moves the first responder if a web link
        // omitted the token. A complete import can leave a name edit live.
        if web && found.is_none() {
            self.lines[Self::index(Field::HostName)].blur();
            Some(Field::HostToken)
        } else {
            None
        }
    }

    fn record(&self) -> Result<RemoteHostRecord, &'static str> {
        let parsed = ParsedRemoteAddress::parse_input(&self.address)?;
        let token = if parsed.kind == RemoteHostKind::Ssh {
            None
        } else if !self.token.trim().is_empty() {
            Some(self.token.trim().into())
        } else {
            parsed.extracted_token
        };
        Ok(RemoteHostRecord {
            id: self.id.unwrap_or_else(Uuid::new_v4),
            kind: parsed.kind,
            address: parsed.normalized_address,
            token,
            label: self.name.trim().into(),
        })
    }
}

impl State {
    // Cancel a pending read at the start of composition, before the first
    // committed character makes it through line_edited.
    pub(in crate::workspace_view) fn host_preedit_started(&mut self) {
        if matches!(self.focus, Some(Field::HostAddress | Field::HostToken)) {
            if let Some(editor) = self.editor.as_mut() {
                editor.pending = None;
            }
        }
    }

    fn finish_import(
        &mut self,
        request: Uuid,
        result: Result<ParsedRemoteAddress, &'static str>,
        language: Language,
    ) -> bool {
        let Some(e) = self.editor.as_mut().filter(|e| e.importing(request)) else {
            return false;
        };
        e.pending = None;
        match result {
            Ok(addr) => {
                let next = e.accept_pairing(addr, language).or_else(|| {
                    // SSH has no token field. Never keep a hidden first responder.
                    (self.focus == Some(Field::HostToken) && !e.web()).then_some(Field::HostName)
                });
                if let Some(field) = next {
                    self.focus = Some(field);
                    if let Some((line, value, _)) = e.line(field) {
                        line.focus(value, true);
                    }
                }
            }
            Err(error) => e.error = Some(error),
        }
        true
    }
}

enum Source {
    File(PathBuf),
    Image(Vec<u8>),
}
fn read_code(source: Source) -> Result<ParsedRemoteAddress, &'static str> {
    const INVALID: &str = "No Fugue pairing code was found in this image.";
    let data = match source {
        Source::File(p) => {
            if std::fs::metadata(&p).map_or(true, |meta| {
                !meta.is_file() || meta.len() > 32 * 1024 * 1024
            }) {
                return Err(INVALID);
            }
            std::fs::read(p).map_err(|_| INVALID)?
        }
        Source::Image(bytes) => bytes,
    };
    let mut reader = image::ImageReader::new(std::io::Cursor::new(data))
        .with_guessed_format()
        .map_err(|_| INVALID)?;
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(8192);
    limits.max_image_height = Some(8192);
    limits.max_alloc = Some(128 * 1024 * 1024);
    reader.limits(limits);
    let img = reader.decode().map_err(|_| INVALID)?.into_luma8();
    let (w, h) = img.dimensions();
    if w < 21 || h < 21 || w * h > 20_000_000 {
        return Err(INVALID);
    }
    let mut img = rqrr::PreparedImage::prepare_from_greyscale(w as usize, h as usize, |x, y| {
        img.get_pixel(x as u32, y as u32).0[0]
    });
    let grids = img.detect_grids();
    if grids.is_empty() {
        return Err("No QR code found in that image.");
    }
    // As in HostEditorModel.importQR, use the first recognizable host,
    // including a direct server address without a token. Do not echo a
    // rejected QR payload in a label, as it may carry private query data.
    first_pairing(grids.into_iter().filter_map(|code| code.decode().ok().map(|(_, text)| text)))
}

fn first_pairing(texts: impl IntoIterator<Item = String>) -> Result<ParsedRemoteAddress, &'static str> {
    texts.into_iter()
        .find_map(|text| ParsedRemoteAddress::parse(&text).ok())
        .ok_or("The QR code does not hold a Fugue address.")
}

fn pairing_outline(accent: Hsla) -> impl IntoElement {
    // Paint inside the sheet without changing its border or moving its fields.
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, w, _| {
            let p = |x, y| bounds.origin + gpui::point(px(x), px(y));
            let right = f32::from(bounds.size.width) - 5.;
            let bottom = f32::from(bounds.size.height) - 5.;
            let mut path = gpui::PathBuilder::stroke(px(2.)).dash_array(&[px(6.), px(4.)]);
            path.move_to(p(12., 5.));
            path.line_to(p(right - 7., 5.));
            path.curve_to(p(right, 12.), p(right, 5.));
            path.line_to(p(right, bottom - 7.));
            path.curve_to(p(right - 7., bottom), p(right, bottom));
            path.line_to(p(12., bottom));
            path.curve_to(p(5., bottom - 7.), p(5., bottom));
            path.line_to(p(5., 12.));
            path.curve_to(p(12., 5.), p(5., 5.));
            path.close();
            if let Ok(path) = path.build() {
                w.paint_path(path, accent);
            }
        },
    ).size_full()
}

impl FugueWorkspace {
    pub(in crate::workspace_view) fn edit_host(
        &mut self,
        id: Option<Uuid>,
        name: String,
        address: String,
        cx: &mut Context<Self>,
    ) {
        // The two windows share one host dialog. Blank Add requests bring
        // the current draft forward. An explicit edit replaces it unless
        // its write has already reached the registry.
        if let Some(current) = self.workspace_host.as_ref().and_then(|s| s.editor.as_ref()) {
            if current.committing || (id.is_none() && name.is_empty() && address.is_empty()) {
                let owner = self.window_id;
                cx.defer(move |cx| {
                    if let Some(handle) = cx.windows().into_iter().find(|w| w.window_id() == owner)
                        .and_then(|w| w.downcast::<FugueWorkspace>())
                    {
                        let _ = handle.update(cx, |v, w, cx| {
                            if v.workspace_host.as_ref().is_some_and(|s| s.editor.is_some()) {
                                hotkey::show(w, cx);
                            }
                        });
                    }
                });
                return;
            }
            self.cancel_host(Surface::Workspace, cx);
        }
        self.open_host_editor(Surface::Settings, id, name, address, cx);
    }

    pub(in crate::workspace_view) fn workspace_host_line(&self) -> Option<(&settings_line::Line, &str, bool)> {
        let form = self.workspace_host.as_ref()?;
        form.editor.as_ref()?.input(form.focus?)
    }

    pub(in crate::workspace_view) fn workspace_host_key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Self>) {
        if self.host_label_key(Surface::Workspace, key, cx) {
            return;
        }
        let Some(form) = self.workspace_host.as_deref_mut() else { return };
        if let Some((line, value, _)) = form.active_line() {
            if line.marked(value).is_some() {
                if key.key == "escape" {
                    line.blur();
                    cx.notify();
                }
                return;
            }
        }
        if !self.host_editor_key(Surface::Workspace, key, cx) {
            if let Some(form) = self.workspace_host.as_deref_mut() {
                Self::form_text_key(form, key, cx);
            }
        }
    }

    pub(in crate::workspace_view) fn dismiss_workspace_host(&mut self, cx: &mut Context<Self>) {
        if self.workspace_host.as_ref().and_then(|s| s.editor.as_ref()).is_some_and(|e| !e.committing) {
            self.cancel_host(Surface::Workspace, cx);
        }
    }

    pub(in crate::workspace_view) fn begin_host_edit(&mut self, id: Uuid) {
        // A context menu borrows the Find editor. Park the complete editor
        // (including undo history) before the sheet replaces the overlay.
        self.blur_find();
        self.overlay = ActiveOverlay::EditHost(id);
    }

    pub(in crate::workspace_view) fn edit_workspace_host(&mut self, id: Uuid, cx: &mut Context<Self>) {
        if self.workspace_host.is_some() || !self.remote_hosts.iter().any(|h| h.record.id == id) {
            return;
        }
        if let Some(current) = self.services.editor.as_ref() {
            if current.committing {
                if let Some(settings) = self.settings_window {
                    cx.defer(move |cx| {
                        let _ = settings.update(cx, |_, w, _| w.activate_window());
                    });
                }
                return;
            }
            self.cancel_host(Surface::Settings, cx);
        }
        self.workspace_host = Some(Box::default());
        self.open_host_editor(Surface::Workspace, Some(id), String::new(), String::new(), cx);
    }

    fn open_host_editor(
        &mut self, surface: Surface, id: Option<Uuid>, name: String, address: String,
        cx: &mut Context<Self>,
    ) {
        self.invalidate_settings_return();
        let mut e = Editor {
            surface,
            id,
            name,
            address,
            started: Some(Instant::now()),
            generation: Uuid::new_v4(),
            ..Default::default()
        };
        if let Some(entry) = self.remote_hosts.iter().find(|h| Some(h.record.id) == id) {
            e.name = entry.record.display_name();
            e.address = entry.record.address.clone();
            e.token = entry.record.token.clone().unwrap_or_default();
            if self.search.server_only {
                e.peer_control = self.registry.borrow().allows_peer_control(entry.record.id);
                e.saved = Some(SavedHost::read(&entry.record, e.peer_control));
            } else {
                e.original = Some(entry.record.clone());
            }
        } else if let Some(m) = self
            .services
            .hosts
            .report
            .as_ref()
            .and_then(|r| r.machines.iter().find(|n| n.address == e.address))
        {
            e.routes.push(e.address.clone());
            e.routes.extend(m.direct_urls.iter().cloned());
            e.optional = m.auth_required == Some(false);
        }
        if surface == Surface::Settings {
            self.search.blur();
            self.switches.reset_track("host-peer-control");
        }
        surface.buttons(self).cancel();
        let Some(form) = surface.form_mut(self) else { return };
        form.blur();
        form.focus = Some(if id.is_some() || !e.address.is_empty() {
            Field::HostName
        } else {
            Field::HostAddress
        });
        if let Some((line, value, _)) = e.line(form.focus.unwrap()) {
            line.focus(value, true);
        }
        form.closing_editor = None;
        form.editor = Some(e);
        cx.notify()
    }
    fn cancel_host(&mut self, surface: Surface, cx: &mut Context<Self>) {
        surface.buttons(self).cancel();
        let Some(form) = surface.form_mut(self) else { return };
        form.blur();
        if let Some(mut editor) = form.editor.take() {
            // Detach the editor immediately so delayed import and save callbacks
            // cannot write to a dismissed sheet.
            editor.dismiss(Instant::now());
            form.closing_editor = Some(editor);
        }
        cx.notify()
    }
    pub(super) fn editor_key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        self.host_editor_key(Surface::Settings, key, cx)
    }

    fn host_editor_key(&mut self, surface: Surface, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        let Some(form) = surface.form_mut(self) else { return true };
        let Some(e) = form.editor.as_mut() else { return true };
        if e.saving {
            if !e.committing && key.key == "escape" {
                self.cancel_host(surface, cx);
            }
            return true;
        }
        if let Some(menu) = &mut e.menu {
            if menu.cancelled() || matches!(key.key.as_str(), "escape" | "tab") {
                e.menu = None;
            } else if matches!(key.key.as_str(), "enter" | "space") {
                if let Some(row) = menu.selected {
                    self.choose_import(surface, row, cx);
                }
            } else {
                menu.navigate(&key.key);
            }
            cx.notify();
            return true;
        }
        match key.key.as_str() {
            "escape" => self.cancel_host(surface, cx),
            "enter" => self.submit_editor(surface, cx),
            "tab" if form.focus.is_none() => {
                let fields = e.fields();
                let field = if key.modifiers.shift {
                    *fields.last().unwrap()
                } else {
                    fields[0]
                };
                form.focus = Some(field);
                if let Some((line, value, _)) = e.line(field) {
                    line.focus(value, true);
                }
                cx.notify()
            }
            "v" if key.modifiers.control && form.focus == Some(Field::HostAddress) => {
                if let Some(item) = cx.read_from_clipboard() {
                    if let Some(value) = item.text() {
                        form.insert(value.trim());
                        cx.notify()
                    } else {
                        self.paste_pairing(surface, cx)
                    }
                }
            }
            _ => return form.focus.is_none() || key.modifiers.alt,
        }
        true
    }
    fn paste_pairing(&mut self, surface: Surface, cx: &mut Context<Self>) {
        let image = cx.read_from_clipboard().and_then(|v| {
            v.into_entries().find_map(|item| match item {
                gpui::ClipboardEntry::Image(img) => Some(img.bytes().to_vec()),
                _ => None,
            })
        });
        if let Some(bytes) = image {
            self.import_pairing(surface, Source::Image(bytes), cx)
        } else if let Some(e) = surface.form_mut(self).and_then(|s| s.editor.as_mut()) {
            e.menu = None;
            e.pending = None;
            e.note = None;
            e.error = Some("The clipboard holds no image. Copy a screenshot of the QR code first.");
            cx.notify()
        }
    }
    fn choose_pairing(&mut self, surface: Surface, cx: &mut Context<Self>) {
        let Some(request) = surface.form_mut(self).and_then(|s| s.editor.as_mut())
            .and_then(Editor::begin_import) else { return };
        let files = cx.prompt_for_paths(gpui::PathPromptOptions {
            files: true,
            directories: false,
            multiple: false,
            prompt: Some(self.tr("Import").into()),
        });
        cx.spawn(async move |view, cx| {
            let path = files.await.ok().and_then(Result::ok).flatten()
                .and_then(|paths| paths.into_iter().next());
            let _ = view.update(cx, |this, cx| {
                this.read_pairing(surface, request, path.map(Source::File), cx);
            });
        })
        .detach();
        cx.notify()
    }
    fn import_pairing(&mut self, surface: Surface, source: Source, cx: &mut Context<Self>) {
        let Some(request) = surface.form_mut(self).and_then(|s| s.editor.as_mut())
            .and_then(Editor::begin_import) else { return };
        self.read_pairing(surface, request, Some(source), cx);
    }

    fn read_pairing(&mut self, surface: Surface, request: Uuid, source: Option<Source>, cx: &mut Context<Self>) {
        let Some(e) = surface.form_mut(self).and_then(|s| s.editor.as_mut()).filter(|e| e.importing(request)) else {
            return;
        };
        let Some(source) = source else {
            e.pending = None;
            cx.notify();
            return;
        };
        e.note = None;
        e.error = None;
        cx.spawn(async move |view, cx| {
            let result = cx
                .background_executor()
                .spawn(async move { read_code(source) })
                .await;
            let _ = view.update(cx, |this, cx| {
                let language = this.prefs.language;
                let Some(form) = surface.form_mut(this) else { return };
                if form.finish_import(request, result, language) {
                    cx.notify();
                }
            });
        })
        .detach();
        cx.notify()
    }

    fn route_picker(&self, e: &Editor, cx: &Context<Self>) -> gpui::Div {
        let (surface, generation) = (e.surface, e.generation);
        let selected = e.selected_route();
        let position = e.route_position(selected);
        let count = e.routes.len() as f32;
        let t = self.theme();
        let fill = if e.route_inactive {
            t.fg_alpha(if t.dark { 0.22 } else { 0.18 })
        } else {
            t.accent_solid
        };
        let segments = div()
            .relative()
            .flex()
            .w_full()
            .p(px(2.))
            .gap(px(2.))
            .rounded(px(7.))
            .bg(t.fg_alpha(0.085))
            .when(e.saving, |v| v.opacity(0.52))
            .when_some(position, |d, x| {
                d.child(gpui::canvas(
                    |_, _, _| (),
                    move |bounds, _, w, _| {
                        // Match the row's two-point outside padding and inner gaps.
                        let step = (bounds.size.width - px(2.)) / count;
                        let origin = bounds.origin + gpui::point(px(2.) + step * x, px(2.));
                        let size = gpui::size((step - px(2.)).max(px(0.)), bounds.size.height - px(4.));
                        w.paint_quad(interface_ui::track_fill(gpui::Bounds::new(origin, size), 5., fill));
                    },
                ).absolute().inset_0())
            })
            .children(e.routes.iter().enumerate().map(|(i, link)| {
                let title = if i == 0 {
                    self.tr("Via Relay").to_owned()
                } else {
                    let endpoint = link.split_once("://").map_or(link.as_str(), |v| v.1);
                    self.tr("Direct (%@)").replace("%@", endpoint)
                };
                let action = e.route_button(i);
                let held = surface.buttons(self).held(&action.key(generation));
                let highlighted = position.is_some_and(|x| x.round() as usize == i);
                self.editor_button(e, action, cx)
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .items_center()
                    .justify_center()
                    .h(px(22.))
                    .px(px(5.))
                    .rounded(px(5.))
                    .text_size(px(12.))
                    .when(highlighted && !e.route_inactive, |d| d.text_color(t.accent_on_solid))
                    .when(action.active(e, generation), |d| {
                        d.when(held == Some(true), |d| d.bg(gpui::black().opacity(0.16)))
                            .when(held.is_none() && !highlighted, |d| d.hover(move |s| s.bg(t.fg_alpha(0.07))))
                            .when(held.is_none() && title.chars().count() * 7 * e.routes.len() > 365, |d| {
                                let tip = title.clone();
                                d.tooltip(move |_, cx| update_notice::detail(tip.clone(), t, cx))
                            })
                    })
                    .child(div().min_w_0().truncate().child(title))
            }));
        div()
            .child(
                div()
                    .text_size(px(12.))
                    .font_weight(FontWeight::MEDIUM)
                    .h(px(20.))
                    .child(self.tr("Connect Through")),
            )
            .child(segments)
    }

    fn editor_field(&self, e: &Editor, field: Field, cx: &Context<Self>) -> gpui::Div {
        let t = self.theme();
        let (surface, generation) = (e.surface, e.generation);
        let active = surface.form(self).and_then(|s| s.focus) == Some(field);
        let (label, value, hint) = match field {
            Field::HostAddress => ("Host Address", &e.address, "host:17777, https://host, ssh://me@host"),
            Field::HostToken => (
                "Access Token",
                &e.token,
                if e.keeps_saved_token() {
                    "Saved; type to replace"
                } else if e.required() {
                    "The server's token, from its pairing link or QR code"
                } else {
                    "Optional Bearer token (auto-filled from ?token= URL)"
                },
            ),
            _ => (
                if e.id.is_some() {
                    "Host Name"
                } else {
                    "Name (Optional)"
                },
                &e.name,
                "",
            ),
        };
        let secret = field == Field::HostToken;
        let prompt = if field == Field::HostName {
            e.parsed()
                .map(|v| v.display_host)
                .unwrap_or_else(|| self.tr("Display name in sidebar").into())
        } else {
            self.tr(hint).to_owned()
        };
        let line = &e.lines[Editor::index(field)];
        let masked = secret && !e.reveal || field == Field::HostAddress && value.contains('?');
        let size = if value.is_empty() { 12. } else { 13. };
        div()
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.))
                    .h(px(20.))
                    .text_size(px(12.))
                    .font_weight(FontWeight::MEDIUM)
                    .child(self.tr(label))
                    .when(secret && e.required(), |d| {
                        d.child(
                            div()
                                .text_size(px(10.))
                                .text_color(if e.token_missing() {
                                    rgb(0xf08413).into()
                                } else {
                                    t.tertiary
                                })
                                .child(self.tr("Required")),
                        )
                    })
                    .when(field == Field::HostAddress, |d| {
                        d.when_some(e.parsed(), |d, a| {
                            d.child(div().flex_1()).child(
                                div()
                                    .px(px(7.))
                                    .rounded_full()
                                    .text_size(px(10.))
                                    .bg(t.accent_solid.opacity(0.14))
                                    .text_color(t.accent_solid).font_weight(FontWeight::SEMIBOLD).flex().items_center().gap(px(4.)).h(px(16.))
                                    .child(hosts::symbol(if a.normalized_address.contains("/t/"){"M5 3V10Q5 15 10 15H16M12 11L16 15L12 19 M5 10L13 3M8 3H13V8"}else if a.kind==RemoteHostKind::Http{
                                        "M2 10A8 8 0 1 0 18 10A8 8 0 1 0 2 10 M2 10H18 M10 2C4 6 4 14 10 18C16 14 16 6 10 2"
                                    }else{"M4 9H16V18H4Z M6 8V6A4 4 0 0 1 14 6V8 M10 12V14"}, t.accent_solid,11.))
                                    .child(self.tr(if a.normalized_address.contains("/t/") {
                                        "Relay"
                                    } else {
                                        a.kind.badge()
                                    })),
                            )
                        })
                    }),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(5.))
                    .child(
                        div()
                            .id(("host-editor", field as usize))
                            .flex_1()
                            .min_w_0()
                            .h(px(28.))
                            .line_height(px(26.))
                            .px(px(7.))
                            .rounded(px(6.))
                            .cursor_text()
                            .bg(if t.dark {
                                t.surface
                            } else {
                                rgb(0xffffff).into()
                            })
                            .border_1()
                            .border_color(if active {
                                t.accent_solid
                            } else {
                                t.fg_alpha(0.15)
                            })
                            .flex()
                            .items_center()
                            .overflow_hidden()
                            .when(field != Field::HostName && !value.is_empty(), |d| {
                                d.font_family("Consolas")
                            })
                            .child(line.field(
                                value,
                                &prompt,
                                active && !e.saving && e.menu.is_none(),
                                masked,
                                false,
                                size,
                                t,
                            ))
                            .when(e.saving, |d| d.opacity(0.65).cursor_default())
                            .when(!e.saving, |d| {
                                d.on_mouse_down(
                                    MouseButton::Left,
                                    cx.listener(move |this, ev: &MouseDownEvent, _, cx| {
                                        let Some(form) = surface.form_mut(this) else { return };
                                        let Some(e) = form.editor.as_mut().filter(|e| e.generation == generation && !e.saving) else {
                                            return;
                                        };
                                        if e.menu.is_some() { return; }
                                        e.blur_lines();
                                        form.focus = Some(field);
                                        if let Some((line, value, _)) = e.line(field) {
                                            line.down(value, ev);
                                        }
                                        cx.notify();
                                    }),
                                )
                            }),
                    )
                    .when(secret, |d| {
                        d.child(
                            self.editor_button(e, EditorButton::Reveal(e.token_revision), cx)
                                .size(px(20.))
                                .flex()
                                .items_center()
                                .justify_center()
                                .rounded(px(5.))
                                .when(!e.saving && e.closing.is_none() && e.menu.is_none(), |d| {
                                    let tip = self.tr(if e.reveal { "Hide Token" } else { "Show Token" });
                                    d.hover(move |v| v.bg(t.hover_fill()))
                                        .tooltip(move |_, cx| update_notice::detail(tip, t, cx))
                                })
                                .child(hosts::symbol(if e.reveal {
                                    "M2 2L18 18 M6 6Q3 7 1 10Q6 17 13 14 M9 5Q15 4 19 10L16 13"
                                } else {
                                    "M1 10Q10 -1 19 10Q10 21 1 10 M7 10A3 3 0 1 1 13 10A3 3 0 1 1 7 10"
                                }, t.foreground, 18.)),
                        )
                    }),
            )
            .when(secret&&e.token_missing(),|d|d.child(self.detail(self.tr("Enter the server's token, or import the QR code from its Remote Hosts page (fugue pairing on a server without the app). Discovery never fills it in.")).mt(px(4.))))
    }
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn verify_selected_host(&self, id: Uuid) {
        let e = self.workspace_host.as_ref().and_then(|state| state.editor.as_ref())
            .expect("Workspace host editor not presented");
        assert!(e.surface == Surface::Workspace);
        assert_eq!(e.id, Some(id));
        assert_eq!(e.name, "Studio");
        assert_eq!(e.address, "https://studio.example.org");
    }
    fn editor_button(&self, e: &Editor, action: EditorButton, cx: &Context<Self>)
        -> gpui::Stateful<gpui::Div>
    {
        let (surface, generation) = (e.surface, e.generation);
        let key = action.key(generation);
        let pressed = surface.buttons(self);
        if matches!(action, EditorButton::Import) {
            return self.import_trigger(e, cx);
        }
        if !action.active(e, generation) {
            if pressed.held(&key).is_some() {
                pressed.cancel();
            }
            // The route track already dims all of its segments together.
            let dim = !action.enabled(e) && !matches!(action, EditorButton::Route { .. });
            return div().id(key).when(dim, |d| d.opacity(0.45));
        }
        let (radius, opacity) = match action {
            EditorButton::Route { .. } => (5., 1.),
            EditorButton::Reveal(_) => (5., 0.65),
            _ => (6., 0.65),
        };
        pressed.shaped_card(key, opacity, settings_switch::ButtonShape::Rounded(radius), cx.listener(move |this, _, _, cx| {
            let Some(editor) = surface.editor_mut(this, generation).filter(|e| action.active(e, generation)) else {
                return;
            };
            match action {
                EditorButton::Cancel => this.cancel_host(surface, cx),
                EditorButton::Submit => this.submit_editor(surface, cx),
                EditorButton::Reveal(_) => {
                    editor.reveal = !editor.reveal;
                    cx.notify();
                }
                EditorButton::Route { index, .. } => {
                    editor.select_route(index);
                    cx.notify();
                }
                EditorButton::Import => unreachable!("import uses its own menu trigger"),
            }
        }))
    }

    fn peer_control_row(&self, e: &Editor, cx: &Context<Self>) -> gpui::Div {
        let generation = e.generation;
        let title = self.tr("Allow this host to control this PC's terminals");
        let detail = self.tr("On that machine, fugue --host can list, read and type into this PC's terminals through Fugue Agents.");
        div().flex().gap(px(10.)).items_center().min_h(px(50.))
            .child(div().min_w_0().flex_1()
                .child(div().font_weight(FontWeight::MEDIUM).text_size(px(12.)).line_height(px(16.)).child(title))
                .child(self.detail(detail).mt(px(2.))))
            .child(self.settings_switch("host-peer-control", e.peer_control, !e.saving && e.closing.is_none(),
                cx.listener(move |this, _, _, cx| {
                    if let Some(e) = this.services.editor.as_mut().filter(|e| e.generation == generation && !e.saving && e.menu.is_none()) {
                        e.peer_control = !e.peer_control;
                        cx.notify();
                    }
                })))
    }

    pub(in crate::workspace_view) fn host_sheet(
        &self,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        if self.services.hosts.confirming_removal() {
            return self.host_removal_sheet(cx);
        }
        self.editor_sheet(Surface::Settings, cx)
    }

    pub(in crate::workspace_view) fn workspace_host_sheet(&mut self, cx: &mut Context<Self>) -> Option<gpui::AnyElement> {
        self.reconcile_host_text(Surface::Workspace);
        self.host_buttons.layout(|| self.editor_sheet(Surface::Workspace, cx))
    }

    fn release_editor_selection(&mut self, _: &MouseUpEvent, _: &mut Window, _: &mut Context<Self>) {
        if let Some(form) = self.workspace_host.as_deref_mut() {
            form.release_host_text();
            if let Some((line, _, _)) = form.active_line() {
                line.release();
            }
        }
    }

    #[cfg(windows)]
    pub(in crate::workspace_view) fn receive_pairing_file(
        &mut self, id: Uuid, path: Option<PathBuf>, cx: &mut Context<Self>,
    ) -> bool {
        if !Surface::Workspace.editor_mut(self,id).is_some_and(|e| !e.saving && e.closing.is_none()) {
            return false;
        }
        if let Some(path)=path {
            self.import_pairing(Surface::Workspace, Source::File(path), cx);
        }
        true
    }

    fn editor_sheet(&self, surface: Surface, cx: &mut Context<Self>) -> Option<gpui::AnyElement> {
        let form = surface.form(self)?;
        let e = form.editor.as_ref().or(form.closing_editor.as_ref())?;
        let generation = e.generation;
        let edit = e.id.is_some();
        let t = self.theme();
        let button = |action, label: &'static str| {
            self.editor_button(e, action, cx)
                .flex()
                .items_center()
                .justify_center()
                .h(px(25.))
                .rounded(px(6.))
                .px(px(10.))
                .bg(t.fg_alpha(0.08))
                .child(self.tr(label))
        };
        let overlay = div()
            .absolute()
            .inset_0()
            .occlude()
            .flex()
            .items_center()
            .justify_center()
            .bg(gpui::black().opacity(0.24 * e.progress))
            .child(
                div()
                    .relative()
                    .id("host-dialog")
                    .when(!e.saving && e.closing.is_none(), |d| {
                        #[cfg(windows)]
                        let d=d.when(surface==Surface::Workspace,|d|
                            d.child(self.native_drop.measure(paste_ui::drop_target::Area::Pairing(generation))));
                        d.on_drop(cx.listener(move |this, paths: &gpui::ExternalPaths, _, cx| {
                            cx.stop_propagation();
                            if surface.editor_mut(this, generation).is_none() { return; }
                            if let Some(path) = paths.paths().first() {
                                this.import_pairing(surface, Source::File(path.clone()), cx);
                            }
                        }))
                    })
                    .bottom(px(18. * (1. - e.progress)))
                    .opacity(e.progress)
                    .w(px(440.))
                    .p(px(20.))
                    .rounded(px(14.))
                    .shadow_lg()
                    .border_1()
                    .border_color(t.fg_alpha(0.13))
                    .bg(t.window_surface)
                    .text_color(t.foreground)
                    .flex()
                    .flex_col()
                    .gap(px(10.))
                    .text_size(px(13.))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(10.))
                            .pb(px(6.))
                            .child(
                                hosts::symbol(if edit {
                                    "M1.5 10A8.5 8.5 0 1 0 18.5 10A8.5 8.5 0 1 0 1.5 10 M6 14L7 11L12.5 5.5L14.5 7.5L9 13Z"
                                }else{
                                    "M10 18A8 8 0 1 1 18 10 M2 10H15 M4 5.5H16 M4 14H10 M10 2C5 6 5 14 10 18 M10 2Q14 6 13 10 M12 15H19 M15.5 11.5V18.5"
                                },t.accent_solid,22.),
                            )
                            .child(
                                div()
                                    .flex_1()
                                    .child(div().font_weight(FontWeight::BOLD).child(self.tr(
                                        if edit {
                                            "Edit Remote Host"
                                        } else {
                                            "Add Remote Host"
                                        },
                                    )))
                                    .child(self.detail(self.tr(if edit {
                                        "Changes are saved locally on this PC."
                                    } else {
                                        "Fugue connects to the address and saves it on this PC."
                                    }))),
                            ),
                    )
                    .when(e.routes.len() > 1, |d| d.child(self.route_picker(e, cx)))
                    .children(e.fields().into_iter().map(|f| self.editor_field(e, f, cx)))
                    .when(self.search.server_only, |d| d.child(self.peer_control_row(e, cx)))
                    .when_some(e.note.clone(),|d,note|d.child(div().flex().gap(px(6.)).child(web_shell::qr_symbol(t.accent_solid)).child(self.detail(note).flex_1().min_w_0())))
                    .when(e.saving, |d| {
                        let phase=if self.prefs.motion==Motion::Off || crate::config::reduce_motion(){0.}else{e.started.map_or(0.,|at|at.elapsed().as_secs_f32()*7.)};
                        d.child(div().flex().items_center().gap(px(8.)).child(gpui::canvas(|_,_,_|(),move |b,_,w,_|{
                            for i in 0..10{
                                let a=phase+i as f32*std::f32::consts::TAU/10.;
                                let p=|r:f32|b.origin+gpui::point(px(7.+a.cos()*r),px(7.+a.sin()*r));
                                let mut path=gpui::PathBuilder::stroke(px(1.7));
                                path.move_to(p(3.));path.line_to(p(6.));
                                if let Ok(path)=path.build(){w.paint_path(path,t.secondary.opacity(0.2+0.08*i as f32));}
                            }
                        }).size(px(14.))).child(self.detail(self.tr(if e.parsed().is_some_and(|a|a.kind==RemoteHostKind::Ssh){"Reaching the host over SSH…"}else{"Connecting to Fugue Server…"}))))
                    })
                    .when_some(e.error, |d, msg| {
                        let red:Hsla=rgb(0xde443e).into();
                        d.child(div().flex().gap(px(6.)).p(px(8.)).rounded(px(6.)).bg(red.opacity(0.08))
                            .child(hosts::symbol("M10 2L19 17H1Z M10 8V11M10 14V14.5",red,14.))
                            .child(self.host_label(hosts::HostLabel::EditorError(surface, generation), self.tr(msg).into(), red, cx)))
                    })
                    .child(
                        div()
                            .flex()
                            .gap(px(8.))
                            .items_center()
                            .mt(px(6.))
                            .child(
                                self.editor_button(e, EditorButton::Import, cx)
                                    .flex().gap(px(5.)).items_center().h(px(25.))
                                    .child(web_shell::qr_symbol(t.secondary))
                                    .child(self.tr("Import QR Code…"))
                                    .child(crate::chrome::chevron("down", 7.))
                                    .when(e.closing.is_none() && !e.saving && e.menu.is_none(), |d| {
                                        let help = self.tr("Read the address and token from a pairing QR code: an image file, an image on the clipboard, or an image dropped onto this dialog.");
                                        d.tooltip(move |_, cx| update_notice::detail(help, t, cx))
                                    }),
                            )
                            .child(div().flex_1())
                            .child(button(EditorButton::Cancel, "Cancel"))
                            .child(
                                button(EditorButton::Submit, if edit { "Save" } else { "Connect" })
                                    .bg(self.settings_tint(&t))
                                    .text_color(t.accent_on_solid),
                            ),
                    )
                    .when(!e.saving && e.closing.is_none(), |d| {
                        d.child(div().id("pairing-drop-outline").absolute().inset_0()
                            .opacity(0.)
                            .drag_over::<gpui::ExternalPaths>(|s, _, _, _| s.opacity(1.))
                            .child(pairing_outline(t.accent_solid)))
                    })
                    .when(e.menu.is_some(), |d| d.child(self.import_menu(e,cx))),
            )
            // SettingsWindow tracks text drags at its root. The workspace
            // root suppresses terminal gestures for the entire modal sheet.
            .when(surface == Surface::Workspace && e.closing.is_none(), |d| {
                d.on_mouse_move(cx.listener(|this, event: &MouseMoveEvent, _, cx| {
                    let Some(form) = this.workspace_host.as_deref_mut() else { return };
                    if form.drag_host_text(event)
                        || form.active_line().is_some_and(|(line, value, _)| line.drag(value, event))
                    {
                        cx.notify();
                    }
                }))
                .on_mouse_up(MouseButton::Left, cx.listener(Self::release_editor_selection))
                .on_mouse_up_out(MouseButton::Left, cx.listener(Self::release_editor_selection))
            })
            .when(e.closing.is_some(), |d| d.child(div().absolute().inset_0().occlude()))
            // A quick click may finish before the menu's first paint.
            .map(|d| self.import_backdrop(d, surface, generation, cx));
        Some(overlay.into_any_element())
    }
}
#[test]
fn workspace_host_input_masks_pairing_values_and_stops_with_the_editor() {
    let mut e = Editor {
        surface: Surface::Workspace,
        name: "Studio".into(),
        address: "https://studio.example.org".into(),
        reveal: true,
        ..Default::default()
    };
    assert!(!e.input(Field::HostName).unwrap().2);
    assert!(!e.input(Field::HostAddress).unwrap().2);
    e.address.push_str("?token=fixture");
    assert!(e.input(Field::HostAddress).unwrap().2);
    assert!(e.input(Field::HostToken).unwrap().2);
    e.menu = Some(ImportMenu::default());
    assert!(e.input(Field::HostName).is_none());
    e.menu = None;
    e.saving = true;
    assert!(e.input(Field::HostName).is_none());
    e.saving = false;
    e.dismiss(Instant::now());
    assert!(e.input(Field::HostName).is_none());
}

#[test]
fn host_editor_press_cannot_cross_menus_commits_or_sheet_instances() {
    let generation = Uuid::new_v4();
    let mut e = Editor { generation, ..Default::default() };
    assert!(EditorButton::Import.active(&e, generation));
    assert!(!EditorButton::Submit.active(&e, generation));
    e.menu = Some(ImportMenu::default());
    assert!(!EditorButton::Import.active(&e, generation));
    assert!(!EditorButton::Cancel.active(&e, generation));
    e.menu = None;
    e.saving = true;
    assert!(!EditorButton::Import.active(&e, generation));
    assert!(EditorButton::Cancel.active(&e, generation));
    e.committing = true;
    assert!(!EditorButton::Cancel.active(&e, generation));
    e.committing = false;
    assert!(!EditorButton::Cancel.active(&e, Uuid::new_v4()));
    e.dismiss(Instant::now());
    assert!(!EditorButton::Cancel.active(&e, generation));
}

#[test]
fn host_token_eye_tracks_edits_imports_and_route_replacements() {
    let generation = Uuid::new_v4();
    let mut e = Editor {
        generation,
        address: "https://host.example".into(),
        token: "fixture".into(),
        routes: vec!["https://host.example".into(), "https://direct.example".into()],
        ..Default::default()
    };
    let first = EditorButton::Reveal(e.token_revision);
    assert!(first.active(&e, generation));
    e.token.push('2');
    e.edited_token();
    assert!(!first.active(&e, generation));
    let edited = EditorButton::Reveal(e.token_revision);
    assert!(edited.active(&e, generation));
    e.reveal = true;
    let pair = ParsedRemoteAddress::parse("https://host.example/mobile?token=replaced").unwrap();
    assert_eq!(e.accept_pairing(pair, Language::English), None);
    assert!(!e.reveal && !edited.active(&e, generation));
    let imported = EditorButton::Reveal(e.token_revision);
    assert!(imported.active(&e, generation));
    e.select_route(1);
    e.select_route(0);
    assert!(!imported.active(&e, generation));
    let current = EditorButton::Reveal(e.token_revision);
    assert!(current.active(&e, generation));
    e.menu = Some(ImportMenu::default());
    assert!(!current.active(&e, generation));
    e.menu = None;
    e.saving = true;
    assert!(!current.active(&e, generation));
    e.saving = false;
    e.token = "a\u{301}👩‍💻".into();
    e.dismiss(Instant::now());
    assert_eq!(e.token, "••");
    assert!(!current.active(&e, generation));
}

#[test]
fn pairing_accepts_the_first_recognized_address_without_reusing_another_hosts_token() {
    let next = first_pairing([
        "not a pairing link".into(),
        "http://bad:99999".into(),
        "studio.example:17777".into(),
        "https://ignored.example/mobile?token=later".into(),
    ]).unwrap();
    assert_eq!(next.kind, RemoteHostKind::Http);
    let mut e = Editor {
        address: "https://old.example".into(),
        token: "old".into(),
        reveal: true,
        peer_control: true,
        ..Default::default()
    };
    assert_eq!(e.accept_pairing(next, Language::English), Some(Field::HostToken));
    assert!(e.token.is_empty() && e.token_missing() && !e.peer_control && !e.reveal);
    assert_eq!(e.address, "http://studio.example:17777");
    e.token = "typed".into();
    let same = ParsedRemoteAddress::parse("ws://studio.example:17777/v1/ws").unwrap();
    assert_eq!(e.accept_pairing(same, Language::English), Some(Field::HostToken));
    assert_eq!(e.token, "typed");
    let new = ParsedRemoteAddress::parse("https://relay.example/t/Studio_12/mobile?token=demo%2B").unwrap();
    assert_eq!(e.accept_pairing(new, Language::English), None);
    assert_eq!(e.token, "demo+");
    assert!(!e.note.as_ref().unwrap().contains("demo"));
    let other = ParsedRemoteAddress::parse("https://relay.example/t/studio_12").unwrap();
    assert_eq!(e.accept_pairing(other, Language::English), Some(Field::HostToken));
    assert!(e.token_missing());
    let ssh = ParsedRemoteAddress::parse("ssh://me@studio").unwrap();
    assert_eq!(e.accept_pairing(ssh, Language::English), None);
    assert!(!e.fields().contains(&Field::HostToken));
    assert!(!e.disabled());
    assert!(first_pairing(["invalid input?token=demo".into()]).unwrap_err().find("demo").is_none());
}

#[test]
fn pairing_preserves_the_live_field_except_when_a_token_needs_attention() {
    let mut form = State::default();
    form.editor = Some(Editor { name: "Studio".into(), ..Default::default() });
    let import = |form: &mut State, address: &str| {
        let request = form.editor.as_mut().unwrap().begin_import().unwrap();
        assert!(form.finish_import(request, ParsedRemoteAddress::parse_input(address), Language::English));
    };
    form.focus = Some(Field::HostAddress);
    import(&mut form, "https://example.test/mobile?token=fixture");
    assert_eq!(form.focus, Some(Field::HostAddress));
    let (line, value, _) = form.active_line().unwrap();
    assert_eq!(value, "https://example.test");
    assert_eq!(line.selected(value), value.len()..value.len());

    form.focus = Some(Field::HostName);
    let (line, value, _) = form.active_line().unwrap();
    line.focus(value, true);
    line.mark(value, None, "jian", Some(4..4));
    import(&mut form, "https://another.example/mobile?token=fixture");
    assert_eq!(form.focus, Some(Field::HostName));
    let (line, value, _) = form.active_line().unwrap();
    assert_eq!(line.marked(value), Some(0..4));
    assert_eq!(line.selected(value), 0..6);
    import(&mut form, "https://studio.example");
    assert_eq!(form.focus, Some(Field::HostToken));
    assert!(form.editor.as_ref().unwrap().token_missing());
    import(&mut form, "ssh://studio.example");
    assert_eq!(form.focus, Some(Field::HostName));
    assert!(form.active_line().is_some());
}

#[test]
fn older_pairing_prompts_and_decodes_cannot_replace_the_current_draft() {
    let mut form = State::default();
    form.editor = Some(Editor { address: "studio:17777".into(), ..Default::default() });
    form.focus = Some(Field::HostAddress);
    let first = form.editor.as_mut().unwrap().begin_import().unwrap();
    let second = form.editor.as_mut().unwrap().begin_import().unwrap();
    let result = || ParsedRemoteAddress::parse_input("https://other.example/mobile?token=fixture");
    assert!(!form.editor.as_ref().unwrap().importing(first));
    assert!(!form.finish_import(first, result(), Language::English));
    assert!(form.editor.as_ref().unwrap().importing(second));
    assert!(form.finish_import(second, Err("No QR code found in that image."), Language::English));
    assert!(!form.finish_import(second, result(), Language::English));
    let editor = form.editor.as_ref().unwrap();
    assert_eq!(editor.address, "studio:17777");
    assert_eq!(editor.error, Some("No QR code found in that image."));
    assert_eq!(form.focus, Some(Field::HostAddress));

    for field in [Field::HostAddress, Field::HostToken] {
        form.focus = Some(field);
        let request = form.editor.as_mut().unwrap().begin_import().unwrap();
        form.host_preedit_started();
        let (line, text, _) = form.active_line().unwrap();
        line.mark(text, None, "ni", Some(2..2));
        assert!(!form.finish_import(request, result(), Language::English));
        let (line, text, _) = form.active_line().unwrap();
        assert!(line.marked(text).is_some());
        line.blur();
    }
}

#[test]
fn slow_pairing_import_cannot_replace_a_later_edit_or_submit_the_old_destination() {
    for field in [Field::HostToken, Field::HostAddress] {
        let mut s = State::default();
        let mut e = Editor {
            address: "studio:17777".into(),
            token: "typed".into(),
            ..Default::default()
        };
        assert!(!e.disabled());
        e.pending = Some(Uuid::new_v4());
        assert!(e.disabled());
        s.editor = Some(e);
        s.focus = Some(field);
        s.commit_line(None, "a");
        assert!(s.editor.as_ref().unwrap().pending.is_none());
    }
}

#[test]
fn pairing_image_and_destination_changes() {
    let code =
        qrcode::QrCode::new("https://relay.example/t/studio_123/mobile?token=local-demo").unwrap();
    let w = (code.width() + 8) as u32 * 5;
    let img = image::GrayImage::from_fn(w, w, |x, y| {
        let (x, y) = ((x / 5) as usize, (y / 5) as usize);
        let dark = x >= 4
            && y >= 4
            && x < code.width() + 4
            && y < code.width() + 4
            && code[(x - 4, y - 4)] == qrcode::Color::Dark;
        image::Luma([if dark { 0 } else { 255 }])
    });
    let mut encoded = std::io::Cursor::new(Vec::new());
    img.write_to(&mut encoded, image::ImageFormat::Png).unwrap();
    let v = read_code(Source::Image(encoded.into_inner())).unwrap();
    assert_eq!(v.normalized_address, "https://relay.example/t/studio_123");
    assert_eq!(v.extracted_token.as_deref(), Some("local-demo"));
    assert!(read_code(Source::Image(vec![0, 1, 2])).is_err());
    let mut e = Editor {
        address: "https://host/mobile?token=demo".into(),
        ..Default::default()
    };
    e.address_changed("", true);
    assert_eq!(e.address, "https://host");
    assert!(!e.disabled());
    e.address = "https://other".into();
    e.address_changed("https://host", false);
    assert!(e.token.is_empty() && e.disabled());
    e.address = "ssh://demo@host".into();
    assert!(!e.disabled() && !e.web());
}

#[cfg(all(windows, feature = "visual-tests"))]
impl FugueWorkspace {
    pub(in crate::workspace_view) fn fixture_peer_control(&self) -> bool {
        self.services.editor.as_ref().expect("host editor is open").peer_control
    }
    pub(in crate::workspace_view) fn check_host_name(&self, name: &str) {
        let editor = self.services.editor.as_ref().expect("open host sheet");
        assert_eq!(editor.name, name);
        assert!(editor.address.is_empty() && !editor.saving);
        assert_eq!(self.services.focus, Some(Field::HostName));
    }
    pub(in crate::workspace_view) fn fixture_route(&self, selected: usize, required: bool) {
        let e = self.services.editor.as_ref().expect("relay editor");
        assert!(e.token.is_empty() && !e.reveal);
        assert_eq!(e.selected_route(), Some(selected));
        assert_eq!(e.required(), required);
        assert_eq!(e.disabled(), required);
    }
    pub(in crate::workspace_view) fn fixture_route_position(&self, held: Option<bool>) -> f32 {
        let e = self.services.editor.as_ref().unwrap();
        let key = e.route_button(1).key(e.generation);
        assert_eq!(self.switches.pressed.held(&key), held);
        assert_eq!(self.services.focus, Some(Field::HostName));
        e.route_position(e.selected_route()).unwrap()
    }

    pub(in crate::workspace_view) fn fixture_host_eye(&self, held: Option<bool>, visible: bool) {
        let e = self.services.editor.as_ref().unwrap();
        let key = EditorButton::Reveal(e.token_revision).key(e.generation);
        assert_eq!(self.switches.pressed.held(&key), held);
        assert_eq!(e.reveal, visible);
        assert_eq!(self.services.focus, Some(Field::HostToken));
    }

    pub(in crate::workspace_view) fn fixture_qr_menu(&self, expected: Option<Option<usize>>) {
        let form = &self.services;
        let e = form.editor.as_ref().expect("QR menu dismissed the whole sheet");
        assert_eq!(e.menu.as_ref().map(|m| m.selected), expected);
        assert!(form.focus == Some(Field::HostAddress), "menu click reached the name field");
        assert_eq!(form.blocks_text_input(), expected.is_some());
        assert!(e.address.is_empty() && e.token.is_empty() && e.name.is_empty());
        assert!(e.error.is_none() && e.pending.is_none());
    }

    pub(in crate::workspace_view) fn fixture_cancel_import(&mut self, cx: &mut Context<Self>) {
        self.fixture_import_pairing(cx);
        self.cancel_host(Surface::Settings, cx);
        self.edit_host(None, String::new(), String::new(), cx);
    }
    pub(in crate::workspace_view) fn fixture_pairing_done(&self) -> bool {
        let e = self.services.editor.as_ref().unwrap();
        assert!(e.error.is_none(), "QR import failed: {:?}", e.error);
        !e.address.is_empty()
    }
    pub(in crate::workspace_view) fn fixture_import_pairing(&mut self, cx: &mut Context<Self>) {
        let file = std::path::PathBuf::from(std::env::var_os("FUGUE_GPUI_DEV_DIR").unwrap())
            .join("settings-remoteHosts-lan.png");
        assert!(file.is_file());
        self.import_pairing(Surface::Settings, Source::File(file), cx);
    }
}

#[cfg(all(windows, feature = "visual-tests"))]
impl FugueWorkspace {
    pub(in crate::workspace_view) fn fixture_recovered_host(&self, name:&str) {
        let editor=self.services.editor.as_ref().expect("reconnected host editor");
        assert_eq!(editor.name,name);
        assert!(!editor.address.is_empty() && !editor.reveal && !editor.saving);
    }
    pub(in crate::workspace_view) fn fixture_submit_host(
        &mut self,
        address: &str,
        token: &str,
        name: &str,
    ) {
        let e = self.services.editor.as_mut().expect("Host sheet");
        e.address = address.into();
        e.name = name.into();
        e.token = token.into();
        assert!(!e.disabled());
    }
    pub(in crate::workspace_view) fn fixture_editing_host(&self, id: Uuid) -> bool {
        self.workspace_host.as_ref().and_then(|form| form.editor.as_ref())
            .is_some_and(|e| e.id == Some(id) && e.surface == Surface::Workspace)
    }
    pub(in crate::workspace_view) fn fixture_host_error_is(&self, expected: &str) -> bool {
        self.fixture_form_error()
            && self.services.editor.as_ref().and_then(|e| e.error) == Some(expected)
    }
    pub(in crate::workspace_view) fn fixture_form_error(&self) -> bool {
        self.services
            .editor
            .as_ref()
            .is_some_and(|e| !e.saving && e.error.is_some() && !e.reveal)
    }
}

#[test]
fn discovered_routes_follow_the_normalized_address() {
    let mut editor = Editor {
        address: " wss://Relay.example/t/demo_1234/ ".into(),
        optional: true,
        routes: vec![
            "https://relay.example/t/demo_1234".into(),
            "http://machine:17777".into(),
        ],
        token: "per-endpoint".into(),
        reveal: true,
        ..Default::default()
    };
    assert_eq!(editor.selected_route(), Some(0));
    assert!(!editor.required());
    editor.select_route(1);
    assert!(editor.token.is_empty() && !editor.reveal && !editor.disabled());
    assert_eq!(editor.selected_route(), Some(1));
    editor.address = "http://other".into();
    assert!(editor.selected_route().is_none() && editor.disabled());
    editor.saving = true;
    editor.select_route(0);
    assert_eq!(editor.address, "http://other");
}

#[test]
fn route_slide_reverses_from_the_last_paint_and_stops_when_motion_is_off() {
    let mut e = Editor {
        routes: vec!["https://relay.example".into(), "http://direct.example".into()],
        address: "https://relay.example".into(),
        ..Default::default()
    };
    let pos = |e: &Editor| e.route_position(e.selected_route()).unwrap();
    e.select_route(1);
    let start = e.route_slide.unwrap().started;
    assert_eq!(pos(&e), 0.);
    assert_eq!(e.selected_route(), Some(1));
    assert!(e.advance(start + Duration::from_millis(80), true));
    assert!((pos(&e) - 0.5).abs() < 0.001);
    e.select_route(0);
    let back = e.route_slide.unwrap().started;
    assert!((pos(&e) - 0.5).abs() < 0.001);
    assert!(e.advance(back + Duration::from_millis(80), true));
    assert!((pos(&e) - 0.25).abs() < 0.001);
    assert!(!e.advance(back + Duration::from_millis(160), true));
    assert_eq!(pos(&e), 0.);
    e.select_route(1);
    assert!(!e.advance(Instant::now(), false));
    assert_eq!(pos(&e), 1.);
    e.select_route(0);
    e.route_inactive = true;
    assert!(!e.advance(Instant::now(), true));
    assert_eq!(pos(&e), 0.);
}

#[test]
fn current_route_preserves_input_and_a_custom_address_cancels_the_slide() {
    let mut e = Editor {
        address: "wss://relay.example/".into(),
        token: "fixture".into(),
        routes: vec!["https://relay.example".into(), "http://direct.example".into()],
        pending: Some(Uuid::new_v4()),
        ..Default::default()
    };
    e.lines[0].focus(&e.address, true);
    let pending = e.pending;
    e.select_route(0);
    assert_eq!(e.pending, pending);
    assert_eq!(e.address, "wss://relay.example/");
    assert_eq!(e.lines[0].selected(&e.address), 0..e.address.len());
    assert!(e.route_slide.is_none());
    e.menu = Some(ImportMenu::default());
    e.select_route(1);
    assert_eq!(e.selected_route(), Some(0));
    e.menu = None;
    e.select_route(1);
    assert!(e.route_slide.is_some() && e.pending.is_none());
    let old = std::mem::replace(&mut e.address, "http://another.example".into());
    e.address_changed(&old, false);
    assert!(e.route_slide.is_none() && e.route_position(e.selected_route()).is_none());
    e.select_route(0);
    assert_eq!(e.selected_route(), Some(0));
    assert!(e.route_slide.is_none());
}

#[test]
fn qr_import_cancels_the_route_slide_press_and_parked_name_composition() {
    let mut e = Editor {
        routes: vec!["https://relay.example".into(), "http://direct.example".into()],
        address: "https://relay.example".into(),
        name: "Studio".into(),
        ..Default::default()
    };
    e.select_route(1);
    let held = e.route_button(0);
    assert!(held.active(&e, e.generation));
    assert!(e.route_slide.is_some());
    let (line, value, _) = e.line(Field::HostName).unwrap();
    line.mark(value, None, "jian", Some(4..4));
    let pair = ParsedRemoteAddress::parse("https://new.example").unwrap();
    assert_eq!(e.accept_pairing(pair, Language::English), Some(Field::HostToken));
    assert!(!held.active(&e, e.generation) && e.route_slide.is_none());
    assert!(e.selected_route().is_none());
    let (line, value, _) = e.line(Field::HostName).unwrap();
    assert_eq!(value, "Studio");
    assert!(line.marked(value).is_none());
}

#[test]
fn host_sheet_reverses_from_its_rendered_position_and_obeys_reduced_motion() {
    let start = Instant::now();
    let middle = start + Duration::from_millis(90);
    let mut editor = Editor {
        started: Some(start), reveal: true, menu: Some(ImportMenu::default()), token: "fixture".into(),
        pending: Some(Uuid::new_v4()), ..Default::default()
    };
    assert!(editor.advance(middle, true));
    let pos = editor.progress;
    assert!((pos - 0.875).abs() < 0.001);
    editor.dismiss(middle);
    assert!(editor.menu.is_none() && !editor.reveal && editor.pending.is_none());
    assert_eq!(editor.token, "•••••••");
    assert!(editor.advance(middle, true));
    assert_eq!(editor.progress, pos);
    assert!(editor.advance(middle + Duration::from_millis(80), true));
    assert!((editor.progress - pos / 2.).abs() < 0.001);
    assert!(!editor.advance(middle + Duration::from_millis(160), true));
    assert_eq!(editor.progress, 0.);
    let mut immediate = Editor { started: Some(start), ..Default::default() };
    assert!(!immediate.advance(start, false));
    assert_eq!(immediate.progress, 1.);
    immediate.dismiss(start);
    assert!(!immediate.advance(start, false));
    assert_eq!(immediate.progress, 0.);
}

#[test]
fn host_sheet_keeps_selection_but_closes_popups_and_preedit_on_deactivation() {
    let mut state = State::default();
    state.editor = Some(Editor { name: "Studio".into(), reveal: true, ..Default::default() });
    state.focus = Some(Field::HostName);
    let (line, text, _) = state.active_line().unwrap();
    line.focus(text, true);
    line.mark(text, None, "中文", Some(1..1));
    state.editor.as_mut().unwrap().menu = Some(ImportMenu::default());
    assert!(state.blocks_text_input());
    state.deactivate();
    assert_eq!(state.focus, Some(Field::HostName));
    assert!(!state.blocks_text_input());
    assert!(!state.editor.as_ref().unwrap().reveal);
    let (line, text, _) = state.active_line().unwrap();
    assert_eq!(line.marked(text), None);
    assert_eq!(line.selected(text), 0..text.len());
    state.disconnected();
    assert!(!state.has_input() && state.active_line().is_none());
    assert!(state.suspends_implicit_search(false));
    assert!(!state.suspends_implicit_search(true));
    state.reconnected(SettingsTab::RemoteHosts);
    assert!(!state.has_input() && state.active_line().is_none());
    assert!(state.suspends_implicit_search(false));
    state.finish_read(None);
    assert!(!state.suspends_implicit_search(false));
    assert!(state.has_input());
    let (line, text, _) = state.active_line().unwrap();
    assert_eq!(line.selected(text), 0..text.len());
    state.closing_editor = state.editor.take();
    assert!(state.blocks_text_input());
    assert!(!state.can_navigate_externally(Language::English));
}

#[test]
fn host_submission_reports_the_address_problem_without_echoing_input() {
    for (address, message) in [
        ("bad host:17777", "Host address cannot contain spaces."),
        ("ssh://demo@host:0", "Enter a valid SSH address, such as ssh://user@host."),
        ("https://example.test:0", "Enter a valid HTTP or HTTPS address, such as http://10.0.0.5:17777."),
        ("https://example.test/t/short?token=fixture-only", "Invalid relay tunnel identifier."),
        ("host:90000", "Enter host:port, an HTTP or HTTPS URL, or an ssh:// login."),
    ] {
        let mut e = Editor {
            address: address.into(),
            name: "Studio".into(),
            ..Default::default()
        };
        assert!(!e.disabled());
        let error = e.record().err().expect("invalid address");
        assert_eq!(error, message);
        assert_eq!(ParsedRemoteAddress::parse(address).unwrap_err().to_string(), message);
        assert_ne!(Language::SimplifiedChinese.text(error), message);
        assert_eq!(e.address, address);
        e.error = Some(error);
        e.address = "studio:17777".into();
        e.address_changed(address, true);
        assert!(e.error.is_none());
        assert_eq!(e.name, "Studio");
        assert_eq!(e.record().unwrap().address, "http://studio:17777");
    }
}

#[test]
fn host_form_edits_utf16_and_masks_pairing_secrets() {
    let mut state = State::default();
    state.editor = Some(Editor::default());
    state.focus = Some(Field::HostName);
    assert!(state.commit_line(None, "Studio🖥机器"));
    assert!(state.commit_line(Some(6..8), "工作"));
    assert_eq!(state.editor.as_ref().unwrap().name, "Studio工作机器");
    state.focus = Some(Field::HostAddress);
    state.commit_line(None, "https://pc/mobile?token=fixture-only");
    {
        let (line, address, secret) = state.active_line().unwrap();
        assert!(!secret);
        assert_eq!(address, "https://pc");
        assert_eq!(line.selected(address), 10..10);
    }
    state.focus = Some(Field::HostToken);
    let (_, token, secret) = state.active_line().unwrap();
    assert!(secret);
    assert_eq!(token, "fixture-only");
    state.focus = Some(Field::HostAddress);
    state.commit_line(Some(8..10), "build");
    let editor = state.editor.as_ref().unwrap();
    assert_eq!(editor.address, "https://build");
    assert!(editor.token.is_empty() && editor.token_missing());
}
