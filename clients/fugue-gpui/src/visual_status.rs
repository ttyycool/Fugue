//! Real local ConPTY processes, no account, server or PTY fixtures.
use super::*;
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
    macro_rules! until {
        ($test:expr) => {{
            for _ in 0..100 {
                if $test {
                    break;
                }
                wait!(60);
            }
            assert!($test, "{}", stringify!($test));
        }};
    }
    macro_rules! key {
        ($k:literal) => {{
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse($k).unwrap(), cx))
                .unwrap();
            wait!(190);
        }};
    }
    macro_rules! notices {
        () => {
            cx.update(|_, cx| terminal_notice::fixture(cx)).unwrap()
        };
    }
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    target.send(WM_MOUSEMOVE, 640., 530., false);
    macro_rules! shot {
        ($s:literal) => {{
            wait!(280);
            let hwnd = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("status-", $s)) })
                .await;
        }};
    }
    let script = r#"
$e=[char]27
function Report([string]$record) { [Console]::Write("$e]7501;$record$([char]7)") }
[Console]::WriteLine('Project build')
Report 'state=working:app=codex:progress=23:title=QnVpbGQ='
Report 'state=working:id=verify:progress=36:title=VGVzdHM='
Report 'state=blocked:id=verify/review:kind=permission:msg=UmV2aWV3IGNoYW5nZXM/:title=UmV2aWV3'
[Console]::WriteLine('Waiting for review')
$k=[Console]::ReadKey($true)
[Console]::WriteLine("Accepted $($k.Key)")
Report 'state=clear:id=verify'
Report 'state=done:app=codex:title=QnVpbGQ=:msg=QWxsIGNoZWNrcyBwYXNzZWQ='
[Console]::WriteLine('All checks passed')
$k=[Console]::ReadKey($true)
[Console]::WriteLine("Input $($k.Key)")
$null=[Console]::ReadKey($true)
Report 'state=error:app=codex:title=QnVpbGQ=:msg=UmV0cnk='
$retry=[Console]::ReadKey($true)
if ($retry.Key -ne 'R') { exit 38 }
[Console]::WriteLine('Process finished')
exit 37
"#;
    let p = TerminalPane::spawn_command(
        None,
        100,
        28,
        Some(vec![
            "powershell.exe".into(),
            "-NoProfile".into(),
            "-NoLogo".into(),
            "-Command".into(),
            script.into(),
        ]),
    )
    .unwrap();
    let (sessions, active, prefs) = view
        .update_in(cx, |v, w, cx| {
            let mut s = SessionModel::new_local("Workspace".into(), None).unwrap();
            s.tabs[0].label = Some("Shell".into());
            let mut t = crate::model::TabModel::single(p.id);
            t.label = Some("Agent".into());
            s.panes.insert(p.id, p.clone());
            s.tabs.push(t);
            let active = std::mem::replace(&mut v.active_session, s.id);
            let old = std::mem::replace(&mut v.sessions, vec![s]);
            let prefs = std::mem::take(&mut v.prefs);
            v.prefs.language = Language::English;
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.dark_mode = false;
            v.prefs.follow_system = false;
            v.prefs.blink_ms = 0;
            v.focus_handle.focus(w);
            cx.notify();
            (old, active, prefs)
        })
        .unwrap();
    until!(p.search("Waiting for review").total() > 0);
    until!(p.activity_phase() == Some(Phase::Blocked));
    until!(!notices!().is_empty());
    let alerts = notices!();
    assert_eq!(alerts.len(), 1);
    assert_eq!(alerts[0].1, p.id);
    assert_eq!(alerts[0].2.title, "Review");
    assert_eq!(alerts[0].2.body, "Review changes?");
    assert!(p.unseen());
    {
        let g = p.reports.lock().unwrap();
        let r = g.as_ref().unwrap();
        assert_eq!(r.len(), 3);
        assert_eq!(r["verify/review"].app, "codex");
        assert_eq!(r["verify"].progress, 36);
    }
    shot!("question");
    key!("ctrl-.");
    shot!("processes");
    view.update_in(cx, |v, _, cx| {
        assert!(v.panel_open());
        let ids = &v.activity_panel.anchors;
        assert_eq!(ids.len(), 3);
        for key in ["", "verify", "verify/review"] {
            let tab = v.active_session().unwrap().tabs[1].id;
            assert!(ids.contains_key(&activity_panel::Id::Process(tab, p.id, key.to_owned())))
        }
        v.prefs.notifications.show_processes_in_activity = false;
        cx.notify();
    })
    .unwrap();
    shot!("grouped");
    view.update_in(cx, |v, _, _| assert_eq!(v.activity_panel.anchors.len(), 1))
        .unwrap();
    key!("escape");
    cx.update(|_, cx| terminal_notice::click(alerts[0].0, cx))
        .unwrap();
    until!(!p.unseen());
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.focused_pane().unwrap().id, p.id);
        v.replace_text_in_range(None, "y", w, cx);
    })
    .unwrap();
    until!(p.search("Accepted Y").total() > 0 && p.activity_phase() == Some(Phase::Done));
    until!(!notices!().is_empty());
    assert_eq!(p.reports.lock().unwrap().as_ref().unwrap().len(), 1);
    assert_eq!(notices!()[0].2.body, "All checks passed");
    shot!("done");
    target.click(615., 415.);
    until!(p.activity_phase().is_none());
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "k", w, cx))
        .unwrap();
    until!(p.search("Input K").total() > 0);
    shot!("acknowledged");
    p.write_input(b"q");
    until!(p.activity_phase() == Some(Phase::Error));
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        WM_MBUTTONDOWN, WM_MBUTTONUP, WM_RBUTTONDOWN, WM_RBUTTONUP,
    };
    view.update_in(cx, |v, _, _| v.prefs.pastes_on_middle_click = false).unwrap();
    for msg in [WM_MBUTTONDOWN, WM_MBUTTONUP] {
        target.send(msg, 615., 415., false);
    }
    wait!(250);
    assert_eq!(p.activity_phase(), Some(Phase::Error));
    for msg in [WM_RBUTTONDOWN, WM_RBUTTONUP] {
        target.send(msg, 615., 415., false);
    }
    until!(p.activity_phase().is_none());
    view.update_in(cx, |v, _, _| assert!(matches!(v.overlay, ActiveOverlay::PaneMenu(_)))).unwrap();
    shot!("acknowledged-menu");
    key!("escape");
    view.update_in(cx, |v, w, cx| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert!(v.terminal_focus.owns(&p));
        v.replace_text_in_range(None, "r", w, cx)
    }).unwrap();
    eprintln!("Middle click retained the error, right click acknowledged it and Escape restored terminal focus");
    until!(p.search("Process finished").total() > 0);
    until!(p.exit.code() == Some(37));
    shot!("exited");
    target.expect_hit(135.,64.,true,cx).await;
    shot!("exit-caption");
    // Exiting leaves the program title reserved for pane gestures. Only
    // the exit code and surrounding blank header can move the window.
    target.expect_hit(58.,64.,false,cx).await;
    shot!("exit-handle");
    cursor_roundtrip::release_caption(target,58.,64.,false,cx).await;
    cursor_roundtrip::move_caption(target,135.,64.,cx).await;
    target.send(WM_MOUSEMOVE,640.,530.,false);
    view.update_in(cx, |v, _, cx| {
        let session = v.active_session_mut().unwrap();
        session.split_focused(SplitAxis::Columns).unwrap();
        let tab = session.active_tab_mut().unwrap();
        tab.focus(p.id);
        let PaneLayout::Split { ratio, .. } = &mut tab.layout else { unreachable!() };
        *ratio = 0.24;
        *p.label.lock().unwrap() = Some("Long-running build and verification".into());
        *p.cwd.lock().unwrap() = "D:/projects/verification/results".into();
        cx.notify();
    })
    .unwrap();
    wait!(600);
    shot!("exited-split");
    assert!(!p.accepts_input());
    assert!(p.search("Process finished").total() > 0);
    view.update_in(cx, |v, _, cx| {
        v.sessions = sessions;
        v.active_session = active;
        v.prefs = prefs;
        cx.notify();
    })
    .unwrap();
    wait!(420);
    eprintln!("Local ConPTY statuses: three records, one group, notification focus, child clear, click acknowledgement and keyboard input passed");
}
