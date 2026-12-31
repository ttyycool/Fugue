//! Use only development windows. Read the last successful SetOverlayIcon
//! result per HWND and save the exact raster artwork used by the native icons.
use super::*;
use crate::app_icon::{badge, Choice, Visibility};
pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    macro_rules! expect {
        ($n:expr,$windows:expr,$choice:expr) => {{
            let desired = ($n, $windows, $windows, Some(($n, $choice)));
            let mut last = None;
            for _ in 0..60 {
                wait!(75);
                let result = cx.update(|_, cx| activity_badge::fixture(cx)).unwrap();
                last = Some(result);
                if result == desired {
                    break;
                }
            }
            assert_eq!(last, Some(desired));
            eprintln!(
                "Badge verified {} across {} taskbar windows and tray",
                $n, $windows
            );
        }};
    }
    let main = cx.window_handle();
    let (agent, _wire) = TerminalPane::fixture_focus();
    let mut alert = BlockActivity::idle(0);
    alert.phase = Phase::Blocked;
    alert.seen = false;
    *agent.activity.lock().unwrap() = Some(alert);
    let first = view
        .update_in(cx, |v, w, cx| {
            v.prefs.language = Language::English;
            v.prefs.app_icon_visibility = Visibility::Both;
            v.prefs.notifications = Default::default();
            v.prefs.dark_mode = false;
            v.prefs.follow_system = false;
            v.prefs.tab_style = TabStyle::Left;
            v.prefs.sidebar_visible = true;
            v.prefs.sidebar_width = 252.;
            v.prefs.motion = Motion::Off;
            v.choose_icon(Choice::Bright, cx);
            let s = v.active_session_mut().unwrap();
            s.name = "Workspace".into();
            s.tabs[0].label = Some("Shell".into());
            let mut t = crate::model::TabModel::single(agent.id);
            t.label = Some("Review".into());
            s.tabs.push(t);
            s.panes.insert(agent.id, agent.clone());
            w.activate_window();
            cx.notify();
            own_handle(w)
        })
        .unwrap();
    expect!(1, 1, Choice::Bright);
    wait!(240);
    cx.background_executor()
        .spawn(async move { capture(first, "badge-unread") })
        .await;
    view.update_in(cx, |v, w, cx| v.open_replica(w, cx))
        .unwrap();
    expect!(1, 2, Choice::Bright);
    let mirror = cx
        .update(|_, cx| {
            cx.windows()
                .into_iter()
                .filter(|h| h.window_id() != main.window_id())
                .find_map(|h| h.downcast::<FugueWorkspace>())
                .unwrap()
        })
        .unwrap();
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::NewWindow, w, cx)
    })
    .unwrap();
    expect!(1, 3, Choice::Bright);
    let peer = cx
        .update(|_, cx| {
            cx.windows()
                .into_iter()
                .filter(|h| {
                    h.window_id() != main.window_id()
                        && h.window_id() != gpui::AnyWindowHandle::from(mirror).window_id()
                })
                .find_map(|h| h.downcast::<FugueWorkspace>())
                .unwrap()
        })
        .unwrap();
    let local = peer
        .update(cx, |v, _, _| v.focused_pane().unwrap())
        .unwrap();
    assert!(local.local_status.is_some());
    local.write_input(b"1..10 | ForEach-Object { [Console]::Write(([char]27).ToString()+']7501;state=done:id=task'+$_+[char]7) }; echo count-$((5*2))\r");
    expect!(11, 3, Choice::Bright);
    for _ in 0..50 {
        if local.search("count-10").total() > 0 {
            break;
        }
        wait!(60);
    }
    assert!(local.search("count-10").total() > 0);
    view.update_in(cx, |v, _, cx| {
        v.active_session_mut().unwrap().tabs[1].muted = true;
        cx.notify();
    })
    .unwrap();
    expect!(10, 3, Choice::Bright);
    peer.update(cx, |v, _, cx| {
        v.prefs.notifications.toggle(None, Some(Channel::Badge));
        v.choose_icon(Choice::Twilight, cx);
        v.prefs.save();
        cx.notify();
    })
    .unwrap();
    expect!(0, 3, Choice::Twilight);
    peer.update(cx, |v, _, cx| {
        v.prefs.notifications.toggle(None, Some(Channel::Badge));
        v.prefs.save();
        cx.notify();
    })
    .unwrap();
    expect!(10, 3, Choice::Twilight);
    view.update_in(cx, |_, w, _| w.activate_window()).unwrap();
    wait!(150);
    close_peer_window(peer, cx).await;
    expect!(0, 2, Choice::Twilight);
    view.update_in(cx, |v, _, cx| {
        v.active_session_mut().unwrap().tabs[1].muted = false;
        cx.notify();
    })
    .unwrap();
    expect!(1, 2, Choice::Twilight);
    mirror
        .update(cx, |v, w, cx| {
            let s = v.active_session_mut().unwrap();
            s.selected_tab = s.tabs[1].id;
            w.activate_window();
            cx.notify();
        })
        .unwrap();
    expect!(0, 2, Choice::Twilight);
    view.update_in(cx, |_, w, _| w.activate_window()).unwrap();
    wait!(150);
    close_peer_window(mirror, cx).await;
    expect!(0, 1, Choice::Twilight);
    view.update_in(cx, |v, w, cx| {
        v.prefs.notifications.toggle(None, Some(Channel::Tabs));
        w.activate_window();
        cx.notify();
    })
    .unwrap();
    agent.activity.lock().unwrap().as_mut().unwrap().seen = false;
    view.update_in(cx, |_, _, cx| cx.notify()).unwrap();
    expect!(1, 1, Choice::Twilight);
    wait!(250);
    cx.background_executor()
        .spawn(async move { capture(first, "badge-tabs-off") })
        .await;
    let out = FuguePreferences::config_path();
    for count in [0, 1, 10, 11, 99, 256] {
        let icon = badge::tray_icon(
            if count <= 1 {
                Choice::Bright
            } else {
                Choice::Twilight
            },
            true,
            count,
        );
        icon.save(out.with_file_name(format!("badge-tray-{count}.png")))
            .unwrap();
        badge::render(count, 32)
            .save(out.with_file_name(format!("badge-taskbar-{count}.png")))
            .unwrap();
    }
}
