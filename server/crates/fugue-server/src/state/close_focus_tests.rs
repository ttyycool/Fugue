use super::*;

fn leaf(id: &str) -> LayoutNode {
    LayoutNode::Terminal { block_id: id.into() }
}

fn pair(id: &str, left: LayoutNode, right: LayoutNode) -> LayoutNode {
    LayoutNode::Split {
        split_id: id.into(),
        axis: SplitAxis::Columns,
        ratio: 0.5,
        first: Box::new(left),
        second: Box::new(right),
    }
}

fn window(id: &str) -> WindowRecord {
    WindowRecord {
        id: id.into(),
        label: String::new(),
        layout: leaf(id),
        floating: vec![],
        focused_block_id: id.into(),
        zoomed_block_id: None,
        muted: false,
        recent_focus: vec![id.into()],
    }
}

fn layer(id: &str, layout: LayoutNode, minimized: bool) -> FloatingLayerSnapshot {
    FloatingLayerSnapshot {
        layer_id: id.into(),
        layout,
        x: 0.1,
        y: 0.1,
        width: 0.4,
        height: 0.4,
        minimized,
        anchors: vec![],
    }
}

#[test]
fn closing_a_zoomed_split_uses_layout_order_and_prunes_history() {
    let mut w = window("a");
    w.layout = pair("outer", leaf("a"), pair("inner", leaf("b"), leaf("c")));
    w.set_focus("b".into());
    w.zoomed_block_id = Some("b".into());
    assert!(!w.close_pane("b"));
    assert_eq!(w.focused_block_id, "c");
    assert_eq!(w.recent_focus, ["c", "a"]);
    assert!(w.zoomed_block_id.is_none());
    assert!(!w.close_pane("c"));
    assert_eq!(w.focused_block_id, "a");
    assert!(w.close_pane("a"));
}

#[test]
fn last_tile_promotes_the_first_group_without_stealing_background_focus() {
    let mut w = window("a");
    w.floating = vec![
        layer("first", pair("split", leaf("b"), leaf("c")), true),
        layer("second", leaf("d"), false),
    ];
    let mut background = w.clone();
    background.set_focus("d".into());
    assert!(!background.close_pane("a"));
    assert_eq!(background.focused_block_id, "d");
    assert_eq!(background.layout.block_ids(), ["b", "c"]);
    assert!(!w.close_pane("a"));
    assert_eq!(w.layout.block_ids(), ["b", "c"]);
    assert_eq!(w.focused_block_id, "b");
    assert_eq!(w.floating[0].layer_id, "second");
}

#[test]
fn closing_a_floating_split_skips_minimized_neighbours_and_removes_its_anchor() {
    let mut w = window("a");
    let mut group = layer("first", pair("split", leaf("b"), leaf("c")), false);
    group.anchors.push(fugue_protocol::DockAnchor {
        block_id: "b".into(),
        split_id: "origin".into(),
        axis: SplitAxis::Columns,
        ratio: 0.5,
        before: false,
        siblings: vec!["a".into()],
    });
    w.floating = vec![group, layer("second", leaf("d"), true), layer("third", leaf("e"), false)];
    w.set_focus("b".into());
    assert!(!w.close_pane("b"));
    assert!(w.floating[0].anchors.is_empty());
    assert_eq!(w.focused_block_id, "c");
    assert!(!w.close_pane("c"));
    assert_eq!(w.focused_block_id, "e");
    assert!(!w.close_pane("e"));
    assert_eq!(w.focused_block_id, "a");
}

#[test]
fn closing_tabs_keeps_background_selection_then_uses_next_or_previous() {
    let mut session = SessionRecord {
        id: "session".into(),
        label: String::new(),
        cwd: String::new(),
        active_window_id: Some("c".into()),
        revision: 0,
        windows: ["a", "b", "c", "d"].into_iter().map(window).collect(),
    };
    session.remove_window_at(1);
    assert_eq!(session.active_window_id.as_deref(), Some("c"));
    session.remove_window_at(1);
    assert_eq!(session.active_window_id.as_deref(), Some("d"));
    session.remove_window_at(1);
    assert_eq!(session.active_window_id.as_deref(), Some("a"));
    session.remove_window_at(0);
    assert_eq!(session.active_window_id, None);
}
