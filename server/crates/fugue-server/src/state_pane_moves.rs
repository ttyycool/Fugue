//! A pane the Mac app moved to another tab (its pane drag onto a tab or another tab's pane, Move
//! Pane to Tab, Move Pane to New Tab): `block.move_to_window` with the layouts the app drew. The
//! app places the pane itself (an edge of a pane, beside the focused pane, balanced splits) under
//! its own split ids, and opens a new tab under its own id; the server takes those so every
//! client (the Web Shell) shows what the app shows, in one change (`state_floating`'s
//! `move_block_to_window_with`).

use super::*;

/// A window's tiled layout, floating layers and focused pane as a client has them after a move.
#[derive(Debug, Clone)]
pub struct WindowLayoutSpec {
    pub window_id: String,
    pub layout: LayoutNode,
    pub floating: Vec<FloatingLayerSnapshot>,
    pub focused_block_id: Option<String>,
}

impl WindowLayoutSpec {
    /// `{window_id, layout, floating?, focused_block_id?}` as `window.set_floating` takes them.
    pub fn from_json(value: &Value) -> Result<Self> {
        let window_id = value
            .get("window_id")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow!("window_id required"))?;
        let layout: LayoutNode = serde_json::from_value(value.get("layout").cloned().ok_or_else(|| anyhow!("layout required"))?)?;
        let floating: Vec<FloatingLayerSnapshot> =
            serde_json::from_value(value.get("floating").cloned().unwrap_or_else(|| json!([])))?;
        let focused_block_id = value.get("focused_block_id").and_then(Value::as_str).map(String::from);
        Ok(Self { window_id: normalize_id(window_id, "window"), layout, floating, focused_block_id })
    }
}

impl ServerState {
    /// The revision of the session that holds `window_id` (0 when none does).
    pub fn window_revision(&self, window_id: &str) -> u64 {
        let id = normalize_id(window_id, "window");
        let reg = self.registry.read();
        reg.sessions.iter().find(|s| s.windows.iter().any(|w| w.id == id)).map(|s| s.revision).unwrap_or(0)
    }

    /// The revision of the session that holds `block_id` (0 when none does).
    pub fn block_revision(&self, block_id: &str) -> u64 {
        let id = normalize_id(block_id, "block");
        let reg = self.registry.read();
        reg.sessions
            .iter()
            .find(|s| s.windows.iter().any(|w| w.all_block_ids().contains(&id)))
            .map(|s| s.revision)
            .unwrap_or(0)
    }

    /// The id a new window takes when the client names one (its own tab id): refused when it is
    /// not a plain id or some window has it already.
    pub(super) fn requested_window_id(reg: &Registry, requested: Option<&str>) -> Result<Option<String>> {
        let Some(raw) = requested.map(str::trim).filter(|r| !r.is_empty()) else { return Ok(None) };
        let id = normalize_id(raw, "window");
        let bare = id.trim_start_matches("window:");
        if bare.is_empty() || bare.len() > 64 || !bare.chars().all(|c| c.is_ascii_alphanumeric() || c == '-') {
            return Err(anyhow!("invalid window id: {raw}"));
        }
        if reg.sessions.iter().any(|s| s.windows.iter().any(|w| w.id == id)) {
            return Err(anyhow!("a window has that id already: {id}"));
        }
        Ok(Some(id))
    }

    /// Puts each window's layout as the client sent it, when it holds exactly that window's
    /// blocks (otherwise that window keeps the server's own placement). Returns how many it took.
    pub(super) fn apply_window_layouts(reg: &mut Registry, specs: &[WindowLayoutSpec]) -> usize {
        let mut applied = 0;
        for spec in specs {
            let Some(session) = reg.sessions.iter_mut().find(|s| s.windows.iter().any(|w| w.id == spec.window_id)) else {
                continue;
            };
            let window = session.windows.iter_mut().find(|w| w.id == spec.window_id).expect("found above");
            let mut have = window.all_block_ids();
            let mut given = spec.layout.block_ids();
            for layer in &spec.floating {
                given.extend(layer.layout.block_ids());
            }
            have.sort();
            given.sort();
            if have != given || given.windows(2).any(|pair| pair[0] == pair[1]) {
                continue;
            }
            let mut seen = HashSet::new();
            window.layout = spec.layout.clone();
            window.floating = spec
                .floating
                .iter()
                .cloned()
                .map(|mut layer| {
                    if layer.layer_id.trim().is_empty() || layer.layer_id.len() > 64 || !seen.insert(layer.layer_id.clone()) {
                        layer.layer_id = Uuid::new_v4().to_string().to_uppercase();
                    }
                    let (x, y, w, h) = floating::clamp_frame(layer.x, layer.y, layer.width, layer.height);
                    (layer.x, layer.y, layer.width, layer.height) = (x, y, w, h);
                    let ids = layer.layout.block_ids();
                    layer.anchors.retain(|a| ids.contains(&a.block_id));
                    layer
                })
                .collect();
            if let Some(focus) = spec.focused_block_id.as_deref().map(|f| normalize_id(f, "block")).filter(|f| have.contains(f)) {
                window.set_focus(focus);
            }
            session.revision += 1;
            applied += 1;
        }
        applied
    }
}
