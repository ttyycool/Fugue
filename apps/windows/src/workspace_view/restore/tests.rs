use super::*;
use serde_json::json;

fn snapshot() -> Snapshot {
    let (session, tab, pane) = (Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4());
    serde_json::from_value(json!({
        "format":FORMAT,"unconfirmed":0,
        "windows":[{"frame":{"x":0,"y":0,"w":900,"h":600},"active":session,"selected":[[session,tab]]}],
        "sessions":[{"id":session,"name":"Example","cwd":".",
            "tabs":[{"id":tab,"label":"Tab","layout":{"Leaf":pane},"floating":[],
            "focused":pane,"panes":[{"id":pane,"cwd":".","label":"Pane"}]}]}]
    })).unwrap()
}

#[test]
fn unavailable_server_preserves_the_saved_layout_until_a_session_opens() {
    let saved = snapshot();
    let mut state = Store {
        last: Some(saved.clone()),
        waiting_for_server: true,
        saved: Some(Instant::now()),
        ..Default::default()
    };
    let mut empty = saved.clone();
    empty.sessions.clear();
    assert!(!state.due(empty.clone(), Instant::now() + PERIOD));
    assert_eq!(state.last.as_ref(), Some(&saved));
    assert!(state.due(saved, Instant::now() + PERIOD));
    assert!(!state.waiting_for_server);
    state.due(empty, Instant::now() + PERIOD);
    assert!(state.last.as_ref().unwrap().sessions.is_empty());
}

#[test]
fn consumes_snapshot_once_and_bounds_the_crash_loop() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("state.json");
    let mut s = snapshot();
    for attempt in 1..=MAX_ATTEMPTS {
        write(&file, &s).unwrap();
        s = take(&file).unwrap();
        assert_eq!(s.unconfirmed, attempt);
        assert!(!file.exists());
    }
    write(&file, &s).unwrap();
    assert!(take(&file).is_none());
    assert!(!file.exists());
}
#[test]
fn refuses_unrecognized_or_inconsistent_layouts_before_spawning() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("state.json");
    let mut bad = snapshot();
    bad.format = "newer-version".into();
    write(&file, &bad).unwrap();
    assert!(take(&file).is_none());
    let mut value = serde_json::to_value(snapshot()).unwrap();
    value["sessions"][0]["tabs"][0]["focused"] = json!(Uuid::new_v4());
    std::fs::write(&file, value.to_string()).unwrap();
    assert!(take(&file).is_none());
    std::fs::write(&file, "{").unwrap();
    assert!(take(&file).is_none());
}
#[test]
fn coalesces_layout_changes_and_confirms_after_a_minute() {
    let start = Instant::now();
    let mut state = Store {
        launched: Some(start),
        attempts: 1,
        ..Store::default()
    };
    let mut s = snapshot();
    assert!(!state.due(s.clone(), start));
    s.windows[0].frame.x = 356.;
    assert!(!state.due(s.clone(), start + Duration::from_secs(1)));
    assert!(!state.due(s.clone(), start + Duration::from_secs(2)));
    assert!(state.due(s.clone(), start + Duration::from_secs(3)));
    assert_eq!(state.last.as_ref().unwrap().unconfirmed, 1);
    state.pending = None;
    state.saved = Some(start + Duration::from_secs(3));
    assert!(!state.due(s.clone(), start + Duration::from_secs(59)));
    assert!(state.due(s.clone(), start + Duration::from_secs(63)));
    assert_eq!(state.last.unwrap().unconfirmed, 0);
}
#[test]
fn view_ignores_vanished_sessions_and_tabs() {
    let id = Uuid::new_v4();
    let tab = crate::model::TabModel::single(Uuid::new_v4());
    let selected_tab = tab.id;
    let mut sessions = [SessionModel {
        id,
        name: "Other".into(),
        cwd: ".".into(),
        tabs: vec![tab],
        selected_tab,
        server_session_id: None,
        collapsed: false,
        remote_host_id: Some(Uuid::new_v4()),
        remote_host_name: None,
        panes: Default::default(),
        client: None,
    }];
    let mut active = id;
    let mut view = snapshot().windows.remove(0);
    view.selected[0].0 = id;
    view.apply(&mut sessions, &mut active);
    assert_eq!(active, id);
    assert_eq!(sessions[0].selected_tab, selected_tab);
    assert!(Session::capture(&sessions[0]).is_none());
}

#[test]
fn restores_to_largest_visible_display_and_rejects_detached_screen() {
    let screen = |x, w| Bounds::new(point(px(x), px(0.)), size(px(w), px(1080.)));
    let displays = [screen(0., 1920.), screen(-1440., 1440.)];
    let frame = Frame {
        x: -800.,
        y: 64.,
        w: 960.,
        h: 720.,
    };
    let placed = frame.placed(displays.into_iter()).unwrap();
    assert_eq!(placed.origin, point(px(-960.), px(64.)));
    assert!(frame
        .placed(std::iter::once(screen(1920., 1600.)))
        .is_none());
    let legacy = Frame { x: -640., y: 700., w: 550., h:320. };
    let restored = legacy.placed(displays.into_iter()).unwrap();
    assert_eq!(restored,Bounds::new(point(px(-760.),px(640.)),size(px(760.),px(440.))));
    let tiny=Bounds::new(point(px(-640.),px(700.)),size(px(640.),px(370.)));
    assert_eq!(legacy.placed(std::iter::once(tiny)),Some(tiny));
    let oversized = Frame {
        w: 2200.,
        h: 1500.,
        ..frame
    };
    assert_eq!(oversized.placed(displays.into_iter()).unwrap(), displays[0]);
}
