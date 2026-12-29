use crate::activity::{BlockActivity, WindowActivity};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SplitAxis {
    Columns,
    Rows,
}

impl SplitAxis {
    pub fn from_direction(direction: &str) -> Option<(Self, bool)> {
        match direction {
            "left" => Some((Self::Columns, true)),
            "right" => Some((Self::Columns, false)),
            "up" | "above" => Some((Self::Rows, true)),
            "down" | "below" => Some((Self::Rows, false)),
            "horizontal" => Some((Self::Columns, false)),
            "vertical" => Some((Self::Rows, false)),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum LayoutNode {
    Terminal {
        block_id: String,
    },
    Split {
        split_id: String,
        axis: SplitAxis,
        ratio: f64,
        first: Box<LayoutNode>,
        second: Box<LayoutNode>,
    },
}

impl LayoutNode {
    pub fn block_ids(&self) -> Vec<String> {
        let mut out = Vec::new();
        self.collect_blocks(&mut out);
        out
    }

    fn collect_blocks(&self, out: &mut Vec<String>) {
        match self {
            LayoutNode::Terminal { block_id } => out.push(block_id.clone()),
            LayoutNode::Split { first, second, .. } => {
                first.collect_blocks(out);
                second.collect_blocks(out);
            }
        }
    }

    pub fn contains_block(&self, target: &str) -> bool {
        match self {
            LayoutNode::Terminal { block_id } => block_id == target,
            LayoutNode::Split { first, second, .. } => {
                first.contains_block(target) || second.contains_block(target)
            }
        }
    }

    pub fn split_block(
        &self,
        anchor_id: &str,
        new_block_id: String,
        split_id: String,
        axis: SplitAxis,
        before: bool,
        ratio: f64,
    ) -> Option<LayoutNode> {
        match self {
            LayoutNode::Terminal { block_id } => {
                if block_id != anchor_id {
                    return None;
                }
                let anchor_leaf = Box::new(LayoutNode::Terminal {
                    block_id: block_id.clone(),
                });
                let new_leaf = Box::new(LayoutNode::Terminal {
                    block_id: new_block_id,
                });
                let (first, second) = if before {
                    (new_leaf, anchor_leaf)
                } else {
                    (anchor_leaf, new_leaf)
                };
                Some(LayoutNode::Split {
                    split_id,
                    axis,
                    ratio: ratio.clamp(0.05, 0.95),
                    first,
                    second,
                })
            }
            LayoutNode::Split {
                split_id: id,
                axis: cur_axis,
                ratio: cur_ratio,
                first,
                second,
            } => {
                if let Some(next_first) = first.split_block(
                    anchor_id,
                    new_block_id.clone(),
                    split_id.clone(),
                    axis,
                    before,
                    ratio,
                ) {
                    return Some(LayoutNode::Split {
                        split_id: id.clone(),
                        axis: *cur_axis,
                        ratio: *cur_ratio,
                        first: Box::new(next_first),
                        second: second.clone(),
                    });
                }
                if let Some(next_second) =
                    second.split_block(anchor_id, new_block_id, split_id, axis, before, ratio)
                {
                    return Some(LayoutNode::Split {
                        split_id: id.clone(),
                        axis: *cur_axis,
                        ratio: *cur_ratio,
                        first: first.clone(),
                        second: Box::new(next_second),
                    });
                }
                None
            }
        }
    }

    pub fn remove_block(&self, target: &str) -> (Option<LayoutNode>, bool) {
        match self {
            LayoutNode::Terminal { block_id } => {
                if block_id == target {
                    (None, true)
                } else {
                    (Some(self.clone()), false)
                }
            }
            LayoutNode::Split {
                split_id,
                axis,
                ratio,
                first,
                second,
            } => {
                let (next_first, removed_first) = first.remove_block(target);
                if removed_first {
                    return match next_first {
                        Some(f) => (
                            Some(LayoutNode::Split {
                                split_id: split_id.clone(),
                                axis: *axis,
                                ratio: *ratio,
                                first: Box::new(f),
                                second: second.clone(),
                            }),
                            true,
                        ),
                        None => (Some((**second).clone()), true),
                    };
                }
                let (next_second, removed_second) = second.remove_block(target);
                if removed_second {
                    return match next_second {
                        Some(s) => (
                            Some(LayoutNode::Split {
                                split_id: split_id.clone(),
                                axis: *axis,
                                ratio: *ratio,
                                first: first.clone(),
                                second: Box::new(s),
                            }),
                            true,
                        ),
                        None => (Some((**first).clone()), true),
                    };
                }
                (Some(self.clone()), false)
            }
        }
    }

    /// Sets the share of the split `split` gives its first part (kept within 5…95 %). `None` when
    /// the layout has no such split, else whether the ratio changed.
    pub fn set_ratio(&mut self, split: &str, ratio: f64) -> Option<bool> {
        match self {
            LayoutNode::Terminal { .. } => None,
            LayoutNode::Split { split_id, ratio: current, first, second, .. } => {
                if split_id == split {
                    let next = ratio.clamp(0.05, 0.95);
                    let changed = (*current - next).abs() > 1e-9;
                    *current = next;
                    return Some(changed);
                }
                first.set_ratio(split, ratio).or_else(|| second.set_ratio(split, ratio))
            }
        }
    }

    pub fn contains_split(&self, split: &str) -> bool {
        match self {
            LayoutNode::Terminal { .. } => false,
            LayoutNode::Split { split_id, first, second, .. } => {
                split_id == split || first.contains_split(split) || second.contains_split(split)
            }
        }
    }

    fn region_count(&self, along: SplitAxis) -> usize {
        match self {
            LayoutNode::Split { axis, first, second, .. } if *axis == along => {
                first.region_count(along) + second.region_count(along)
            }
            _ => 1,
        }
    }

    /// The Mac app's Balance Splits (`PaneLayout.balanced`): every split shares its length out
    /// by how many panes lie along its axis on each side, so same-axis panes end up equal.
    pub fn balanced(&self) -> LayoutNode {
        match self {
            LayoutNode::Terminal { .. } => self.clone(),
            LayoutNode::Split { split_id, axis, first, second, .. } => {
                let (a, b) = (first.region_count(*axis), second.region_count(*axis));
                LayoutNode::Split {
                    split_id: split_id.clone(),
                    axis: *axis,
                    ratio: a as f64 / (a + b) as f64,
                    first: Box::new(first.balanced()),
                    second: Box::new(second.balanced()),
                }
            }
        }
    }

    /// A pane dragged onto an edge of another pane (the Mac app's pane drag): `block` leaves its
    /// place (its sibling takes the room) and splits `target` on `direction`'s side (left, right,
    /// up, down) at half, under a split named `split_id`. `None` when either pane is missing,
    /// they are the same, or the direction is unknown.
    pub fn move_block(&self, block: &str, target: &str, direction: &str, split_id: String) -> Option<LayoutNode> {
        if block == target || !self.contains_block(block) || !self.contains_block(target) {
            return None;
        }
        let (axis, before) = SplitAxis::from_direction(direction)?;
        let (rest, removed) = self.remove_block(block);
        if !removed {
            return None;
        }
        rest?.split_block(target, block.to_string(), split_id, axis, before, 0.5)
    }

    pub fn swap_blocks(&self, a: &str, b: &str) -> LayoutNode {
        match self {
            LayoutNode::Terminal { block_id } => {
                if block_id == a {
                    LayoutNode::Terminal {
                        block_id: b.to_string(),
                    }
                } else if block_id == b {
                    LayoutNode::Terminal {
                        block_id: a.to_string(),
                    }
                } else {
                    self.clone()
                }
            }
            LayoutNode::Split {
                split_id,
                axis,
                ratio,
                first,
                second,
            } => LayoutNode::Split {
                split_id: split_id.clone(),
                axis: *axis,
                ratio: *ratio,
                first: Box::new(first.swap_blocks(a, b)),
                second: Box::new(second.swap_blocks(a, b)),
            },
        }
    }

    /// Where `block` sits, so it can go back after floating (the Mac app's
    /// `PaneLayout.dockAnchor(for:)`): the split that holds it directly, its side and the panes on
    /// the other side. `None` for a layout of `block` alone or without it.
    pub fn dock_anchor(&self, block: &str) -> Option<DockAnchor> {
        let LayoutNode::Split { split_id, axis, ratio, first, second } = self else { return None };
        let anchor = |before: bool, other: &LayoutNode| DockAnchor {
            block_id: block.to_string(),
            split_id: split_id.clone(),
            axis: *axis,
            ratio: *ratio,
            before,
            siblings: other.block_ids(),
        };
        if matches!(&**first, LayoutNode::Terminal { block_id } if block_id == block) {
            return Some(anchor(true, second));
        }
        if matches!(&**second, LayoutNode::Terminal { block_id } if block_id == block) {
            return Some(anchor(false, first));
        }
        first.dock_anchor(block).or_else(|| second.dock_anchor(block))
    }

    /// `block` back beside the panes it left (`PaneLayout.restoring(_:anchor:)`): the smallest
    /// part holding every surviving sibling is split again under the anchor's divider, axis,
    /// ratio and side. `None` when none of the siblings is left.
    pub fn restoring(&self, block: &str, anchor: &DockAnchor) -> Option<LayoutNode> {
        let present = self.block_ids();
        let surviving: Vec<&String> = anchor.siblings.iter().filter(|s| present.contains(s)).collect();
        if surviving.is_empty() {
            return None;
        }
        Some(self.inserting(block, anchor, &surviving))
    }

    fn inserting(&self, block: &str, anchor: &DockAnchor, siblings: &[&String]) -> LayoutNode {
        if let LayoutNode::Split { split_id, axis, ratio, first, second } = self {
            let wrap = |a: LayoutNode, b: LayoutNode| LayoutNode::Split {
                split_id: split_id.clone(),
                axis: *axis,
                ratio: *ratio,
                first: Box::new(a),
                second: Box::new(b),
            };
            let (in_first, in_second) = (first.block_ids(), second.block_ids());
            if siblings.iter().all(|s| in_first.contains(s)) {
                return wrap(first.inserting(block, anchor, siblings), (**second).clone());
            }
            if siblings.iter().all(|s| in_second.contains(s)) {
                return wrap((**first).clone(), second.inserting(block, anchor, siblings));
            }
        }
        let leaf = LayoutNode::Terminal { block_id: block.to_string() };
        let (a, b) = if anchor.before { (leaf, self.clone()) } else { (self.clone(), leaf) };
        LayoutNode::Split {
            split_id: anchor.split_id.clone(),
            axis: anchor.axis,
            ratio: anchor.ratio,
            first: Box::new(a),
            second: Box::new(b),
        }
    }

    /// `block`'s rectangle as fractions of the layout's (x, y, width, height), gutters left out.
    pub fn unit_rect(&self, block: &str) -> Option<(f64, f64, f64, f64)> {
        self.unit_rect_in(block, (0.0, 0.0, 1.0, 1.0))
    }

    fn unit_rect_in(&self, block: &str, r: (f64, f64, f64, f64)) -> Option<(f64, f64, f64, f64)> {
        match self {
            LayoutNode::Terminal { block_id } => (block_id == block).then_some(r),
            LayoutNode::Split { axis, ratio, first, second, .. } => {
                let (x, y, w, h) = r;
                let (a, b) = match axis {
                    SplitAxis::Columns => ((x, y, w * ratio, h), (x + w * ratio, y, w * (1.0 - ratio), h)),
                    SplitAxis::Rows => ((x, y, w, h * ratio), (x, y + h * ratio, w, h * (1.0 - ratio))),
                };
                first.unit_rect_in(block, a).or_else(|| second.unit_rect_in(block, b))
            }
        }
    }
}

/// Where a floated pane came from (`PaneDockAnchor`): Dock puts it back beside `siblings`, on
/// the `before` side of a split named `split_id` with this axis and ratio.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DockAnchor {
    pub block_id: String,
    pub split_id: String,
    pub axis: SplitAxis,
    pub ratio: f64,
    pub before: bool,
    pub siblings: Vec<String>,
}

/// A floating pane group of a window (the Mac app's `FloatingPaneGroup`): its own split tree,
/// a frame in fractions of the window's floating canvas (x, y from its top left), and whether it
/// waits minimized in the taskbar.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct FloatingLayerSnapshot {
    pub layer_id: String,
    pub layout: LayoutNode,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub minimized: bool,
    /// Where each of the layer's panes was tiled before it floated, for Dock. Absent from older
    /// servers and for panes that started floating.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub anchors: Vec<DockAnchor>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProgramStatusRecord {
    pub id: String,
    pub state: i32,
    pub kind: i32,
    pub progress: i32,
    pub app: String,
    pub message: String,
    pub title: String,
    pub updated_at_ms: i64,
    /// Some client has shown this report (a Fugue tab on screen, the conversation in Fugue Agents,
    /// the terminal in a browser): every client clears its unseen dot. Kept while the record stays
    /// in the same state; a new state is unseen again. Absent from servers that predate it.
    #[serde(default)]
    pub seen: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BlockSnapshot {
    pub block_id: String,
    pub window_id: String,
    pub session_id: String,
    pub title: String,
    pub label: Option<String>,
    pub program_name: String,
    pub cwd: String,
    pub cols: u16,
    pub rows: u16,
    pub cell_width: u32,
    pub cell_height: u32,
    pub pid: i32,
    pub foreground_group: i32,
    pub starting: bool,
    pub exited: Option<i32>,
    pub output_seq: u64,
    #[serde(default)]
    pub statuses: BTreeMap<String, ProgramStatusRecord>,
    /// The block's activity as the server resolves it (`activity.v1`); absent from older servers.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub activity: Option<BlockActivity>,
    /// The coding agent the block runs, as a canonical id (`claude`, `codex`, `traex`, `agy`,
    /// `cursor`, `grok`, `gemini`); absent for none (`agent_meta.v1`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    /// The agent conversation's title as the server resolves it (Claude Code's session title,
    /// the Codex/TRAE thread name, Antigravity's or Cursor's chat title); absent when unknown
    /// (`agent_meta.v1`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_title: Option<String>,
    /// The registered command the agent runs on, or was to run on (`agent_commands.v1`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_command: Option<AgentCommandRun>,
    /// The agent is on another account or provider than the usual one, which `agent.quota` tells
    /// of: its quota is not this agent's (`agent_commands.v1`).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub own_account: bool,
}

/// What a client words the reason with why a registered command was not started.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentCommandDetails {
    /// The command's name, when the shell does not know it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub word: Option<String>,
    /// The folder or the agent that is registered, and the one the command uses.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub registered: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub found: Option<String>,
}

/// A terminal's agent on a registered command (`agent.commands.*`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentCommandRun {
    pub id: String,
    pub name: String,
    /// `starting`, `running` or `failed`: no agent was started, and what it was to be given went
    /// nowhere.
    pub state: String,
    /// The agent it starts, as `agent.catalog` names it: nothing says so while it is not there.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    /// Why it failed: `code` and `details` for clients, `message` for people.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub details: Option<AgentCommandDetails>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    /// The conversation it failed to reopen, and the mode it was to run in: another try asks for
    /// the same.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resume_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permission_mode: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct WindowSnapshot {
    pub window_id: String,
    pub session_id: String,
    pub label: String,
    pub focused_block_id: String,
    pub layout: LayoutNode,
    #[serde(default)]
    pub floating: Vec<FloatingLayerSnapshot>,
    pub zoomed_block_id: Option<String>,
    pub blocks: Vec<BlockSnapshot>,
    /// The rollup of the blocks' activity (`activity.v1`); absent from older servers.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub activity: Option<WindowActivity>,
    /// The user muted this window (tab): its agents' reports raise no notification or unread
    /// mark (`window.set_muted`, `agent_meta.v1`). False from older servers.
    #[serde(default)]
    pub muted: bool,
    /// Its panes, most recently focused first, by any client (`focus_order.v1`); the app orders
    /// a tab's stacked icons so. Empty from older servers.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub recent_focus: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SessionSnapshot {
    pub session_id: String,
    pub label: String,
    pub cwd: String,
    pub active_window_id: Option<String>,
    pub revision: u64,
    pub windows: Vec<WindowSnapshot>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ServerStateSnapshot {
    pub protocol: u32,
    pub server_pid: u32,
    pub version: String,
    pub sessions: Vec<SessionSnapshot>,
}

#[cfg(test)]
mod tests {
    use super::*;

