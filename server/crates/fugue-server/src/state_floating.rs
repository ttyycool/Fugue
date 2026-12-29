//! Floating panes, as the Mac app has them (`FloatingPane.swift`, `WorkspaceSessionDomain`):
//! a window's panes are its tiled layout plus any number of floating layers, each its own split
//! tree with a frame in fractions of the window's floating canvas and a minimized flag. The
//! server keeps them for every client: the Web Shell floats, docks, moves and minimizes through
//! these, and the Mac app sends what it changed with `window.set_floating`.
//!
//! Also here: a pane moved to another window (Move Pane to Tab / New Tab).

use super::*;
use fugue_protocol::DockAnchor;

/// A frame as fractions of the floating canvas: within it, never empty.
pub(crate) fn clamp_frame(x: f64, y: f64, w: f64, h: f64) -> (f64, f64, f64, f64) {
    let finite = |v: f64, d: f64| if v.is_finite() { v } else { d };
    let w = finite(w, 0.5).clamp(0.02, 1.0);
    let h = finite(h, 0.5).clamp(0.02, 1.0);
    let x = finite(x, 0.0).clamp(0.0, 1.0 - w);
    let y = finite(y, 0.0).clamp(0.0, 1.0 - h);
    (x, y, w, h)
}

/// The Mac app's first frame for a floated pane (`FloatingGeometry.initial`): where it was tiled,
/// as wide, at most 60 % of the canvas high, centred on where it was.
pub(crate) fn initial_frame(source: (f64, f64, f64, f64)) -> (f64, f64, f64, f64) {
    let (x, y, w, h) = source;
    let height = h.min(0.6);
    clamp_frame(x, y + h / 2.0 - height / 2.0, w, height)
}

/// One change to a layer (`window.set_layers`, the page's move, resize, minimize and restore).
#[derive(Debug, Clone, Default)]
pub struct LayerChange {
    pub layer_id: String,
    pub frame: Option<(f64, f64, f64, f64)>,
    pub minimized: Option<bool>,
}

fn new_layer_id() -> String {
    Uuid::new_v4().to_string().to_uppercase()
}

impl ServerState {
    /// The session, window and layer (`None`: tiled) that hold `block`.
    fn locate_block(reg: &Registry, block: &str) -> Option<(usize, usize, Option<usize>)> {
        for (s, session) in reg.sessions.iter().enumerate() {
            for (w, window) in session.windows.iter().enumerate() {
                if window.layout.contains_block(block) {
                    return Some((s, w, None));
                }
                if let Some(l) = window.floating.iter().position(|layer| layer.layout.contains_block(block)) {
                    return Some((s, w, Some(l)));
                }
            }
        }
        None
    }

    fn layout_changed(&self, session_id: String, window_id: String, block_id: Option<String>, payload: Value) {
        self.emit_event("window.layout_changed", Some(session_id), Some(window_id), block_id, payload);
    }

    /// Float Pane: a tiled pane leaves its layout for a new layer of its own on top, at `frame`
    /// (fractions of the canvas) or where it was tiled (`initial_frame`). A window's only tiled
    /// pane cannot float. The pane takes focus and a zoom ends, as in the app. Returns the layer.
    pub fn float_block(&self, block_id: &str, frame: Option<(f64, f64, f64, f64)>) -> Result<String> {
        let target = normalize_id(block_id, "block");
        let layer_id = new_layer_id();
        let (session_id, window_id) = {
            let mut reg = self.registry.write();
            let (s, w, layer) = Self::locate_block(&reg, &target).ok_or_else(|| anyhow!("block not found: {target}"))?;
            if layer.is_some() {
                return Err(anyhow!("the block is floating already"));
            }
            let session = &mut reg.sessions[s];
            let window = &mut session.windows[w];
            if window.layout.block_ids().len() < 2 {
                return Err(anyhow!("a window's only tiled pane cannot float"));
            }
            let anchor = window.layout.dock_anchor(&target);
            let source = window.layout.unit_rect(&target).unwrap_or((0.25, 0.2, 0.5, 0.6));
            let (rest, _) = window.layout.remove_block(&target);
            window.layout = rest.ok_or_else(|| anyhow!("cannot float the last pane"))?;
            let (x, y, w, h) = match frame {
                Some((x, y, w, h)) => clamp_frame(x, y, w, h),
                None => initial_frame(source),
            };
            window.floating.push(FloatingLayerSnapshot {
                layer_id: layer_id.clone(),
                layout: LayoutNode::Terminal { block_id: target.clone() },
                x,
                y,
                width: w,
                height: h,
                minimized: false,
                anchors: anchor.into_iter().collect(),
            });
            window.set_focus(target.clone());
            window.zoomed_block_id = None;
            session.revision += 1;
            (session.id.clone(), window.id.clone())
        };
        self.layout_changed(session_id, window_id, Some(target), json!({ "floated": layer_id }));
        Ok(layer_id)
    }

