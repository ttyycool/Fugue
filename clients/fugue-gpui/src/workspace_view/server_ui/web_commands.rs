//! Web Shell commands in the workspace palette. Query the service in the
//! background, and resolve links again on invocation so a rotation never
//! leaves an old link in the palette or its search index.
use super::{ok_url, FugueWorkspace, Web};
use crate::chrome::WebCommand;
use crate::remote::FugueClient;
use crate::workspace_view::{tab_menu, ActiveOverlay, SettingsTab};
use gpui::{ClipboardItem, Context, Window};
use serde_json::json;
use std::sync::Arc;

#[derive(Default)]
pub(super) struct State {
    enabled: Option<bool>,
    scan: Option<gpui::Task<()>>,
    pub(super) running: bool,
    revision: u64,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    delivered: Option<(WebCommand, String)>,
}
impl State {
    pub(super) fn cancel_scan(&mut self) {
        self.scan = None;
        self.revision += 1;
    }

    pub(super) fn disconnected(&mut self) {
        self.scan = None;
        self.observed(None);
    }

    pub(super) fn observed(&mut self, web: Option<&Web>) {
        self.enabled = web.map(|w| w.enabled);
        self.revision += 1;
    }
}

fn visible(action: WebCommand, enabled: bool, pane: bool) -> bool {
    use WebCommand::*;
    match action {
        Settings | Copy => true,
        Browser | Rotate => enabled,
        CopyTab => enabled && pane,
        SetEnabled(on) => on != enabled,
    }
}

fn link(web: &Web, action: WebCommand, pane: Option<&str>) -> Option<String> {
    let url = web
        .url
        .as_deref()
        .filter(|url| web.enabled && ok_url(url))?;
    match action {
        WebCommand::CopyTab => tab_menu::web_link(url, pane?),
        WebCommand::Copy | WebCommand::Browser => Some(url.to_string()),
        _ => None,
    }
}

// This only runs on the background executor. A fallback pipe is borrowed
// for this request alone when the local workspace has not yet connected.
fn request(client: Option<Arc<FugueClient>>, action: Option<WebCommand>) -> anyhow::Result<Web> {
    let temporary = client.is_none();
    let _events;
    let client = if let Some(client) = client {
        client
    } else {
        #[cfg(debug_assertions)]
        if std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() {
            anyhow::bail!("No isolated Web Shell connection");
        }
        let (connection, events) = FugueClient::connect_local()?;
        _events = events;
        connection
    };
    let reply = match action {
        Some(WebCommand::SetEnabled(enabled)) => {
            client.call_rpc("webshell.set_enabled", json!({"enabled":enabled}))
        }
        Some(WebCommand::Rotate) => client.call_rpc("webshell.rotate", json!({})),
        _ => client.call_rpc("webshell.status", json!({})),
    };
    if temporary {
        client.disconnect();
    }
    Ok(serde_json::from_value(reply?)?)
}

impl FugueWorkspace {
    pub(in crate::workspace_view) fn web_command_available(&self, action: WebCommand) -> bool {
        let state = &self.services.web_commands;
        let enabled = state
            .enabled
            .unwrap_or_else(|| self.services.web().is_some_and(|w| w.enabled));
        visible(
            action,
            enabled,
            action != WebCommand::CopyTab || self.focused_pane().is_some(),
        )
    }

    fn web_client(&self) -> Option<Arc<FugueClient>> {
        self.local_server
            .as_ref()
            .filter(|c| c.host_id.is_none() && c.is_connected())
            .cloned()
    }

    pub(in crate::workspace_view) fn scan_web_commands(
        &mut self,
        window: &Window,
        cx: &mut Context<Self>,
    ) {
        if self.services.web_change.is_some() {
            return;
        }
        let client = self.web_client();
        let state = &mut self.services.web_commands;
        if state.running {
            return;
        }
        let revision = state.revision;
        state.scan = Some(cx.spawn_in(window, async move |view, cx| {
            let web = cx
                .background_executor()
                .spawn(async move { request(client, None).ok() })
                .await;
            let _ = view.update_in(cx, |this, w, cx| {
                if this.services.web_commands.revision != revision {
                    return;
                }
                this.refresh_palette_entries(w, cx, |v| {
                    let s = &mut v.services;
                    if let Some(web) = web {
                        if s.web()
                            .is_some_and(|old| old.url != web.url || old.enabled != web.enabled)
                        {
                            s.accept_web(web, false);
                            if v.settings_window.is_none() { s.clear_cached_link(); }
                        } else {
                            s.web_commands.observed(Some(&web));
                        }
                    } else {
                        s.web_commands.enabled = Some(false);
                    }
                });
                cx.notify();
            });
        }));
    }

    fn show_web_settings(&mut self) {
        if self.settings_sheet_visible() {
            self.overlay = ActiveOverlay::Settings(None);
            return;
        }
        if !self.search.query.is_empty() {
            self.clear_search();
        }
        self.open_settings_page(SettingsTab::Integrations);
        self.search.target.set(Some("web-shell"));
        self.overlay = ActiveOverlay::Settings(None);
    }

