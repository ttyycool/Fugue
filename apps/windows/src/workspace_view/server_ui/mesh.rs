//! Mesh rows use the same saved-host editor as relay discovery. A link
//! grants forwarding only. Opening a node always needs its own credentials.
use super::*;
use crate::host_settings::Mesh;

#[derive(Clone)]
pub(in crate::workspace_view::server_ui) enum Command {
    Enable(bool),
    Refresh,
    Access(String),
    Candidate(String),
}

fn normalized(address: &str) -> String {
    address
        .trim_end_matches('/')
        .replacen("wss://", "https://", 1)
        .replacen("ws://", "http://", 1)
}

fn matches_node(address: &str, node: &crate::host_settings::MeshNode) -> bool {
    let address = normalized(address);
    address == node.address || node.direct_address.as_ref() == Some(&address)
}

impl FugueWorkspace {
    // Only poll the small local topology, never the remote relay directory.
    pub(in crate::workspace_view::server_ui) fn poll_mesh(&self, cx: &mut Context<Self>) {
        let page = &self.services.hosts;
        if !page
            .report
            .as_ref()
            .and_then(|r| r.mesh.as_ref())
            .is_some_and(|m| m.enabled)
        {
            return;
        }
        let Some(client) = self.local_server.clone().filter(|c| c.is_connected()) else {
            return;
        };
        let stamp = (
            self.services.generation,
            self.services.connection_epoch,
            page.request,
        );
        cx.spawn(async move |view, cx| {
            let valid = |this: &FugueWorkspace| {
                let s = &this.services;
                this.settings_page == SettingsTab::RemoteHosts
                    && !s.unavailable()
                    && stamp == (s.generation, s.connection_epoch, s.hosts.request)
            };
            cx.background_executor().timer(Duration::from_secs(3)).await;
            if !view.update(cx, |this, _| valid(this)).unwrap_or(false) {
                return;
            }
            let snapshot = crate::remote::runtime()
                .spawn(async move {
                    let data = client.call_rpc_async("mesh.list", json!({})).await.ok()?;
                    serde_json::from_value::<Mesh>(data).ok()
                })
                .await
                .ok()
                .flatten();
            let _ = view.update(cx, |this, cx| {
                if !valid(this) {
                    return;
                }
                if let Some(report) = &mut this.services.hosts.report {
                    report.mesh_failed = snapshot.is_none();
                    if let Some(mesh) = snapshot {
                        report.mesh = Some(mesh);
                    }
                }
                this.poll_mesh(cx);
                cx.notify();
            });
        })
        .detach();
    }

    pub(super) fn mesh_action(&mut self, cmd: Command, cx: &mut Context<Self>) {
        let Some(report) = self.services.hosts.report.as_ref() else {
            return;
        };
        if matches!(cmd, Command::Refresh) {
            self.services.hosts.mesh_error = None;
            self.server_request("mesh.list", json!({}), cx);
            return;
        }
        let Some(mesh) = report.mesh.as_ref() else {
            return;
        };
        match cmd {
            Command::Enable(on) if on != mesh.enabled => {
                let mut params = json!({});
                let name = report.effective.node_name.trim();
                if on && !name.is_empty() && name.len() <= 64 && mesh.name.starts_with("Fugue-") {
                    params["name"] = json!(name);
                }
                self.server_request(if on { "mesh.enable" } else { "mesh.disable" }, params, cx)
            }
            Command::Candidate(address) if mesh.enabled => {
                if let Some(h) = mesh.candidates.iter().find(|h| h.address == address) {
                    self.edit_host(None, h.name.clone(), h.address.clone(), cx);
                }
            }
            Command::Access(id) if mesh.enabled => {
                let Some(node) = mesh.nodes.iter().find(|n| n.id == id) else {
                    return;
                };
                let saved = self
                    .remote_hosts
                    .iter()
                    .find(|h| matches_node(&h.record.address, node))
                    .map(|h| h.record.id);
                self.edit_host(saved, node.name.clone(), node.address.clone(), cx);
            }
            _ => {}
        }
    }