    /// Dock Pane: a floating pane goes back into the tiled layout, beside the panes it left when
    /// any of them is still there (its anchor), else beside the layout's first pane on
    /// `direction`'s side (right when absent) at half. Its layer goes when it was the last pane.
    pub fn dock_block(&self, block_id: &str, direction: Option<&str>) -> Result<()> {
        let target = normalize_id(block_id, "block");
        let (session_id, window_id) = {
            let mut reg = self.registry.write();
            let (s, w, layer) = Self::locate_block(&reg, &target).ok_or_else(|| anyhow!("block not found: {target}"))?;
            let Some(l) = layer else { return Err(anyhow!("the block is not floating")) };
            let session = &mut reg.sessions[s];
            let window = &mut session.windows[w];
            let anchor: Option<DockAnchor> = window.floating[l].anchors.iter().find(|a| a.block_id == target).cloned();
            let docked = anchor.as_ref().and_then(|a| window.layout.restoring(&target, a));
            let docked = match docked {
                Some(layout) => layout,
                None => {
                    let first = window.layout.block_ids().into_iter().next().ok_or_else(|| anyhow!("no tiled pane"))?;
                    let (axis, before) = SplitAxis::from_direction(direction.unwrap_or("right")).unwrap_or((SplitAxis::Columns, false));
                    window
                        .layout
                        .split_block(&first, target.clone(), new_layer_id(), axis, before, 0.5)
                        .ok_or_else(|| anyhow!("cannot dock beside {first}"))?
                }
            };
            window.layout = docked;
            let layer = &mut window.floating[l];
            let (rest, _) = layer.layout.remove_block(&target);
            match rest {
                Some(rest) => {
                    layer.layout = rest;
                    layer.anchors.retain(|a| a.block_id != target);
                }
                None => {
                    window.floating.remove(l);
                }
            }
            window.set_focus(target.clone());
            window.zoomed_block_id = None;
            session.revision += 1;
            (session.id.clone(), window.id.clone())
        };
        self.layout_changed(session_id, window_id, Some(target), json!({ "docked": true }));
        Ok(())
    }

