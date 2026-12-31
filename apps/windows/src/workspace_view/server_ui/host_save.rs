//! Terminal verifies a host before attaching. The standalone server settings
//! editor writes to the shared registry, including hosts that are offline.
use super::*;
use crate::remote::RegistrySnapshot;

struct Answer {
    client: Arc<FugueClient>,
    events: tokio::sync::mpsc::UnboundedReceiver<ClientNotification>,
    info: ServerInfoSummary,
    sessions: Vec<SessionSnapshot>,
}

impl Answer {
    fn connect(record: &RemoteHostRecord) -> anyhow::Result<Self> {
        let (client, events) = FugueClient::connect_remote(record)?;
        let info = client.fetch_info()?;
        let sessions = client.fetch_state()?.sessions;
        Ok(Self {
            client,
            events,
            info,
            sessions,
        })
    }
}

const SAVE_ERROR: &str = "Could not save the remote host.";
const CHANGED: &str =
    "This host changed while you were editing it. Reopen the editor to try again.";

#[derive(Clone, Copy)]
struct WriteOptions {
    editing: bool,
    peer_control: Option<bool>,
    keep_token: bool,
}

impl WriteOptions {
    fn params(self, record: &RemoteHostRecord) -> serde_json::Value {
        let mut params = RegistrySnapshot::params(record);
        if self.keep_token {
            params.as_object_mut().unwrap().remove("token");
        } else if self.editing {
            params["token"] = json!(record.token.as_deref().unwrap_or_default());
        }
        if let Some(allow) = self.peer_control {
            params["allow_peer_control"] = json!(allow);
        }
        params
    }
}

async fn save(
    registry: Option<Arc<FugueClient>>,
    record: RemoteHostRecord,
    options: WriteOptions,
) -> Result<RemoteHostRecord, &'static str> {
    let Some(client) = registry else {
        return Ok(record);
    };
    let params = options.params(&record);
    let method = if options.editing {
        "remote_hosts.update"
    } else {
        "remote_hosts.add"
    };
    let result = client
        .call_rpc_async(method, params)
        .await
        .map_err(|_| SAVE_ERROR)?;
    saved_host(&record.address, &result)
}

fn saved_host(address: &str, result: &serde_json::Value) -> Result<RemoteHostRecord, &'static str> {
    // An existing entry for the same endpoint may use another id.
    let saved = RegistrySnapshot::decode(json!({"hosts":[result["host"]]}))
        .map_err(|_| SAVE_ERROR)?
        .hosts
        .into_iter()
        .next()
        .ok_or(SAVE_ERROR)?;
    if saved.address != address {
        return Err(CHANGED);
    }
    Ok(saved)
}

#[derive(Clone, Copy)]
enum Submission {
    Editor(Surface, Uuid),
    Palette(Uuid),
}

impl Submission {
    fn current(self, workspace: &FugueWorkspace) -> bool {
        match self {
            Self::Editor(surface, id) => surface.form(workspace).and_then(|s| s.editor.as_ref())
                .is_some_and(|e| e.generation == id && e.saving),
            Self::Palette(id) => matches!(&workspace.overlay,
                ActiveOverlay::Hosts(page) if page.pending == Some(id)),
        }
    }

    fn fail(self, workspace: &mut FugueWorkspace, error: &'static str, cx: &mut Context<FugueWorkspace>) {
        if !self.current(workspace) {
            return;
        }
        match self {
            Self::Editor(surface, id) => {
                let Some(e) = surface.editor_mut(workspace, id) else { return };
                e.saving = false;
                e.committing = false;
                e.error = Some(error);
            }
            Self::Palette(id) => {
                let message = workspace.tr(error).to_owned();
                if let ActiveOverlay::Hosts(page) = &mut workspace.overlay {
                    page.failed(id, message);
                }
            }
        }
        cx.notify();
    }
}

impl Editor {
    fn still_current(
        &self, record: Option<&RemoteHostRecord>, server_only: bool, shared: bool, allowed: bool,
    ) -> bool {
        let Some(record) = record else { return false };
        if server_only {
            shared && self.saved == Some(SavedHost::read(record, allowed))
        } else {
            self.original.as_ref() == Some(record)
        }
    }
}

