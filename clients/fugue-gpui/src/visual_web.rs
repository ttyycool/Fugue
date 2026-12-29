//! Real Web Shell RPCs on a private pipe. Intercept just the final browser
//! and clipboard handoff. Never print or capture an unmasked link.
use super::*;
use crate::chrome::WebCommand::*;
use crate::server_settings::Report;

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
    macro_rules! key {
        ($key:literal) => {{
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse($key).unwrap(), cx))
                .unwrap();
            wait!(185);
        }};
    }
    macro_rules! inspect {
        ($f:expr) => {
            view.update_in(cx, |v, _, _| ($f)(v)).unwrap()
        };
    }
    let mut server = host_roundtrip::Sandbox::new();
    let local = server.start();
    let snap = local
        .create_session(Some("Preview"), None, 100, 30)
        .unwrap();
    let session = SessionModel::from_server_snapshot(&snap, local.clone()).unwrap();
    let block = session.focused_pane().unwrap().block_id.clone().unwrap();
    let sid = session.id;
    let (prefs, previous, active, services, page) = view
        .update_in(cx, |v, w, cx| {
            let saved = (
                v.prefs.clone(),
                v.local_server.replace(local.clone()),
                v.active_session,
                std::mem::take(&mut v.services),
                v.settings_page,
            );
            v.services.report = Some(Report::empty());
            v.services.loaded = Some(std::time::Instant::now());
            v.active_session = session.id;
            v.sessions.push(session);
            v.prefs.language = Language::English;
            v.prefs.motion = Motion::Off;
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.light_theme_id = "lavender-postcard".into();
            v.prefs.dark_theme_id = "merino-dark".into();
            v.prefs.shortcuts = Default::default();
            v.focus_handle.focus(w);
            cx.notify();
            saved
        })
        .unwrap();
    wait!(450);
    let main = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(main);
    main.send(WM_MOUSEMOVE, 215., 280., false);
    macro_rules! shot {
        ($h:expr,$name:literal) => {{
            let hwnd = $h;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    macro_rules! query {
        ($text:literal) => {{
            view.update_in(cx, |v, w, cx| {
                v.execute_command(AppCommand::OpenCommandPalette, w, cx);
                v.replace_text_in_range(None, $text, w, cx);
                cx.notify();
            })
            .unwrap();
            wait!(450);
        }};
    }
    macro_rules! commands {
        () => {
            view.update_in(cx, |v, w, cx| {
                let ActiveOverlay::CommandPalette { query, .. } = &v.overlay else {
                    panic!("missing palette")
                };
                v.palette_rows(query, w, cx)
                    .into_iter()
                    .filter_map(|row| match row.target {
                        palette_results::Target::Command(AppCommand::WebShell(action)) => {
                            Some(action)
                        }
                        _ => None,
                    })
                    .collect::<Vec<_>>()
            })
            .unwrap()
        };
    }
    macro_rules! run {
        ($text:literal,$action:expr) => {{
            query!($text);
            assert_eq!(commands!().first(), Some(&$action));
            key!("enter");
            wait!(480);
        }};
    }
    macro_rules! settings {
        ($name:literal) => {{
            let handle = inspect!(|v: &mut FugueWorkspace| {
                assert_eq!(v.settings_page, SettingsTab::Integrations);
                assert!(v.search.target.get().is_none() && v.search.query.is_empty());
                v.settings_window.unwrap()
            });
            let t = handle.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
            shot!(t.hwnd, $name);
            t.click(25., 25.);
            wait!(470);
            assert!(handle.update(cx, |_, _, _| ()).is_err());
            view.update_in(cx, |v, w, cx| {
                v.focus_handle.focus(w);
                cx.notify();
            })
            .unwrap();
        }};
    }
    query!("Web Shell");
    let off = commands!();
    assert_eq!(off.len(), 3);
    assert!([Copy, Settings, SetEnabled(true)]
        .iter()
        .all(|a| off.contains(a)));
    shot!(main.hwnd, "web-cmd-off");
    run!("Copy Web Shell URL", Copy);
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .fixture_web_result()
        .is_none()));
    settings!("web-cmd-fallback");
    run!("Enable Web Shell", SetEnabled(true));
    // Closing Settings releases its report. Check the daemon itself and
    // the palette's cached availability independently of that window.
    let status = || {
        serde_json::from_value::<crate::server_settings::Web>(
            local
                .call_rpc("webshell.status", serde_json::json!({}))
                .unwrap(),
        )
        .unwrap()
    };
    let enabled = status();
    assert!(enabled.enabled && enabled.url.is_some());
    assert!(inspect!(
        |v: &mut FugueWorkspace| v.web_command_available(Browser)
    ));
    query!("Web Shell");
    let on = commands!();
    assert_eq!(on.len(), 6);
    assert!(
        [Copy, Settings, SetEnabled(false), Browser, Rotate, CopyTab]
            .iter()
            .all(|a| on.contains(a))
    );
    shot!(main.hwnd, "web-cmd-on");
    run!("Copy Web Shell URL", Copy);
    let (action, url) = inspect!(|v: &mut FugueWorkspace| v.fixture_web_result().unwrap());
    assert_eq!(action, Copy);
    run!("Copy Web Shell Link to Current Tab", CopyTab);
    let (action, target) = inspect!(|v: &mut FugueWorkspace| v.fixture_web_result().unwrap());
    assert_eq!(action, CopyTab);
    assert!(Some(target) == tab_menu::web_link(&url, &block));
    run!("Open Web Shell in Browser", Browser);
    let (action, browser) = inspect!(|v: &mut FugueWorkspace| v.fixture_web_result().unwrap());
    assert!(action == Browser && browser == url);
    run!("Rotate Web Shell URL", Rotate);
    run!("Copy Web Shell URL", Copy);
    let (_, rotated) = inspect!(|v: &mut FugueWorkspace| v.fixture_web_result().unwrap());
    assert!(rotated != url);
    let mut report = Report::empty();
    report.web = Ok(status());
    assert!(report.web.as_ref().unwrap().url.as_ref() == Some(&rotated));
    inspect!(|v: &mut FugueWorkspace| v.services.report = Some(report));
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = true;
        v.prefs.language = Language::SimplifiedChinese;
        v.services.loaded = Some(std::time::Instant::now());
        cx.notify();
    })
    .unwrap();
    query!("Web Shell");
    assert_eq!(commands!().len(), 6);
    shot!(main.hwnd, "web-cmd-on-zh");
    run!("Web Shell 设置与二维码", Settings);
    settings!("web-cmd-settings-zh");
    run!("关闭 Web Shell", SetEnabled(false));
    query!("Web Shell");
    assert_eq!(commands!().len(), 3);
    shot!(main.hwnd, "web-cmd-off-zh");
    key!("escape");
    key!("escape");
    assert!(!local
        .call_rpc("webshell.status", serde_json::json!({}))
        .unwrap()["enabled"]
        .as_bool()
        .unwrap());
    // A second client changed the service. Keep the user's highlighted row
    // while the status response expands the list under it.
    local
        .call_rpc("webshell.set_enabled", serde_json::json!({"enabled":true}))
        .unwrap();
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::OpenCommandPalette, w, cx);
        v.replace_text_in_range(None, "Web Shell", w, cx);
        let rows = v.palette_rows("Web Shell", w, cx);
        let copy = rows
            .iter()
            .position(|r| r.target == palette_results::Target::Command(AppCommand::WebShell(Copy)))
            .unwrap();
        assert!(copy > 0);
        let ActiveOverlay::CommandPalette { selected, .. } = &mut v.overlay else {
            panic!("missing palette")
        };
        *selected = copy;
        cx.notify();
    })
    .unwrap();
    wait!(450);
    assert_eq!(commands!().len(), 6);
    shot!(main.hwnd, "web-cmd-refreshed");
    key!("enter");
    wait!(310);
    assert!(inspect!(|v: &mut FugueWorkspace| v
        .fixture_web_result()
        .is_some_and(
            |(action, url)| action == Copy && Some(url) == status().url
        )));
    local
        .call_rpc("webshell.set_enabled", serde_json::json!({"enabled":false}))
        .unwrap();
    query!("Web Shell");
    assert_eq!(commands!().len(), 3);
    key!("escape");
    key!("escape");
    view.update_in(cx, |v, w, cx| {
        v.overlay = ActiveOverlay::None;
        v.active_session = active;
        v.sessions.retain(|s| s.id != sid);
        v.prefs = prefs;
        v.prefs.save();
        v.local_server = previous;
        v.services = services;
        v.settings_page = page;
        v.settings_back.clear();
        v.settings_forward.clear();
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    local.destroy_session(&snap.session_id);
    local.disconnect();
    server.stop();
    eprintln!("Web Shell palette verified on a private pipe with real enable, rotate, copy, tab target, browser handoff, settings and disable");
}