    /// Moves, resizes, minimizes or restores layers (by layer id, in any windows). A change to an
    /// unknown layer is an error and nothing changes. A minimized layer's focused pane hands focus
    /// to a visible pane of its window; a zoom inside a minimized layer ends.
    pub fn set_layers(&self, changes: &[LayerChange]) -> Result<()> {
        let mut touched: Vec<(String, String)> = Vec::new();
        {
            let mut reg = self.registry.write();
            for change in changes {
                let found = reg.sessions.iter().enumerate().find_map(|(s, session)| {
                    session.windows.iter().enumerate().find_map(|(w, window)| {
                        window.floating.iter().position(|l| l.layer_id == change.layer_id).map(|l| (s, w, l))
                    })
                });
                if found.is_none() {
                    return Err(anyhow!("layer not found: {}", change.layer_id));
                }
            }
            for change in changes {
                let (s, w, l) = reg
                    .sessions
                    .iter()
                    .enumerate()
                    .find_map(|(s, session)| {
                        session.windows.iter().enumerate().find_map(|(w, window)| {
                            window.floating.iter().position(|l| l.layer_id == change.layer_id).map(|l| (s, w, l))
                        })
                    })
                    .expect("checked above");
                let session = &mut reg.sessions[s];
                let window = &mut session.windows[w];
                let layer = &mut window.floating[l];
                if let Some((x, y, fw, fh)) = change.frame {
                    let (x, y, fw, fh) = clamp_frame(x, y, fw, fh);
                    layer.x = x;
                    layer.y = y;
                    layer.width = fw;
                    layer.height = fh;
                }
                if let Some(minimized) = change.minimized {
                    layer.minimized = minimized;
                    if minimized {
                        let hidden = layer.layout.block_ids();
                        if window.zoomed_block_id.as_ref().is_some_and(|z| hidden.contains(z)) {
                            window.zoomed_block_id = None;
                        }
                        if hidden.contains(&window.focused_block_id) {
                            let visible = window.layout.block_ids().into_iter().chain(
                                window.floating.iter().filter(|l| !l.minimized).flat_map(|l| l.layout.block_ids()),
                            );
                            if let Some(next) = visible.last() {
                                window.set_focus(next);
                            }
                        }
                    }
                }
                session.revision += 1;
                let key = (session.id.clone(), window.id.clone());
                if !touched.contains(&key) {
                    touched.push(key);
                }
            }
        }
        for (session_id, window_id) in touched {
            self.layout_changed(session_id, window_id, None, json!({ "layers": true }));
        }
        Ok(())
    }

    /// New Floating Pane: a terminal in a new layer of `anchor`'s window, started in `anchor`'s
    /// folder, at `frame` or where the right half of `anchor` is (the app splits right and floats
    /// the new pane). It takes focus.
    #[allow(clippy::too_many_arguments)]
    pub fn new_floating_block(
        self: &Arc<Self>,
        anchor_block_id: &str,
        frame: Option<(f64, f64, f64, f64)>,
        cwd: Option<String>,
        command: Option<Vec<String>>,
        label: Option<String>,
    ) -> Result<BlockSnapshot> {
        let anchor_id = normalize_id(anchor_block_id, "block");
        let snap = self
            .registry
            .read()
            .blocks
            .get(&anchor_id)
            .map(|b| b.snapshot())
            .ok_or_else(|| anyhow!("block not found: {anchor_id}"))?;
        let resolved_cwd = resolve_cwd(cwd.as_deref().or(Some(snap.cwd.as_str())));
        crate::fs_rpc::note_started_dir(&self.state_dir, cwd.as_deref(), &resolved_cwd);
        let new_block_id = format!("block:{}", Uuid::new_v4().to_string().to_uppercase());
        let _start = self.terminal_start()?;
        let actor = BlockActor::spawn(
            Arc::clone(self),
            new_block_id.clone(),
            snap.window_id.clone(),
            snap.session_id.clone(),
            resolved_cwd,
            command,
            label,
            snap.cols,
            snap.rows,
        )?;
        let block_snap = actor.snapshot();
        let layer_id = new_layer_id();
        {
            let mut reg = self.registry.write();
            let (s, w, layer) = Self::locate_block(&reg, &anchor_id).ok_or_else(|| anyhow!("anchor block not in a window"))?;
            let session = &mut reg.sessions[s];
            let window = &mut session.windows[w];
            let (x, y, fw, fh) = match frame {
                Some((x, y, fw, fh)) => clamp_frame(x, y, fw, fh),
                None => {
                    let source = match layer {
                        None => window.layout.unit_rect(&anchor_id),
                        Some(l) => {
                            let g = &window.floating[l];
                            g.layout.unit_rect(&anchor_id).map(|(x, y, w, h)| (g.x + x * g.width, g.y + y * g.height, w * g.width, h * g.height))
                        }
                    }
                    .unwrap_or((0.0, 0.0, 1.0, 1.0));
                    initial_frame((source.0 + source.2 / 2.0, source.1, source.2 / 2.0, source.3))
                }
            };
            window.floating.push(FloatingLayerSnapshot {
                layer_id,
                layout: LayoutNode::Terminal { block_id: new_block_id.clone() },
                x,
                y,
                width: fw,
                height: fh,
                minimized: false,
                anchors: Vec::new(),
            });
            window.set_focus(new_block_id.clone());
            window.zoomed_block_id = None;
            session.revision += 1;
            reg.blocks.insert(new_block_id.clone(), actor);
        }
        self.feishu().copy_block_route(&anchor_id, &new_block_id);
        self.emit_event(
            "block.created",
            Some(snap.session_id),
            Some(snap.window_id),
            Some(new_block_id),
            serde_json::to_value(&block_snap).unwrap_or(Value::Null),
        );
        Ok(block_snap)
    }