impl FugueWorkspace {
    pub(in crate::workspace_view) fn submit_palette_host(
        &mut self, record: RemoteHostRecord, cx: &mut Context<Self>,
    ) {
        let ActiveOverlay::Hosts(page) = &mut self.overlay else { return };
        if page.kind != host_palette::Kind::Add || page.pending.is_some() {
            return;
        }
        let id = Uuid::new_v4();
        page.pending = Some(id);
        page.error = None;
        let options = WriteOptions {
            editing: self.registry.borrow().shared(record.id),
            peer_control: None,
            keep_token: false,
        };
        self.save_checked_host(Submission::Palette(id), record, options, true, cx);
    }

    pub(super) fn submit_editor(&mut self, surface: Surface, cx: &mut Context<Self>) {
        let shared = self.registry_client();
        let form = match surface {
            Surface::Settings => &mut self.services,
            Surface::Workspace => {
                let Some(form) = self.workspace_host.as_deref_mut() else { return };
                form
            }
        };
        let Some(e) = &mut form.editor else {
            return;
        };
        if e.disabled() {
            return;
        }
        let mut record = match e.record() {
            Ok(record) => record,
            Err(message) => {
                e.error = Some(message);
                cx.notify();
                return;
            }
        };
        if self.search.server_only && shared.is_none() {
            e.error = Some(SAVE_ERROR);
            cx.notify();
            return;
        }
        if let Some(old) = self
            .remote_hosts
            .iter()
            .find(|h| h.record.address == record.address)
        {
            if e.id.is_some_and(|id| id != old.record.id)
                || self.search.server_only && e.id.is_none()
            {
                e.error = Some("That address is already in use.");
                cx.notify();
                return;
            }
            record.id = old.record.id;
        }
        let original = self
            .remote_hosts
            .iter()
            .find(|h| h.record.id == record.id)
            .map(|h| h.record.clone());
        let adding = e.id.is_none();
        let settings_only = self.search.server_only;
        let allowed = self.registry.borrow().allows_peer_control(record.id);
        let editing = self.registry.borrow().shared(record.id);
        if !adding && !e.still_current(original.as_ref(), settings_only, editing, allowed) {
            e.error = Some(CHANGED);
            cx.notify();
            return;
        }
        let options = WriteOptions {
            editing,
            // An unrelated rename must not restore a permission another
            // client revoked while its notification is still in flight.
            peer_control: (settings_only
                && (adding
                    || e.peer_control != allowed
                    || original
                        .as_ref()
                        .is_some_and(|old| old.address != record.address)))
            .then_some(e.peer_control),
            keep_token: settings_only && e.keeps_saved_token(),
        };
        let submission = Submission::Editor(surface, e.generation);
        e.pending = None;
        e.saving = true;
        e.menu = None;
        e.error = None;
        form.blur();
        self.save_checked_host(submission, record, options, adding, cx);
    }

