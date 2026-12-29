//! A machine directory belongs to one effective relay and credential.
//! Keep the last good rows while that same directory refreshes. Never
//! make the settings form, pairing code or Apply wait on the relay.
use super::*;
use crate::host_settings::{discover, Machine};

pub(super) struct Pending {
    id: Uuid,
    pub(super) since: Instant,
    cancel: Option<tokio::task::AbortHandle>,
}

impl Drop for Pending {
    fn drop(&mut self) {
        if let Some(task) = self.cancel.take() {
            task.abort();
        }
    }
}

fn same_directory(a: &HostSettings, b: &HostSettings) -> bool {
    fn own(r: &HostSettings) -> &str {
        r.relay
            .tunnel_id
            .as_deref()
            .unwrap_or(&r.effective.tunnel_id)
    }
    a.base()
        .is_some_and(|base| b.base().as_ref() == Some(&base))
        && a.effective.relay_auth_token.trim() == b.effective.relay_auth_token.trim()
        && own(a) == own(b)
}

impl HostPage {
    pub(super) fn merge_directory(&mut self, report: &mut HostSettings) {
        if let Some(old) = self
            .report
            .as_mut()
            .filter(|old| same_directory(old, report))
        {
            report.machines = std::mem::take(&mut old.machines);
            report.discovery_error = old.discovery_error;
        } else {
            self.discovery = None;
        }
    }

    pub(super) fn begin_directory(&mut self) -> Option<(Uuid, String, String)> {
        if self.discovery.is_some() {
            return None;
        }
        let report = self.report.as_mut()?;
        let base = report.base()?;
        let id = Uuid::new_v4();
        report.discovery_error = None;
        self.discovery = Some(Pending {
            id,
            since: Instant::now(),
            cancel: None,
        });
        Some((
            id,
            base,
            report.effective.relay_auth_token.trim().to_owned(),
        ))
    }

    pub(super) fn finish_directory(
        &mut self,
        id: Uuid,
        base: &str,
        result: Result<Vec<Machine>, &'static str>,
    ) -> bool {
        if self.discovery.as_ref().is_none_or(|p| p.id != id) {
            return false;
        }
        self.discovery = None;
        let Some(report) = self.report.as_mut() else {
            return false;
        };
        match result {
            Ok(nodes) => report.set_nodes(base, nodes),
            Err(error) => report.discovery_error = Some(error),
        }
        true
    }
}

impl FugueWorkspace {
    pub(in crate::workspace_view::server_ui) fn refresh_relay_machines(
        &mut self,
        cx: &mut Context<Self>,
    ) {
        if self.settings_page != SettingsTab::RemoteHosts || self.services.unavailable() {
            return;
        }
        let page = &mut self.services.hosts;
        let Some((id, base, token)) = page.begin_directory() else {
            return;
        };
        #[cfg(feature = "visual-tests")]
        if std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() {
            // The fixture controls the completion. Never contact a demo relay.
            cx.notify();
            return;
        }
        let task = crate::remote::runtime().spawn({
            let base = base.clone();
            async move { discover(&base, &token).await }
        });
        if let Some(pending) = &mut page.discovery {
            pending.cancel = Some(task.abort_handle());
        }
        cx.spawn(async move |view, cx| {
            let result = task
                .await
                .unwrap_or(Err("Could not load machines on the relay."));
            let _ = view.update(cx, |this, cx| {
                if this.services.hosts.finish_directory(id, &base, result) {
                    cx.notify();
                }
            });
        })
        .detach();
        cx.notify();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn settings() -> HostSettings {
        serde_json::from_value(json!({
            "config": {"relay_enabled":true, "relay_url":"https://relay.example","relay_auth_token":"one"},
            "effective":{"relay_enabled":true, "relay_url":"https://relay.example","relay_auth_token":"one", "auth_token":"demo"},
            "mobile_pairing":{"url":"https://relay.example/t/test_1234/mobile?token=demo", "via":"relay"}
        })).unwrap()
    }

    fn rows() -> Vec<Machine> {
        serde_json::from_value(json!([{
            "name":"Studio", "os":"windows", "tunnelId":"studio_12", "relayPath":"/t/studio_12"
        }]))
        .unwrap()
    }

    #[test]
    fn config_and_pairing_are_available_before_the_directory_and_during_retry() {
        let mut page = HostPage::default();
        page.accept(settings(), false);
        let (id, base, _) = page.begin_directory().unwrap();
        assert!(page.begin_directory().is_none());
        assert!(page.report.as_ref().unwrap().mobile_pairing.url.is_some());
        page.draft.node_name = "unsaved".into();
        page.accept(settings(), false);
        assert!(page.finish_directory(id, &base, Ok(rows())));
        assert_eq!(page.draft.node_name, "unsaved");
        let (retry, _, _) = page.begin_directory().unwrap();
        assert!(!page.finish_directory(id, &base, Ok(vec![])));
        assert!(page.finish_directory(retry, &base, Err("unavailable")));
        let report = page.report.as_ref().unwrap();
        assert_eq!(report.machines.len(), 1);
        assert_eq!(report.discovery_error, Some("unavailable"));
        let (next, _, _) = page.begin_directory().unwrap();
        assert!(page.report.as_ref().unwrap().discovery_error.is_none());
        assert!(page.finish_directory(next, &base, Ok(vec![])));
        assert!(page.report.as_ref().unwrap().machines.is_empty());
    }

    #[test]
    fn credentials_tunnel_or_connection_change_drop_old_rows_and_late_results() {
        for change in 0..5 {
            let mut page = HostPage::default();
            page.accept(settings(), false);
            let (id, base, _) = page.begin_directory().unwrap();
            assert!(page.finish_directory(id, &base, Ok(rows())));
            let (late, _, _) = page.begin_directory().unwrap();
            let mut next = settings();
            match change {
                0 => next.effective.relay_auth_token = "two".into(),
                1 => next.effective.relay_url = "https://second.example".into(),
                2 => next.relay.tunnel_id = Some("studio_12".into()),
                3 => next.effective.relay_enabled = false,
                _ => page.disconnected(),
            }
            page.accept(next, false);
            assert!(page.discovery.is_none());
            assert_eq!(page.begin_directory().is_some(), change != 3);
            assert!(!page.finish_directory(late, &base, Ok(rows())));
            assert!(page.report.as_ref().unwrap().machines.is_empty());
        }
    }

    #[test]
    fn rotated_secrets_are_masked_and_copy_feedback_is_scoped_to_its_source() {
        let mut page = HostPage::default();
        page.accept(settings(), false);
        page.reveal_link = true;
        page.reveal_token = true;
        page.record_copy(CopyKind::Link);
        page.record_copy(CopyKind::Deploy);
        page.accept(settings(), false);
        assert!(page.reveal_link && page.reveal_token);
        assert!(page.copied(CopyKind::Link) && page.copied(CopyKind::Deploy));
        let mut next = settings();
        next.mobile_pairing.url = Some("http://192.0.2.9/mobile?token=demo".into());
        next.config.relay_auth_token = "updated".into();
        page.accept(next, false);
        assert!(!page.reveal_link && !page.reveal_token);
        assert!(!page.copied(CopyKind::Link) && page.copied(CopyKind::Deploy));
        page.record_copy(CopyKind::Token);
        let mut rotated = settings();
        rotated.effective.auth_token = "rotated".into();
        page.accept(rotated, false);
        assert!(!page.copied(CopyKind::Token));
        page.draft.relay_url = "https://relay.example:9443".into();
        assert!(!page.copied(CopyKind::Deploy));
    }
}