    /// The Mac app's floating state for a window (`window.set_floating`): its tiled layout and
    /// layers as the app has them after a float, dock, move, resize or minimize, and the pane it
    /// focuses (a minimize moves focus). Refused, with nothing changed, unless they hold exactly
    /// the window's blocks, each once.
    pub fn set_floating(
        &self,
        window_id: &str,
        layout: LayoutNode,
        floating: Vec<FloatingLayerSnapshot>,
        focused: Option<&str>,
    ) -> Result<()> {
        let target = normalize_id(window_id, "window");
        let session_id = {
            let mut reg = self.registry.write();
            let session = reg
                .sessions
                .iter_mut()
                .find(|s| s.windows.iter().any(|w| w.id == target))
                .ok_or_else(|| anyhow!("window not found: {target}"))?;
            let window = session.windows.iter_mut().find(|w| w.id == target).expect("found above");
            let mut have = window.all_block_ids();
            let mut given = layout.block_ids();
            for layer in &floating {
                given.extend(layer.layout.block_ids());
            }
            have.sort();
            given.sort();
            if have != given {
                return Err(anyhow!("the layout does not hold exactly the window's blocks"));
            }
            let mut seen = HashSet::new();
            let layers: Vec<FloatingLayerSnapshot> = floating
                .into_iter()
                .map(|mut layer| {
                    if layer.layer_id.trim().is_empty() || layer.layer_id.len() > 64 || !seen.insert(layer.layer_id.clone()) {
                        layer.layer_id = new_layer_id();
                    }
                    let (x, y, w, h) = clamp_frame(layer.x, layer.y, layer.width, layer.height);
                    (layer.x, layer.y, layer.width, layer.height) = (x, y, w, h);
                    let ids = layer.layout.block_ids();
                    layer.anchors.retain(|a| ids.contains(&a.block_id));
                    layer
                })
                .collect();
            let focus = focused.map(|f| normalize_id(f, "block")).filter(|f| have.contains(f));
            let changed = window.layout != layout
                || window.floating != layers
                || focus.as_ref().is_some_and(|f| *f != window.focused_block_id);
            if !changed {
                return Ok(());
            }
            window.layout = layout;
            window.floating = layers;
            if let Some(focus) = focus {
                window.set_focus(focus);
            }
            // Focus never rests in a minimized layer.
            if window.floating.iter().any(|l| l.minimized && l.layout.contains_block(&window.focused_block_id)) {
                let visible = window.layout.block_ids().into_iter().chain(
                    window.floating.iter().filter(|l| !l.minimized).flat_map(|l| l.layout.block_ids()),
                );
                if let Some(next) = visible.last() {
                    window.set_focus(next);
                }
            }
            if window
                .zoomed_block_id
                .as_ref()
                .is_some_and(|z| window.floating.iter().any(|l| l.minimized && l.layout.contains_block(z)))
            {
                window.zoomed_block_id = None;
            }
            session.revision += 1;
            session.id.clone()
        };
        self.layout_changed(session_id, target, None, json!({ "floating": true }));
        Ok(())
    }