    fn save_checked_host(
        &mut self, submission: Submission, record: RemoteHostRecord,
        options: WriteOptions, adding: bool, cx: &mut Context<Self>,
    ) {
        let shared = self.registry_client();
        let origin = shared.as_ref().map(Arc::downgrade);
        let same_registry = move |workspace: &Self| {
            if matches!(submission, Submission::Editor(Surface::Settings, _)) && workspace.services.unavailable() {
                return false;
            }
            match (&origin, workspace.registry_client()) {
                (Some(old), Some(current)) => current.is_connected() && old.ptr_eq(&Arc::downgrade(&current)),
                (None, None) => !workspace.search.server_only,
                _ => false,
            }
        };
        let original = self.remote_hosts.iter()
            .find(|h| h.record.id == record.id).map(|h| h.record.clone());
        let settings_only = self.search.server_only;
        let allowed = self.registry.borrow().allows_peer_control(record.id);
        let settings_source = if adding && matches!(submission, Submission::Editor(Surface::Settings, _)) {
            self.settings_source()
        } else {
            None
        };
        let selection = session_launch::Selection::capture(self, settings_source);
        let needs_connection = !settings_only
            && (adding || original.as_ref().is_none_or(|old| !old.same_connection(&record)));
        cx.notify();
        cx.spawn(async move |weak, cx| {
            let mut answer = None;
            if needs_connection {
                let candidate = record.clone();
                let result = cx
                    .background_executor()
                    .spawn(async move { Answer::connect(&candidate) })
                    .await;
                match result {
                    Ok(checked) => answer = Some(checked),
                    Err(error) => {
                        let message = crate::remote::connection_problem(record.kind, &error);
                        let _ = weak.update(cx, |this, cx| {
                            submission.fail(this, message, cx)
                        });
                        return;
                    }
                }
            }
            // Ignore a dismissed form or a concurrent registry edit. A change
            // notification from our own write must not start another connection.
            let pending = weak.update(cx, |this, cx| {
                if !submission.current(this) {
                    return None;
                }
                if !same_registry(this) {
                    submission.fail(this, SAVE_ERROR, cx);
                    return None;
                }
                if this
                    .remote_hosts
                    .iter()
                    .find(|h| h.record.id == record.id)
                    .map(|h| &h.record)
                    != original.as_ref()
                    || settings_only
                        && this.registry.borrow().allows_peer_control(record.id) != allowed
                {
                    submission.fail(this, CHANGED, cx);
                    return None;
                }
                // Once the RPC is issued it can commit independently of the window.
                if let Submission::Editor(surface, id) = submission {
                    surface.editor_mut(this, id)?.committing = true;
                }
                let guard = this.registry.clone();
                guard.borrow_mut().begin_write();
                Some(guard)
            });
            let Ok(Some(guard)) = pending else { return };
            let local = shared.is_none();
            let saved = crate::remote::runtime()
                .spawn(save(shared, record, options))
                .await
                .unwrap_or(Err(SAVE_ERROR));
            let deferred = guard.borrow_mut().end_write();
            let _ = weak.update(cx, |this, cx| {
                if !std::rc::Rc::ptr_eq(&guard, &this.registry) || !same_registry(this) {
                    // A new connection may have deferred its initial snapshot
                    // behind this write. Read it again without installing the old reply.
                    this.request_registry("remote_hosts.list", json!({}));
                    submission.fail(this, SAVE_ERROR, cx);
                    return;
                }
                if !submission.current(this) {
                    // Escape while the registry was writing cannot undo its
                    // transaction. Reconcile saved records without creating a
                    // session, stealing focus or dismissing the next palette.
                    if !local {
                        this.request_registry("remote_hosts.list", json!({}));
                    }
                    if let Some(snapshot) = deferred {
                        this.accept_registry(snapshot, false);
                    }
                    cx.notify();
                    return;
                }
                match saved {
                    Err(error) => submission.fail(this, error, cx),
                    Ok(record) => {
                        if let Some(mut connected) = answer {
                            this.disconnect_remote_host(record.id);
                            let client = Arc::get_mut(&mut connected.client)
                                .expect("unpublished connection");
                            client.host_id = Some(record.id);
                            client.host_name = Some(record.display_name());
                            let attempt = this.registry.borrow_mut().begin(record.id);
                            let _ = this.async_tx.send(AsyncEvent::RemoteConnected {
                                attempt,
                                origin: HostOrigin::Editor,
                                selection,
                                record,
                                client: connected.client,
                                info: connected.info,
                                sessions: connected.sessions,
                                notif_rx: connected.events,
                                requested: if adding { HostSession::OpenFirst } else { HostSession::Attach },
                            });
                            this.poll_async_events(cx);
                        } else if let Some(host) = this
                            .remote_hosts
                            .iter_mut()
                            .find(|h| h.record.id == record.id)
                        {
                            host.record = record;
                            this.sync_host_labels();
                        }
                        if local {
                            this.persist_remote_hosts()
                        } else {
                            this.request_registry("remote_hosts.list", json!({}));
                        }
                        if submission.current(this) {
                            match submission {
                                Submission::Editor(surface, _) => this.cancel_host(surface, cx),
                                Submission::Palette(_) => this.overlay = ActiveOverlay::None,
                            }
                        }
                    }
                }
                if let Some(snapshot) = deferred {
                    this.accept_registry(snapshot, false)
                }
                cx.notify()
            });
        })
        .detach();
    }

}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_submission_requires_the_acknowledged_endpoint_and_uses_its_identity() {
        let id = Uuid::new_v4();
        let endpoint = "https://studio.example";
        let reply = json!({"host": {"id": id, "address": endpoint, "name": "Studio"}});
        let saved = saved_host(endpoint, &reply).unwrap();
        assert_eq!(saved.id, id);
        assert_eq!(saved.label, "Studio");
        assert_eq!(saved_host("https://other.example", &reply).err(), Some(CHANGED));
        assert_eq!(saved_host(endpoint, &json!({"ok": true})).err(), Some(SAVE_ERROR));
    }

    #[test]
    fn editing_permissions_and_saved_tokens_are_scoped_to_the_server_form() {
        let record = RemoteHostRecord {
            id: Uuid::new_v4(),
            label: "Studio".into(),
            address: "https://studio.example".into(),
            kind: RemoteHostKind::Https,
            token: Some("fixture".into()),
        };
        let terminal = WriteOptions {
            editing: true,
            peer_control: None,
            keep_token: false,
        };
        let params = terminal.params(&record);
        assert!(params.get("allow_peer_control").is_none());
        assert!(params["token"] == "fixture");
        for enabled in [true, false] {
            let helper = WriteOptions {
                editing: true,
                peer_control: Some(enabled),
                keep_token: true,
            };
            let params = helper.params(&record);
            assert!(params.get("token").is_none());
            assert_eq!(params["allow_peer_control"], enabled);
        }
        let empty = RemoteHostRecord {
            token: None,
            ..record
        };
        assert_eq!(terminal.params(&empty)["token"], "");
    }

    #[test]
    fn a_stale_terminal_draft_cannot_replace_a_renamed_or_reconnected_host() {
        let mut record = RemoteHostRecord {
            id: Uuid::new_v4(), label: "Studio".into(), address: "https://studio.example".into(),
            token: Some("fixture".into()), kind: RemoteHostKind::Https,
        };
        let editor = Editor {
            id: Some(record.id), original: Some(record.clone()), ..Default::default()
        };
        assert!(editor.still_current(Some(&record), false, true, false));
        assert!(editor.still_current(Some(&record), false, false, true));
        assert!(!editor.still_current(None, false, true, false));
        record.label = "Changed in another window".into();
        assert!(!editor.still_current(Some(&record), false, true, false));
        record.label = "Studio".into();
        record.token = Some("updated".into());
        assert!(!editor.still_current(Some(&record), false, true, false));
    }

    #[test]
    fn changing_destination_drops_the_previous_permission_and_token() {
        let original = RemoteHostRecord {
            id: Uuid::new_v4(),
            label: "Studio".into(),
            address: "https://studio.example".into(),
            token: Some("fixture".into()),
            kind: RemoteHostKind::Https,
        };
        let mut e = Editor {
            id: Some(original.id),
            address: original.address.clone(),
            name: original.label.clone(),
            peer_control: true,
            saved: Some(SavedHost::read(&original, true)),
            ..Default::default()
        };
        assert!(e.keeps_saved_token());
        assert!(e.saved != Some(SavedHost::read(&original, false)));
        e.token_edited = true;
        e.token = "replacement".into();
        assert!(!e.keeps_saved_token());
        e.address = "https://other.example".into();
        e.address_changed(&original.address, false);
        assert!(e.token.is_empty() && !e.peer_control && !e.keeps_saved_token());
        e.peer_control = true;
        e.address = "https://third.example/mobile?token=fixture".into();
        e.address_changed("https://other.example", true);
        assert!(!e.peer_control && !e.keeps_saved_token());
        assert!(e.token == "fixture");
    }
}