    fn leaf(id: &str) -> Box<LayoutNode> {
        Box::new(LayoutNode::Terminal { block_id: id.into() })
    }

    fn split(id: &str, axis: SplitAxis, ratio: f64, first: Box<LayoutNode>, second: Box<LayoutNode>) -> Box<LayoutNode> {
        Box::new(LayoutNode::Split { split_id: id.into(), axis, ratio, first, second })
    }

    fn ratio_of(node: &LayoutNode, id: &str) -> Option<f64> {
        match node {
            LayoutNode::Terminal { .. } => None,
            LayoutNode::Split { split_id, ratio, first, second, .. } => {
                if split_id == id { Some(*ratio) } else { ratio_of(first, id).or_else(|| ratio_of(second, id)) }
            }
        }
    }

    #[test]
    fn a_split_takes_a_ratio_within_bounds() {
        let mut layout = *split("s1", SplitAxis::Columns, 0.5, leaf("a"), split("s2", SplitAxis::Rows, 0.5, leaf("b"), leaf("c")));
        assert_eq!(layout.set_ratio("s2", 0.3), Some(true));
        assert_eq!(ratio_of(&layout, "s2"), Some(0.3));
        assert_eq!(layout.set_ratio("s2", 0.3), Some(false));
        assert_eq!(layout.set_ratio("s1", 2.0), Some(true));
        assert_eq!(ratio_of(&layout, "s1"), Some(0.95));
        assert_eq!(layout.set_ratio("nope", 0.4), None);
    }