    pub(in crate::workspace_view) fn run_web_command(
        &mut self,
        action: WebCommand,
        window: &Window,
        cx: &mut Context<Self>,
    ) {
        use WebCommand::*;
        if action == Settings {
            self.show_web_settings();
            return;
        }
        if self.services.web_commands.running {
            return;
        }
        let mut client = self.web_client();
        let mut remote = false;
        let mut pane = None;
        if action == CopyTab {
            let Some(focused) = self.focused_pane() else {
                return;
            };
            pane = Some(
                focused
                    .block_id
                    .clone()
                    .unwrap_or_else(|| focused.id.to_string()),
            );
            // A remote tab's block id must only go to its own server.
            if let Some(s) = self.active_session().filter(|s| s.remote_host_id.is_some()) {
                let Some(owner) = s.client.clone() else {
                    return;
                };
                remote = true;
                client = Some(owner);
            }
        }
        if !remote && self.services.web_change.is_some() {
            return;
        }
        let epoch = self.services.connection_epoch;
        let state = &mut self.services.web_commands;
        state.running = true;
        state.scan = None;
        state.revision += 1;
        let revision = state.revision;
        cx.spawn_in(window, async move |view, cx| {
            let result = cx
                .background_executor()
                .spawn(async move { request(client, Some(action)) })
                .await;
            let _ = view.update_in(cx, |this, w, cx| {
                this.services.web_commands.running = false;
                cx.notify();
                // A response queued by the previous daemon must not open a
                // browser, write a link, or replace the new server's status.
                if !remote && this.services.connection_epoch != epoch {
                    return;
                }
                let Ok(web) = result else {
                    // Do not replace a newer overlay if the RPC failed late.
                    if !remote && matches!(this.overlay, ActiveOverlay::None) {
                        this.show_web_settings();
                    }
                    return;
                };
                let url = link(&web, action, pane.as_deref());
                if !remote {
                    this.refresh_palette_entries(w, cx, |v| {
                        let s = &mut v.services;
                        if matches!(action, Rotate | SetEnabled(_))
                            || (s.web_commands.revision == revision
                                && s.web().is_some_and(|old| {
                                    old.url != web.url || old.enabled != web.enabled
                                }))
                        {
                            s.accept_web(web, action == Rotate);
                            if v.settings_window.is_none() { s.clear_cached_link(); }
                        } else if s.web_commands.revision == revision {
                            s.web_commands.observed(Some(&web));
                        }
                    });
                }
                if let Some(url) = url {
                    this.deliver_web_link(action, url, cx);
                } else if action == Copy && matches!(this.overlay, ActiveOverlay::None) {
                    this.show_web_settings();
                }
            });
        })
        .detach();
    }

    fn deliver_web_link(&mut self, action: WebCommand, url: String, cx: &mut Context<Self>) {
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() {
            self.services.web_commands.delivered = Some((action, url));
            return;
        }
        if action == WebCommand::Browser {
            cx.open_url(&url);
        } else {
            cx.write_to_clipboard(ClipboardItem::new_string(url));
        }
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn fixture_web_result(&mut self) -> Option<(WebCommand, String)> {
        self.services.web_commands.delivered.take()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use WebCommand::*;
    #[test]
    fn disconnect_forgets_availability_and_invalidates_the_pending_scan() {
        let mut state = State::default();
        state.observed(Some(&Web {
            enabled: true,
            ..Web::default()
        }));
        let revision = state.revision;
        assert_eq!(state.enabled, Some(true));
        state.disconnected();
        assert_eq!(state.enabled, None);
        assert_ne!(state.revision, revision);
    }

    #[test]
    fn palette_visibility_follows_service_and_focus() {
        for on in [false, true] {
            for pane in [false, true] {
                for a in [Copy, Settings, SetEnabled(!on)] {
                    assert!(visible(a, on, pane));
                }
                assert!(!visible(SetEnabled(on), on, pane));
                assert_eq!(visible(CopyTab, on, pane), on && pane);
                for a in [Rotate, Browser] {
                    assert_eq!(visible(a, on, pane), on);
                }
            }
        }
    }
    #[test]
    fn links_require_a_live_http_service_and_the_original_pane() {
        let mut web = Web {
            url: Some("https://example.invalid/w?other=1&pane=old".into()),
            ..Web::default()
        };
        assert!(link(&web, Browser, None).is_none());
        web.enabled = true;
        assert_eq!(link(&web, Copy, None), web.url);
        assert_eq!(link(&web, Browser, None), web.url);
        assert!(link(&web, CopyTab, None).is_none());
        assert_eq!(
            link(&web, CopyTab, Some("block:AABB")).as_deref(),
            Some("https://example.invalid/w?other=1&pane=aabb")
        );
        web.url = Some("file:///C:/test".into());
        assert!(link(&web, Browser, None).is_none());
    }
}
