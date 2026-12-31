//! Restore layout and agent identity. No terminal bytes, environment, launch strings or remote credentials.
use super::*;
use crate::{
    floating::{block, Layer},
    model::TabModel,
};
use anyhow::{ensure, Context as _, Result};
use fugue_protocol::BlockSnapshot;
use serde_json::json;
use std::path::Path;

#[derive(Serialize, Deserialize, Debug, PartialEq, Clone)]
pub(in crate::workspace_view) struct Session {
    pub id: Uuid,
    pub server: Option<String>,
    pub name: String,
    pub cwd: String,
    tabs: Vec<Tab>,
}

#[derive(Serialize, Deserialize, Debug, PartialEq, Clone)]
struct Tab {
    id: Uuid,
    server: Option<String>,
    label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    clear: Option<crate::session_clear::Saved>,
    layout: PaneLayout,
    floating: Vec<Layer>,
    focused: Uuid,
    panes: Vec<Pane>,
}

#[derive(Serialize, Deserialize, Debug, PartialEq, Clone)]
struct Pane {
    id: Uuid,
    cwd: String,
    label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    agent: Option<crate::terminal::SavedAgent>,
}

fn directory(path: &str, fallback: &str) -> String {
    [path, fallback]
        .into_iter()
        .find(|s| Path::new(s).is_absolute() && Path::new(s).is_dir())
        .map(str::to_owned)
        .or_else(|| dirs::home_dir().map(|p| p.to_string_lossy().into_owned()))
        .unwrap_or_default()
}

fn remap(tree: &mut PaneLayout, ids: &HashMap<Uuid, Uuid>) -> Result<()> {
    match tree {
        PaneLayout::Leaf(id) => *id = *ids.get(id).context("Unknown terminal")?,
        PaneLayout::Split {
            first,
            second,
            ratio,
            ..
        } => {
            ensure!(*ratio > 0. && *ratio < 1., "Invalid split");
            remap(first, ids)?;
            remap(second, ids)?;
        }
    }
    Ok(())
}

impl Tab {
    fn capture(session: &SessionModel, t: &TabModel) -> Option<Self> {
        let panes = t
            .pane_ids()
            .into_iter()
            .map(|id| {
                let pane = session.panes.get(&id)?;
                Some(Pane {
                    id,
                    cwd: pane.cwd.lock().ok()?.clone(),
                    label: pane.label.lock().ok()?.clone(),
                    agent: pane.saved_agent(),
                })
            })
            .collect::<Option<Vec<_>>>()?;
        Some(Self {
            id: t.id,
            server: t.server_window_id.clone(),
            label: t.label.clone(),
            clear: t.saved_clear(),
            layout: t.layout.clone(),
            floating: t.floating.clone(),
            focused: t.focused_pane,
            panes,
        })
    }
    fn materialize(&self, ids: &HashMap<Uuid, Uuid>) -> Result<TabModel> {
        let mut tab = TabModel::single(*ids.get(&self.focused).context("Invalid pane focus")?);
        tab.label = self.label.clone();
        tab.clear = self.clear.as_ref().and_then(|saved|
            saved.restore(*ids.get(&saved.pane())?, self.label.clone()));
        tab.layout = self.layout.clone();
        remap(&mut tab.layout, ids)?;
        tab.floating = self.floating.clone();
        let translate = |s: &str| {
            let old = Uuid::parse_str(s.strip_prefix("block:")?).ok()?;
            ids.get(&old).copied().map(block)
        };
        for layer in &mut tab.floating {
            remap(&mut layer.layout, ids)?;
            if layer.minimized {
                tab.last_minimized.push(layer.id.clone());
            }
            layer.anchors.retain_mut(|a| {
                let Some(new) = translate(&a.block_id) else {
                    return false;
                };
                a.block_id = new;
                a.siblings = a.siblings.iter().filter_map(|s| translate(s)).collect();
                !a.siblings.is_empty()
            });
        }
        Ok(tab)
    }
}