    #[test]
    fn balancing_counts_panes_along_each_axis() {
        // a | (b | c): the outer split gives a one third, the inner one splits evenly; a rows split
        // inside a column counts as one column.
        let layout = *split(
            "s1",
            SplitAxis::Columns,
            0.5,
            leaf("a"),
            split("s2", SplitAxis::Columns, 0.8, leaf("b"), split("s3", SplitAxis::Rows, 0.9, leaf("c"), leaf("d"))),
        );
        let balanced = layout.balanced();
        assert!((ratio_of(&balanced, "s1").unwrap() - 1.0 / 3.0).abs() < 1e-9);
        assert_eq!(ratio_of(&balanced, "s2"), Some(0.5));
        assert_eq!(ratio_of(&balanced, "s3"), Some(0.5));
        assert_eq!(balanced.block_ids(), vec!["a", "b", "c", "d"]);
    }

    #[test]
    fn a_moved_pane_leaves_its_place_and_splits_its_target() {
        // a | (b / c): c onto a's left edge gives (c | a) | b.
        let layout = *split("s1", SplitAxis::Columns, 0.5, leaf("a"), split("s2", SplitAxis::Rows, 0.5, leaf("b"), leaf("c")));
        let moved = layout.move_block("c", "a", "left", "s3".into()).unwrap();
        assert_eq!(moved.block_ids(), vec!["c", "a", "b"]);
        match &moved {
            LayoutNode::Split { split_id, first, second, .. } => {
                assert_eq!(split_id, "s1");
                assert!(matches!(**second, LayoutNode::Terminal { ref block_id } if block_id == "b"));
                assert!(matches!(**first, LayoutNode::Split { ref split_id, axis: SplitAxis::Columns, .. } if split_id == "s3"));
            }
            _ => panic!("{moved:?}"),
        }
        // Onto b's lower edge: a | (b / c) again, under the new split.
        let down = layout.move_block("c", "b", "down", "s4".into()).unwrap();
        assert_eq!(down.block_ids(), vec!["a", "b", "c"]);
        assert_eq!(ratio_of(&down, "s4"), Some(0.5));
        assert!(layout.move_block("a", "a", "left", "x".into()).is_none());
        assert!(layout.move_block("a", "zz", "left", "x".into()).is_none());
        assert!(layout.move_block("a", "b", "sideways", "x".into()).is_none());
    }