    /// Move Pane to Tab / Move Pane to New Tab: `block` leaves its window and joins `to_window`
    /// beside that window's focused pane (split right at half, in its layer when that pane floats),
    /// focused, and that window becomes its session's active one (the app selects it); with no
    /// `to_window` it becomes a new window at the end of its session, not selected. A window left
    /// without panes closes. Returns the destination window.
    pub fn move_block_to_window(&self, block_id: &str, to_window: Option<&str>) -> Result<String> {
        self.move_block_to_window_with(block_id, to_window, None, &[]).map(|(window, _)| window)
    }

    /// `move_block_to_window`, with the new window under `new_window_id` (the Mac app's own tab
    /// id) and then `layouts` put in place (`state_pane_moves`), all in one change. Returns the
    /// destination window and its session's revision after the change.
    pub fn move_block_to_window_with(
        &self,
        block_id: &str,
        to_window: Option<&str>,
        new_window_id: Option<&str>,
        layouts: &[crate::state::WindowLayoutSpec],
    ) -> Result<(String, u64)> {
        let target = normalize_id(block_id, "block");
        let destination = to_window.map(|w| normalize_id(w, "window"));
        let mut events: Vec<(&'static str, String, String, Value)> = Vec::new();
        let mut revision = 0;
        let dest_id = {
            let mut reg = self.registry.write();
            let requested_window = if destination.is_none() { Self::requested_window_id(&reg, new_window_id)? } else { None };
            let (s, w, layer) = Self::locate_block(&reg, &target).ok_or_else(|| anyhow!("block not found: {target}"))?;
            let source_window_id = reg.sessions[s].windows[w].id.clone();
            let source_session_id = reg.sessions[s].id.clone();
            if destination.as_deref() == Some(source_window_id.as_str()) {
                return Err(anyhow!("the block is in that window already"));
            }
            let alone = reg.sessions[s].windows[w].all_block_ids().len() < 2;
            if destination.is_none() && alone {
                return Err(anyhow!("a window's only pane cannot move to a new window"));
            }
            // Where it goes first, so a refusal changes nothing.
            let dest = match &destination {
                Some(d) => {
                    let (ds, dw) = reg
                        .sessions
                        .iter()
                        .enumerate()
                        .find_map(|(i, sess)| sess.windows.iter().position(|win| &win.id == d).map(|j| (i, j)))
                        .ok_or_else(|| anyhow!("window not found: {d}"))?;
                    Some((ds, dw))
                }
                None => None,
            };
            // Out of its window.
            {
                let session = &mut reg.sessions[s];
                let window = &mut session.windows[w];
                match layer {
                    None => {
                        let (rest, _) = window.layout.remove_block(&target);
                        match rest {
                            Some(rest) => window.layout = rest,
                            None if !window.floating.is_empty() => {
                                let at = window.floating.iter().position(|l| !l.minimized).unwrap_or(0);
                                window.layout = window.floating.remove(at).layout;
                            }
                            None => window.layout = LayoutNode::Terminal { block_id: String::new() },
                        }
                    }
                    Some(l) => {
                        let (rest, _) = window.floating[l].layout.remove_block(&target);
                        match rest {
                            Some(rest) => window.floating[l].layout = rest,
                            None => {
                                window.floating.remove(l);
                            }
                        }
                    }
                }
                if window.zoomed_block_id.as_deref() == Some(&target) {
                    window.zoomed_block_id = None;
                }
                if window.focused_block_id == target {
                    if let Some(first) = window.all_block_ids().into_iter().find(|id| !id.is_empty()) {
                        window.set_focus(first);
                    }
                }
                session.revision += 1;
            }
            let dest_id = match dest {
                Some((ds, dw)) => {
                    let session = &mut reg.sessions[ds];
                    let window = &mut session.windows[dw];
                    let anchor = if window.all_block_ids().contains(&window.focused_block_id) {
                        window.focused_block_id.clone()
                    } else {
                        window.layout.block_ids().into_iter().next().unwrap_or_default()
                    };
                    let split = Uuid::new_v4().to_string().to_uppercase();
                    if window.layout.contains_block(&anchor) {
                        window.layout = window
                            .layout
                            .split_block(&anchor, target.clone(), split, SplitAxis::Columns, false, 0.5)
                            .ok_or_else(|| anyhow!("cannot place the block"))?;
                    } else if let Some(layer) = window.floating.iter_mut().find(|l| l.layout.contains_block(&anchor)) {
                        layer.layout = layer
                            .layout
                            .split_block(&anchor, target.clone(), split, SplitAxis::Columns, false, 0.5)
                            .ok_or_else(|| anyhow!("cannot place the block"))?;
                    }
                    window.set_focus(target.clone());
                    window.zoomed_block_id = None;
                    let id = window.id.clone();
                    session.active_window_id = Some(id.clone());
                    session.revision += 1;
                    events.push(("window.layout_changed", session.id.clone(), id.clone(), json!({ "moved_in": target })));
                    let placed = (session.id.clone(), id.clone());
                    if let Some(block) = reg.blocks.get(&target) {
                        block.update_placement(placed.0, placed.1);
                    }
                    id
                }
                None => {
                    let id = requested_window.unwrap_or_else(|| format!("window:{}", Uuid::new_v4().to_string().to_uppercase()));
                    let session = &mut reg.sessions[s];
                    session.windows.push(WindowRecord {
                        id: id.clone(),
                        label: String::new(),
                        layout: LayoutNode::Terminal { block_id: target.clone() },
                        floating: Vec::new(),
                        focused_block_id: target.clone(),
                        zoomed_block_id: None,
                        muted: false,
                        recent_focus: vec![target.clone()],
                    });
                    session.revision += 1;
                    events.push(("window.created", session.id.clone(), id.clone(), json!({ "moved": true })));
                    let placed = (session.id.clone(), id.clone());
                    if let Some(block) = reg.blocks.get(&target) {
                        block.update_placement(placed.0, placed.1);
                    }
                    id
                }
            };
            // A window left empty closes (its only pane moved to another window).
            let session = &mut reg.sessions[s];
            if let Some(src) = session.windows.iter().position(|win| win.id == source_window_id) {
                if session.windows[src].all_block_ids().iter().all(|id| id.is_empty()) {
                    session.remove_window_at(src);
                    events.insert(0, ("window.closed", source_session_id.clone(), source_window_id.clone(), json!({ "moved": true })));
                } else {
                    events.insert(0, ("window.layout_changed", source_session_id.clone(), source_window_id.clone(), json!({ "moved_out": target })));
                }
            }
            if session.windows.is_empty() {
                reg.sessions.remove(s);
                events.push(("session.closed", source_session_id.clone(), String::new(), json!({})));
            }
            Self::apply_window_layouts(&mut reg, layouts);
            if let Some(session) = reg.sessions.iter().find(|sess| sess.windows.iter().any(|win| win.id == dest_id)) {
                revision = session.revision;
            }
            dest_id
        };
        for (event, session_id, window_id, payload) in events {
            let window = (!window_id.is_empty()).then_some(window_id);
            self.emit_event(event, Some(session_id), window, Some(target.clone()), payload);
        }
        Ok((dest_id, revision))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frames_stay_on_the_canvas() {
        assert_eq!(clamp_frame(0.9, -0.2, 0.5, 0.5), (0.5, 0.0, 0.5, 0.5));
        assert_eq!(clamp_frame(f64::NAN, 0.1, 2.0, 0.3), (0.0, 0.1, 1.0, 0.3));
        // Where it was tiled, at most 60 % high, centred.
        let (x, y, w, h) = initial_frame((0.5, 0.0, 0.5, 1.0));
        assert!((x - 0.5).abs() < 1e-9 && (y - 0.2).abs() < 1e-9 && (w - 0.5).abs() < 1e-9 && (h - 0.6).abs() < 1e-9);
    }
}