impl Session {
    pub fn capture(s: &SessionModel) -> Option<Self> {
        Self::capture_if(s, |_| true)
    }
    pub fn capture_if(s: &SessionModel, include: impl Fn(Uuid)->bool) -> Option<Self> {
        if s.remote_host_id.is_some() {
            return None;
        }
        let tabs = s
            .tabs
            .iter()
            .filter(|t| include(t.id))
            .filter_map(|t| Tab::capture(s, t))
            .collect::<Vec<_>>();
        (!tabs.is_empty()).then(|| Self {
            id: s.id,
            server: s.server_session_id.clone(),
            name: s.name.clone(),
            cwd: s.cwd.clone(),
            tabs,
        })
    }
    pub(super) fn complete_for(&self, session: &SessionModel) -> bool {
        self.tabs.len() == session.tabs.len() && self.valid()
    }
    pub fn valid(&self) -> bool {
        !self.tabs.is_empty()
            && self.tabs.iter().all(|tab| {
                let ids = tab
                    .panes
                    .iter()
                    .map(|p| (p.id, p.id))
                    .collect::<HashMap<_, _>>();
                if ids.len() != tab.panes.len() || ids.is_empty() {
                    return false;
                }
                tab.materialize(&ids).is_ok_and(|t| {
                    t.pane_ids() == tab.panes.iter().map(|p| p.id).collect::<Vec<_>>()
                        && t.visible_ids().contains(&t.focused_pane)
                })
            })
    }
    /// A surviving server owns its current layout and processes. Only reapply
    /// the local ordering and map saved view selections to existing windows.
    pub fn map_tabs(&self, session: &mut SessionModel, live: bool) -> HashMap<Uuid, Uuid> {
        if live {
            session.tabs.sort_by_key(|t| {
                self.tabs
                    .iter()
                    .position(|old| old.server == t.server_window_id)
                    .unwrap_or(usize::MAX)
            });
        }
        self.tabs
            .iter()
            .enumerate()
            .filter_map(|(i, old)| {
                let tab = if live {
                    session
                        .tabs
                        .iter_mut()
                        .find(|t| old.server == t.server_window_id)
                } else {
                    session.tabs.get_mut(i)
                }?;
                if live {
                    if let Some(saved) = &old.clear {
                        let mut prior = TabModel::single(saved.pane());
                        prior.label = old.label.clone();
                        prior.clear = saved.restore(saved.pane(), old.label.clone());
                        tab.carry_clear(&prior);
                    }
                }
                Some((old.id, tab.id))
            })
            .collect()
    }
    pub fn reopen(&self, client: Option<&Arc<FugueClient>>) -> Result<SessionModel> {
        ensure!(self.valid(), "Invalid session layout");
        let cwd = |p: &Pane| directory(&p.cwd, &self.cwd);
        let first = cwd(&self.tabs[0].panes[0]);
        if let Some(client) = client {
            let created: SessionSnapshot = serde_json::from_value(client.launch_rpc(
                "session.create",
                json!({
                    "label":self.name,"cols":100,"rows":30,"cwd":first,"restored":true
                }),
            )?)?;
            let result = self.populate(client, &created);
            // Only a session we just created can be incomplete. Never touch live sessions.
            if result.is_err() {
                client.destroy_session(&created.session_id);
            }
            return result;
        }
        let mut s = SessionModel::new_local(self.name.clone(), Some(first))?;
        let mut root = s.focused_pane();
        let mut agents = Vec::new();
        s.tabs.clear();
        for tab in &self.tabs {
            let mut ids = HashMap::new();
            for p in &tab.panes {
                let pane = match root.take() {
                    Some(shell) => shell,
                    None => TerminalPane::spawn_local(Some(cwd(p)), 100, 30)?,
                };
                *pane.label.lock().unwrap() = p.label.clone();
                ids.insert(p.id, pane.id);
                if let Some(agent) = &p.agent {
                    agents.push((pane.id, p.cwd.as_str(), agent));
                }
                s.panes.insert(pane.id, pane);
            }
            s.tabs.push(tab.materialize(&ids)?);
        }
        s.selected_tab = s.tabs[0].id;
        Self::resume(&s, agents, None);
        Ok(s)
    }