    fn mesh_row(&self, label: String, detail: String, button: impl IntoElement) -> gpui::Div {
        self.host_rule()
            .py(px(8.))
            .gap(px(12.))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .child(div().truncate().line_height(px(17.)).child(label))
                    .child(self.detail(detail).mt(px(2.)).truncate()),
            )
            .child(button)
    }

    pub(super) fn mesh_section(&self, cx: &mut Context<Self>) -> gpui::Div {
        let mut panel = self.panel();
        let h = &self.services.hosts;
        let Some(report) = &h.report else {
            return panel
                .py(px(10.))
                .child(self.detail(self.tr("Reading Fugue Server's settings…")));
        };
        let refresh = |cx: &mut Context<Self>| {
            self.host_button(
                "mesh-refresh",
                "Refresh",
                HostAction::Mesh(Command::Refresh),
                false,
                cx,
            )
        };
        if report.mesh_failed || h.mesh_error.is_some() {
            let msg = h
                .mesh_error
                .unwrap_or("Could not update discovery. Try again.");
            panel = panel.child(
                div()
                    .flex()
                    .items_center()
                    .py(px(8.))
                    .gap(px(8.))
                    .child(self.detail(self.tr(msg)).flex_1().text_color(rgb(0xff3b30)))
                    .child(refresh(cx)),
            );
        }
        let Some(mesh) = report.mesh.as_ref() else {
            if report.mesh_failed {
                return panel;
            }
            return panel.py(px(10.)).child(
                self.detail(self.tr("Update the local Fugue Server to use automatic discovery.")),
            );
        };
        panel = panel.child(self.toggle(
            "Automatically discover servers",
            "Find servers through saved hosts and relay encrypted traffic. Each destination requires its own token.",
            mesh.enabled,
            Action::Host(HostAction::Mesh(Command::Enable(!mesh.enabled))),
            57.,
            cx,
        ));
        if !mesh.enabled {
            return panel;
        }
        let zh = self.prefs.language.is_chinese();
        let status = if zh {
            format!("本机 · {}    已发现 {} 台", mesh.name, mesh.nodes.len())
        } else {
            format!(
                "This device · {}    {} discovered",
                mesh.name,
                mesh.nodes.len()
            )
        };
        panel = panel.child(
            self.host_rule()
                .child(self.detail(status).flex_1().min_w_0().truncate())
                .when(!report.mesh_failed && h.mesh_error.is_none(), |d| {
                    d.child(refresh(cx))
                }),
        );
        if mesh.nodes.is_empty() {
            panel = panel.child(self.host_rule().py(px(8.)).child(self.detail(self.tr(
                "No servers discovered yet. Save an HTTP or HTTPS host with its token to get started.",
            ))));
        }
        let display = |node: &crate::host_settings::MeshNode| {
            if let Some(host) = self
                .remote_hosts
                .iter()
                .find(|h| matches_node(&h.record.address, node))
            {
                host.record.display_name()
            } else if mesh
                .nodes
                .iter()
                .any(|other| other.id != node.id && other.name == node.name)
            {
                format!(
                    "{} · {}",
                    node.name,
                    node.id.chars().take(6).collect::<String>()
                )
            } else {
                node.name.clone()
            }
        };
        let mut nodes: Vec<_> = mesh.nodes.iter().collect();
        nodes.sort_by_key(|node| node.hops);
        for node in nodes {
            let saved = self
                .remote_hosts
                .iter()
                .any(|h| matches_node(&h.record.address, node));
            let path = node
                .path
                .iter()
                .filter_map(|id| mesh.nodes.iter().find(|n| n.id == *id))
                .map(display)
                .collect::<Vec<_>>()
                .join(" → ");
            let hops = if node.hops == 1 {
                self.tr("Direct").to_string()
            } else if zh {
                format!("{} 跳", node.hops)
            } else {
                format!("{} hops", node.hops)
            };
            panel = panel.child(self.mesh_row(
                display(node),
                if node.hops == 1 {
                    format!("{hops} · {}", node.name)
                } else {
                    format!("{hops} · {path}")
                },
                self.host_button(
                    SharedString::from(format!("mesh-access-{}", node.id)),
                    if saved { "Edit Host…" } else { "Connect…" },
                    HostAction::Mesh(Command::Access(node.id.clone())),
                    !saved,
                    cx,
                ),
            ));
        }
        for (index, host) in mesh.candidates.iter().enumerate() {
            let Some(source) = mesh.nodes.iter().find(|n| n.id == host.via) else { continue };
            let via = display(source);
            let kind = host.kind.to_ascii_uppercase();
            let detail = if zh {
                format!("{via} 已保存 · {kind} · 暂无转发路径")
            } else {
                format!("Saved on {via} · {kind} · No forwarding route")
            };
            panel = panel.child(self.mesh_row(
                host.name.clone(),
                detail,
                self.host_button(
                    SharedString::from(format!("mesh-candidate-{index}")),
                    "Connect…",
                    HostAction::Mesh(Command::Candidate(host.address.clone())),
                    false,
                    cx,
                ),
            ));
        }
        panel
    }
}

#[test]
fn peer_suggestions_are_optional_and_do_not_count_as_live_routes() {
    let mut state = json!({"name":"Local","enabled":true,"nodes":[]});
    assert!(serde_json::from_value::<Mesh>(state.clone()).unwrap().candidates.is_empty());
    state["candidates"] = json!([{"via":"test","name":"Example","address":"https://one.example","kind":"https"}]);
    let mesh: Mesh = serde_json::from_value(state).unwrap();
    assert_eq!(mesh.candidates.len(), 1);
    assert!(mesh.nodes.is_empty());
}

#[test]
fn discovery_matches_saved_direct_and_routed_addresses() {
    let node: crate::host_settings::MeshNode = serde_json::from_value(json!({
        "id":"test","name":"Example","hops":1,"path":["test"],
        "address":"http://127.0.0.1:18000/t/example-node",
        "direct_address":"https://one.example"
    }))
    .unwrap();
    assert!(matches_node("wss://one.example/", &node));
    assert!(matches_node("http://127.0.0.1:18000/t/example-node", &node));
    assert!(!matches_node("https://other.example", &node));
}