    #[test]
    fn a_floated_pane_docks_back_beside_its_siblings() {
        // a | (b / c): c floats, then docks back under b with s2's axis, ratio and side.
        let layout = *split("s1", SplitAxis::Columns, 0.4, leaf("a"), split("s2", SplitAxis::Rows, 0.3, leaf("b"), leaf("c")));
        let anchor = layout.dock_anchor("c").unwrap();
        assert_eq!((anchor.split_id.as_str(), anchor.axis, anchor.before), ("s2", SplitAxis::Rows, false));
        assert_eq!(anchor.siblings, vec!["b"]);
        let (rest, _) = layout.remove_block("c");
        let rest = rest.unwrap();
        let back = rest.restoring("c", &anchor).unwrap();
        assert_eq!(back, layout);
        // Its sibling gone: nothing to dock beside.
        let (alone, _) = rest.remove_block("b");
        assert!(alone.unwrap().restoring("c", &anchor).is_none());
        // The pane's rectangle, gutters left out: c is the lower 70 % of the right 60 %.
        let (x, y, w, h) = layout.unit_rect("c").unwrap();
        assert!((x - 0.4).abs() < 1e-9 && (y - 0.3).abs() < 1e-9 && (w - 0.6).abs() < 1e-9 && (h - 0.7).abs() < 1e-9);
        assert!(layout.unit_rect("zz").is_none());
        assert!(leaf("a").dock_anchor("a").is_none());
    }
}