    fn resume(
        session: &SessionModel,
        agents: Vec<(Uuid, &str, &crate::terminal::SavedAgent)>,
        client: Option<&Arc<FugueClient>>,
    ) {
        // A configured startup command owns input. Never type into it.
        if agents.is_empty() || !matches!(crate::terminal::launch::configured(true), Ok(None)) {
            return;
        }
        for (id, saved_cwd, agent) in agents {
            if let Some(pane) = session.panes.get(&id) {
                // Do not resume in a fallback directory if the project vanished.
                {
                    let mut cwd = pane.cwd.lock().unwrap();
                    if Path::new(saved_cwd) != Path::new(&*cwd) {
                        continue;
                    }
                    saved_cwd.clone_into(&mut cwd);
                }
                pane.restore_agent(agent, client);
            }
        }
    }

    fn populate(
        &self,
        client: &Arc<FugueClient>,
        created: &SessionSnapshot,
    ) -> Result<SessionModel> {
        let mut first = created
            .windows
            .first()
            .and_then(|w| w.blocks.first())
            .cloned();
        let mut placeholders = HashMap::new();
        let mut agents = Vec::new();
        for tab in &self.tabs {
            let mut ids = HashMap::new();
            let mut root: Option<BlockSnapshot> = None;
            for p in &tab.panes {
                let cwd = directory(&p.cwd, &self.cwd);
                let b: BlockSnapshot = if let Some(b) = first.take() {
                    b
                } else if let Some(anchor) = &root {
                    serde_json::from_value(client.launch_rpc("block.split", json!({
                        "block_id":anchor.block_id,"direction":"right","cwd":cwd,"restored":true,"focus":false
                    }))?)?
                } else {
                    serde_json::from_value(client.launch_rpc("window.new", json!({
                        "session_id":created.session_id,"cols":100,"rows":30,"cwd":cwd,"restored":true,"focus":false
                    }))?)?
                };
                if let Some(label) = &p.label {
                    client
                        .call_rpc("block.rename", json!({"block_id":b.block_id,"label":label}))?;
                }
                ids.insert(
                    p.id,
                    Uuid::parse_str(b.block_id.trim_start_matches("block:"))?,
                );
                if let Some(agent) = &p.agent {
                    agents.push((ids[&p.id], p.cwd.as_str(), agent));
                }
                root.get_or_insert(b);
            }
            let mut t = tab.materialize(&ids)?;
            let wid = root.context("Missing root block")?.window_id;
            if t.clear.is_some() {
                // A fresh server window has no prior label. Keep the
                // placeholder local so the next agent title can replace it.
                t.rebase_clear();
                placeholders.insert(wid.clone(), t.clone());
            } else if let Some(label) = &tab.label {
                client.call_rpc("window.rename", json!({"window_id":wid,"label":label}))?;
            }
            t.server_window_id = Some(wid);
            client.call_rpc(
                "window.set_floating",
                t.layout_request().context("Missing layout")?,
            )?;
        }
        let state = client.fetch_state()?;
        let session = state
            .sessions
            .iter()
            .find(|s| s.session_id == created.session_id)
            .context("Session disappeared while restoring")?;
        let mut restored = SessionModel::from_server_snapshot(session, client.clone())?;
        for tab in &mut restored.tabs {
            if let Some(saved) = tab.server_window_id.as_ref().and_then(|id| placeholders.get(id)) {
                tab.carry_clear(saved);
            }
        }
        Self::resume(&restored, agents, Some(client));
        Ok(restored)
    }
}
