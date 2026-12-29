//! Isolated terminal streams and saved-host fixtures. Never contact the test hosts.
use super::*;
use sidebar_footer::{Hosts, Popup};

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
    macro_rules! inspect {
        ($f:expr) => {
            view.update_in(cx, |v, _, _| ($f)(v)).unwrap()
        };
    }
    macro_rules! key {
        ($k:literal) => {{
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse($k).unwrap(), cx))
                .unwrap();
            wait!(140);
        }};
    }
    wait!(430);
    let t = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    macro_rules! shot {
        ($name:literal) => {{
            wait!(200);
            let hwnd = t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("footer-", $name)) })
                .await;
        }};
    }
    macro_rules! click {
        ($x:expr,$y:expr) => {{
            t.click($x, $y);
            wait!(170);
        }};
    }
    macro_rules! insert {
        ($s:literal) => {{
            view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, $s, w, cx))
                .unwrap();
            wait!(140);
        }};
    }
    let (a, mut wire) = TerminalPane::fixture_focus();
    let (b, mut other) = TerminalPane::fixture_focus();
    let online = Uuid::new_v4();
    let offline = Uuid::new_v4();
    let (prefs, old, active, hosts, local, remote) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            v.prefs.tab_style = TabStyle::Left;
            v.prefs.sidebar_visible = true;
            v.prefs.sidebar_width = 240.;
            v.prefs.preserve_sidebar_width = true;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.motion = Motion::Off;
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.light_theme_id = "lavender-postcard".into();
            v.prefs.dark_theme_id = "merino-dark".into();
            v.prefs.language = Language::English;
            v.prefs.blink_ms = 0;
            let active = v.active_session;
            let mut local = v.active_session().unwrap().clone();
            local.client = None;
            local.server_session_id = None;
            local.name = "Desktop".into();
            local.id = Uuid::new_v4();
            local.collapsed = false;
            local.tabs = vec![crate::model::TabModel::single(a.id)];
            local.tabs[0].label = Some("Editor".into());
            local.selected_tab = local.tabs[0].id;
            local.panes = HashMap::from([(a.id, a.clone())]);
            let mut remote = local.clone();
            remote.name = "Builds".into();
            remote.id = Uuid::new_v4();
            remote.remote_host_id = Some(online);
            remote.remote_host_name = Some("Orchard".into());
            remote.tabs = vec![crate::model::TabModel::single(b.id)];
            remote.tabs[0].label = Some("Agent 终端".into());
            remote.selected_tab = remote.tabs[0].id;
            remote.panes = HashMap::from([(b.id, b.clone())]);
            let ids = (local.id, remote.id);
            let old = std::mem::replace(&mut v.sessions, vec![local, remote]);
            v.active_session = ids.0;
            let hosts = std::mem::take(&mut v.remote_hosts);
            for (id, label, status) in [
                (
                    online,
                    "Orchard",
                    RemoteHostStatus::Connected(Default::default()),
                ),
                (
                    offline,
                    "Notebook",
                    RemoteHostStatus::Disconnected(String::new()),
                ),
            ] {
                v.remote_hosts.push(RemoteHostRuntime {
                    record: RemoteHostRecord {
                        id,
                        label: label.into(),
                        address: "http://example.invalid".into(),
                        kind: RemoteHostKind::Http,
                        token: None,
                    },
                    client: None,
                    status,
                });
            }
            v.focus_handle.focus(w);
            w.activate_window();
            cx.notify();
            (prefs, old, active, hosts, ids.0, ids.1)
        })
        .unwrap();
    t.send(WM_MOUSEMOVE, 470., 240., false);
    wait!(400);
    a.fixture_output(b"Local session");
    b.fixture_output(b"Build session");
    shot!("idle");
    // View keeps the same entries for all three layouts. The horizontal
    // strip offers Activity but no sidebar commands.
    view.update_in(cx, |v, w, cx| {
        for style in [TabStyle::Above, TabStyle::Right, TabStyle::Left] {
            v.prefs.tab_style = style;
            let menu = v.menu_items(AppMenuCategory::View, w);
            let row = |command| menu.iter().position(|entry| entry.command == Some(command)).unwrap();
            let sidebar = row(AppCommand::ToggleSidebar);
            let activity = row(AppCommand::ToggleActivity);
            let filter = row(AppCommand::FocusTabFilter);
            assert_eq!((activity, filter), (sidebar + 1, sidebar + 2));
            assert!(menu[activity].enabled);
            assert_eq!(menu[sidebar].enabled, style.is_sidebar());
            assert_eq!(menu[filter].enabled, style.is_sidebar());
            if style == TabStyle::Above {
                v.execute_command(AppCommand::FocusTabFilter, w, cx);
                assert!(v.prefs.tab_style == TabStyle::Above && !v.filter_focused);
            }
        }
        v.overlay = ActiveOverlay::AppMenu(AppMenuCategory::View, None);
        cx.notify();
    }).unwrap();
    key!("end");
    key!("up");
    key!("enter");
    assert!(inspect!(|v: &mut FugueWorkspace| v.filter_editing()));
    key!("escape");
    view.update_in(cx, |v, w, cx| {
        v.open_find(a.id, w);
        cx.notify();
    }).unwrap();
    insert!("Local");
    view.update_in(cx, |v, w, cx| v.execute_command(AppCommand::FocusTabFilter, w, cx)).unwrap();
    insert!("Editor");
    assert!(inspect!(|v: &mut FugueWorkspace| v.filter_editing() && v.filter_query == "Editor"));
    key!("escape");
    key!("escape");
    assert!(inspect!(|v: &mut FugueWorkspace| matches!(&v.overlay,
        ActiveOverlay::Find { pane, query } if *pane == a.id && query == "Local")));
    // The host button is inside the filter capsule. No mouse-down-out
    // will commit its marked text, and the menu must not steal the pane's
    // saved Find editor or accept input on its behalf.
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::FocusTabFilter, w, cx);
        v.replace_and_mark_text_in_range(None, "终端", Some(2..2), w, cx);
    }).unwrap();
    wait!(160);
    click!(25., 775.);
    assert!(inspect!(|v: &mut FugueWorkspace| v.footer.popup == Some(Popup::Filter)
        && v.filter_query == "终端" && !v.filter_focused
        && v.footer.line.marked(&v.filter_query).is_none()));
    shot!("find-hosts");
    key!("escape");
    assert!(inspect!(|v: &mut FugueWorkspace| matches!(&v.overlay,
        ActiveOverlay::Find {pane, query} if *pane == a.id && query == "Local")
        && v.palette_query.selected("Local") == (0..5)));
    t.send(WM_MOUSEMOVE, 470., 240., false);
    shot!("find-return");
    view.update_in(cx, |v, w, cx| v.execute_command(AppCommand::FocusTabFilter, w, cx)).unwrap();
    wait!(150);
    click!(216., 775.);
    assert!(inspect!(|v: &mut FugueWorkspace| v.footer.popup == Some(Popup::Session)));
    click!(440., 250.);
    assert!(inspect!(|v: &mut FugueWorkspace| v.footer.popup.is_none() && !v.filter_focused
        && v.filter_query == "终端" && matches!(&v.overlay,
            ActiveOverlay::Find {pane, query} if *pane == a.id && query == "Local")));
    insert!("restored");
    assert!(inspect!(|v: &mut FugueWorkspace| matches!(&v.overlay,
        ActiveOverlay::Find {query, ..} if query == "restored")));
    key!("escape");
    view.update_in(cx, |v, _, cx| {
        v.clear_filter();
        cx.notify();
    }).unwrap();
    a.expect_input(&mut wire, &[]);
    b.expect_input(&mut other, &[]);
    eprintln!("Filter composition and pane Find focus survived host and session popovers");
    wait!(160);
    t.send(WM_MOUSEMOVE, 80., 153., false);
    shot!("remote-header");
    view.update_in(cx, |v, _, cx| {
        v.prefs.motion = Motion::Snappy;
        cx.notify();
    })
    .unwrap();
    wait!(100);
    t.click(80., 153.);
    wait!(590);
    shot!("remote-folded");
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .host_sections
        .closed(Some(online))
        && !v.host_sections.closed(None)
        && v.close_anchors.frame(remote).is_none()
        && v.close_anchors.frame(local).is_some()));
    // Keyboard navigation traverses matching session tabs independently
    // of which rows the user currently wants to display.
    t.send(WM_MOUSEMOVE, 470., 240., false);
    view.update_in(cx, |v, w, cx| {
        v.prefs.motion = Motion::Off;
        v.execute_command(AppCommand::FocusTabFilter, w, cx);
    }).unwrap();
    key!("down");
    assert!(inspect!(|v: &mut FugueWorkspace| v.active_session == remote
        && v.host_sections.closed(Some(online)) && v.filter_editing()));
    shot!("folded-target");
    key!("up");
    assert!(inspect!(|v: &mut FugueWorkspace| v.active_session == local && v.filter_editing()));
    view.update_in(cx, |v, _, cx| {
        v.footer.hosts = Hosts::Selected(Default::default());
        cx.notify();
    }).unwrap();
    insert!("Orchard 终端");
    key!("enter");
    assert!(inspect!(|v: &mut FugueWorkspace| v.active_session == remote && !v.filter_focused
        && v.footer.hosts == Hosts::Selected(Default::default())
        && v.filter_query == "Orchard 终端"));
    shot!("hidden-target");
    key!("down");
    b.expect_input(&mut other, &[b"[B"]);
    a.expect_input(&mut wire, &[]);
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::FocusTabFilter, w, cx);
        v.clear_filter();
    }).unwrap();
    key!("up");
    key!("enter");
    assert!(inspect!(|v: &mut FugueWorkspace| v.active_session == local && !v.filter_focused));
    view.update_in(cx, |v, _, cx| {
        v.footer.hosts = Hosts::All;
        v.prefs.motion = Motion::Snappy;
        cx.notify();
    }).unwrap();
    wait!(240);
    eprintln!("Folded and hidden host targets preserved sidebar state and routed the next key");
    t.click(80., 153.);
    wait!(620);
    assert!(inspect!(|v: &mut FugueWorkspace| !v
        .host_sections
        .closed(Some(online))
        && v.close_anchors.frame(remote).is_some()
        && v.active_session == local));
    t.send(WM_MOUSEMOVE, 430., 320., false);
    view.update_in(cx, |v, _, cx| {
        v.prefs.motion = Motion::Off;
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    shot!("idle-dark");
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = false;
        cx.notify();
    })
    .unwrap();
    macro_rules! tip {
        ($name:literal, $x:expr, $y:expr, $owner:expr) => {{
            t.send(WM_MOUSEMOVE, $x, $y, false);
            wait!(900);
            assert_eq!(
                inspect!(|v: &mut FugueWorkspace| v.tips.visible_control()),
                Some($owner),
                $name
            );
            shot!($name);
            capture_tip_popup(view, cx, concat!("footer-", $name)).await;
        }};
    }
    tip!(
        "tip-new-tab",
        191.,
        83.,
        ChromeControl::Command(local, AppCommand::NewTab)
    );
    tip!("tip-collapse", 215., 83., ChromeControl::SessionFold(local));
    let first = inspect!(|v: &mut FugueWorkspace| v.sessions[0].selected_tab);
    tip!(
        "tip-close-tab",
        212.,
        115.,
        ChromeControl::Command(first, AppCommand::CloseTab)
    );
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .tab_preview
        .visible()
        .is_none()));
    t.send(WM_LBUTTONDOWN, 212., 115., true);
    t.send(WM_MOUSEMOVE, 451., 205., true);
    t.send(WM_LBUTTONUP, 451., 205., false);
    // Let the 500 ms warm delay window expire so the first filter
    // capture measures the 30 pt capsule without the tooltip shadow.
    wait!(650);
    assert!(inspect!(|v: &mut FugueWorkspace| v.close_prompt.is_none()
        && v.chrome_press.is_none()
        && v.active_session == local
        && v.sessions[0].selected_tab == first));
    // A press on a sibling control is a drag, not a filter preview.
    t.send(WM_MOUSEMOVE, 180., 775., false);
    t.send(WM_LBUTTONDOWN, 180., 775., true);
    t.send(WM_MOUSEMOVE, 25., 775., true);
    shot!("drag-filter");
    assert!(inspect!(|v: &mut FugueWorkspace| !v.footer.preview
        && v.footer.popup.is_none()
        && !v.filter_focused
        && v.tips.button_held()));
    t.send(WM_LBUTTONUP, 25., 775., false);
    wait!(150);
    assert!(inspect!(|v: &mut FugueWorkspace| v.footer.preview
        && v.footer.popup.is_none()
        && !v.filter_focused
        && !v.tips.button_held()));
    // A release inside a button disarms its tip until the next entry.
    t.send(WM_MOUSEMOVE, 410., 250., false);
    wait!(150);
    t.send(WM_MOUSEMOVE, 25., 775., false);
    shot!("hover");
    assert!(inspect!(
        |v: &mut FugueWorkspace| v.footer.preview && !v.filter_focused
    ));
    // The expanded glyph has a 22pt button inside the 30pt capsule.
    t.send(WM_MOUSEMOVE, 38., 775., false);
    shot!("filter-padding");
    assert!(inspect!(|v: &mut FugueWorkspace| v.footer.preview));
    tip!("tip-filter", 25., 775., ChromeControl::FilterHosts);
    tile_roundtrip::leave_window(t);
    wait!(240);
    assert!(inspect!(
        |v: &mut FugueWorkspace| !v.footer.preview && v.tips.visible_control().is_none()
    ));
    shot!("left-window");
    tip!("tip-session", 180., 775., ChromeControl::NewSession);
    // A second mouse button must not open a session menu. Releasing on
    // the neighbouring host button must not start adding a host either.
    t.send(WM_LBUTTONDOWN, 180., 775., true);
    shot!("new-held");
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            PostMessageW, WM_MBUTTONDOWN, WM_MBUTTONUP,
        };
        for (msg, flags) in [(WM_MBUTTONDOWN, 17), (WM_MBUTTONUP, 1)] {
            assert_ne!(
                unsafe { PostMessageW(t.hwnd as _, msg, flags, t.position(180., 775.)) },
                0
            );
        }
    }
    wait!(120);
    assert!(inspect!(|v: &mut FugueWorkspace| v.footer.popup.is_none()
        && v.chrome_press == Some(ChromeControl::NewSession)));
    t.send(WM_MOUSEMOVE, 216., 775., true);
    t.send(WM_LBUTTONUP, 216., 775., false);
    wait!(130);
    assert!(inspect!(|v: &mut FugueWorkspace| v.chrome_press.is_none()
        && v.footer.popup.is_none()
        && matches!(v.overlay, ActiveOverlay::None)));
    t.send(WM_MOUSEMOVE, 410., 250., false);
    wait!(130);
    tip!("tip-host", 216., 775., ChromeControl::AddHost);
    t.send(WM_MOUSEMOVE, 25., 775., false);
    wait!(180);
    click!(76., 775.);
    assert!(inspect!(|v: &mut FugueWorkspace| v.filter_editing()));
    insert!("Agnt");
    key!("left");
    key!("left");
    insert!("e");
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.filter_query.clone()),
        "Agent"
    );
    // The release may be the first event outside the editor. It must
    // extend the selection without activating the New Session button.
    t.send(WM_MOUSEMOVE, 42., 775., false);
    t.send(WM_LBUTTONDOWN, 42., 775., true);
    wait!(70);
    t.send(WM_LBUTTONUP, 216., 775., false);
    wait!(70);
    assert!(inspect!(|v: &mut FugueWorkspace| v.filter_editing()
        && v.footer.line.selected(&v.filter_query) == (0..5)
        && !v.footer.line.dragging()
        && v.footer.popup.is_none()));
    key!("ctrl-a");
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "终端", Some(2..2), w, cx)
    })
    .unwrap();
    shot!("ime");
    // Refocusing an already active filter must not discard IME preedit.
    view.update_in(cx, |v, w, cx| v.execute_command(AppCommand::FocusTabFilter, w, cx)).unwrap();
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .footer
        .line
        .marked(&v.filter_query)
        .is_some()
        && v.filter_query == "Agent"));
    insert!("终端");
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.filter_query.clone()),
        "终端"
    );
    // The drag release left the pointer over the relocated New Session
    // button. Sample both tints, with exactly the same query and layout.
    shot!("filtered-hover");
    t.send(WM_MOUSEMOVE, 470., 240., false);
    shot!("filtered");
    key!("down");
    assert_eq!(inspect!(|v: &mut FugueWorkspace| v.active_session), remote);
    assert!(inspect!(|v: &mut FugueWorkspace| v.filter_editing() && v.filter_query == "终端"));
    key!("up");
    assert!(inspect!(|v: &mut FugueWorkspace| v.active_session == remote && v.filter_editing()));
    key!("enter");
    assert!(!inspect!(|v: &mut FugueWorkspace| v.filter_focused));
    key!("down");
    b.expect_input(&mut other, &[b"\x1b[B"]);
    a.expect_input(&mut wire, &[]);
    click!(82., 775.);
    tip!("tip-clear", 184., 775., ChromeControl::ClearFilter);
    click!(184., 775.);
    assert!(inspect!(
        |v: &mut FugueWorkspace| v.filter_focused && v.filter_query.is_empty()
    ));
    view.update_in(cx, |v, w, cx| {
        // Clearing the filter ends the current preedit even though the same
        // field stays focused. Its delayed commit must not refill the query.
        v.replace_and_mark_text_in_range(None, "guo", None, w, cx);
        v.clear_filter();
        v.replace_text_in_range(None, "过", w, cx);
        assert!(v.filter_editing() && v.filter_query.is_empty());
    }).unwrap();
    insert!("Desktop");
    assert_eq!(inspect!(|v: &mut FugueWorkspace| v.filter_query.clone()), "Desktop");
    key!("escape");
    assert!(inspect!(
        |v: &mut FugueWorkspace| v.filter_focused && v.filter_query.is_empty()
    ));
    key!("escape");
    assert!(!inspect!(|v: &mut FugueWorkspace| v.filter_focused));
    click!(25., 775.);
    shot!("hosts");
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.footer.popup),
        Some(Popup::Filter)
    );
    t.send(WM_MOUSEMOVE, 96., 706., false);
    wait!(130);
    shot!("host-hover");
    t.send(WM_LBUTTONDOWN, 96., 706., true);
    shot!("host-held");
    t.send(WM_MOUSEMOVE, 184., 706., true);
    shot!("host-cross");
    t.send(WM_LBUTTONUP, 184., 706., false);
    wait!(150);
    assert!(inspect!(
        |v: &mut FugueWorkspace| v.footer.hosts == Hosts::All
    ));
    t.send(WM_LBUTTONDOWN, 184., 706., true);
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            PostMessageW, WM_MBUTTONDOWN, WM_MBUTTONUP,
        };
        for (msg, flags) in [(WM_MBUTTONDOWN, 17), (WM_MBUTTONUP, 1)] {
            assert_ne!(
                unsafe { PostMessageW(t.hwnd as _, msg, flags, t.position(184., 706.)) },
                0
            );
        }
    }
    shot!("check-held");
    assert!(inspect!(|v: &mut FugueWorkspace| v.footer.hosts
        == Hosts::All
        && v.tips.button_held()));
    t.send(WM_MOUSEMOVE, 96., 706., true);
    t.send(WM_LBUTTONUP, 96., 706., false);
    wait!(150);
    assert!(inspect!(
        |v: &mut FugueWorkspace| v.footer.hosts == Hosts::All
    ));
    t.send(WM_LBUTTONDOWN, 96., 706., true);
    t.send(WM_MOUSEMOVE, 96., 734., true);
    t.send(WM_LBUTTONUP, 96., 734., false);
    wait!(150);
    assert!(inspect!(
        |v: &mut FugueWorkspace| v.footer.hosts == Hosts::All
    ));
    t.send(WM_MOUSEMOVE, 184., 706., false);
    t.send(WM_LBUTTONDOWN, 184., 706., true);
    wait!(120);
    key!("escape");
    t.send(WM_LBUTTONUP, 184., 706., false);
    wait!(150);
    assert!(inspect!(
        |v: &mut FugueWorkspace| v.footer.popup.is_none() && v.footer.hosts == Hosts::All
    ));
    click!(25., 775.);
    assert!(inspect!(
        |v: &mut FugueWorkspace| v.footer.popup == Some(Popup::Filter)
    ));
    eprintln!("Footer drag hover, label and checkbox boundaries, middle release and Escape passed");
    click!(90., 641.);
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.footer.hosts == Hosts::Online),
        true
    );
    shot!("online");
    click!(96., 706.);
    assert!(inspect!(
        |v: &mut FugueWorkspace| v.footer.hosts == Hosts::Selected([Some(online)].into())
    ));
    shot!("only");
    click!(184., 734.);
    assert!(inspect!(|v: &mut FugueWorkspace| v.footer.hosts
        == Hosts::Selected([Some(online), Some(offline)].into())));
    shot!("multiple");
    click!(184., 678.);
    assert!(inspect!(
        |v: &mut FugueWorkspace| v.footer.hosts == Hosts::All
    ));
    click!(64., 678.);
    key!("escape");
    assert!(inspect!(|v: &mut FugueWorkspace| v.footer.popup.is_none()
        && v.footer.hosts == Hosts::Selected([None].into())
        && v.active_session == remote));
    t.send(WM_MOUSEMOVE, 430., 235., false);
    shot!("local");
    click!(25., 775.);
    click!(72., 613.);
    click!(472., 390.);
    assert!(inspect!(
        |v: &mut FugueWorkspace| v.footer.popup.is_none() && v.footer.hosts == Hosts::All
    ));
    click!(180., 775.);
    shot!("session");
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.footer.popup),
        Some(Popup::Session)
    );
    view.update_in(cx, |v, _, cx| {
        v.remote_hosts[0].record.label = "Orchard · Research · Build Agent · Singapore 01".into();
        v.remote_hosts[1].record.label = "Orchard · Research · Build Agent · Osaka 02".into();
        cx.notify();
    })
    .unwrap();
    shot!("session-long");
    t.send(WM_MOUSEMOVE, 143., 734., false);
    t.send(WM_LBUTTONDOWN, 143., 734., true);
    shot!("session-held");
    t.send(WM_MOUSEMOVE, 151., 698., true);
    t.send(WM_LBUTTONUP, 151., 698., false);
    wait!(160);
    assert!(inspect!(|v: &mut FugueWorkspace| v.footer.popup
        == Some(Popup::Session)
        && matches!(v.overlay, ActiveOverlay::None)
        && v.sessions.len() == 2));
    view.update_in(cx, |v, _, cx| {
        v.remote_hosts[0].record.label = "Orchard".into();
        v.remote_hosts[1].record.label = "Notebook".into();
        cx.notify();
    })
    .unwrap();
    wait!(140);
    click!(143., 734.);
    assert!(inspect!(|v: &mut FugueWorkspace| v.footer.popup.is_none()
        && matches!(&v.overlay, ActiveOverlay::Hosts(p) if p.kind == host_palette::Kind::Add)));
    key!("escape");
    assert!(inspect!(|v: &mut FugueWorkspace| matches!(
        v.overlay,
        ActiveOverlay::None
    )));
    t.send(WM_MOUSEMOVE, 470., 240., false);
    view.update_in(cx, |v, _, cx| {
        v.active_session = local;
        v.prefs.tab_style = TabStyle::Above;
        cx.notify();
    })
    .unwrap();
    wait!(350);
    tip!(
        "tip-switch",
        130.,
        23.,
        ChromeControl::Command(local, AppCommand::OpenSessionSwitcher)
    );
    click!(130., 23.);
    assert!(inspect!(|v: &mut FugueWorkspace| matches!(
        v.overlay,
        ActiveOverlay::SessionSwitcher { .. }
    )));
    key!("escape");
    t.send(WM_MOUSEMOVE, 470., 240., false);
    view.update_in(cx, |v, _, cx| {
        v.prefs.tab_style = TabStyle::Left;
        cx.notify();
    })
    .unwrap();
    wait!(300);
    view.update_in(cx, |v, w, cx| {
        v.active_session = local;
        v.prefs.motion = Motion::Natural;
        v.footer.elapsed = Some(0.070);
        v.execute_command(AppCommand::ToggleSidebar, w, cx);
        cx.notify()
    })
    .unwrap();
    shot!("closing");
    view.update_in(cx, |v, w, cx| {
        v.footer.elapsed = Some(0.);
        v.execute_command(AppCommand::ToggleSidebar, w, cx);
        cx.notify()
    })
    .unwrap();
    shot!("reversed");
    if !crate::config::reduce_motion() {
        // During reveal the cursor can be over the edge of the viewport
        // while the sidebar's own resize handle is still completely hidden.
        let x = inspect!(|v: &mut FugueWorkspace| {
            let shown = v.prefs.sidebar_width * v.sidebar_fraction;
            assert!(shown > 6. && shown < v.prefs.sidebar_width - 6.);
            shown - 3.
        });
        t.send(WM_MOUSEMOVE, x, 570., false);
        t.send(WM_LBUTTONDOWN, x, 570., true);
        wait!(100);
        assert!(inspect!(|v: &mut FugueWorkspace| v.resizing.is_none()));
        t.send(WM_LBUTTONUP, x, 570., false);
    }
    view.update_in(cx, |v, _, cx| {
        v.footer.elapsed = None;
        v.sidebar_motion = None;
        v.prefs.tab_style = TabStyle::Right;
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify()
    })
    .unwrap();
    wait!(340);
    tip!("tip-right-zh", 1256., 775., ChromeControl::AddHost);
    click!(1065., 775.);
    shot!("right");
    assert_eq!(
        inspect!(|v: &mut FugueWorkspace| v.footer.popup),
        Some(Popup::Filter)
    );
    key!("escape");
    click!(1220., 775.);
    shot!("right-session");
    key!("escape");
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::FocusTabFilter, w, cx);
        v.replace_text_in_range(None, "Editor", w, cx);
        v.footer.elapsed = Some(0.07);
        v.execute_command(AppCommand::ToggleSidebar, w, cx);
        cx.notify()
    })
    .unwrap();
    shot!("right-closing");
    assert!(!inspect!(|v: &mut FugueWorkspace| v.filter_focused));
    key!("down");
    a.expect_input(&mut wire, &[b"\x1b[B"]);
    b.expect_input(&mut other, &[]);
    view.update_in(cx, |v, _, cx| {
        v.footer = Default::default();
        v.sidebar_motion = None;
        v.filter_query.clear();
        v.filter_focused = false;
        v.sessions = old;
        v.active_session = active;
        v.remote_hosts = hosts;
        v.prefs = prefs;
        v.prefs.save();
        cx.notify();
    })
    .unwrap();
    eprintln!(
        "Sidebar filter passed editing, IME, host selection, menu dismissal, reversal and terminal focus"
    );
    wait!(180);
}
