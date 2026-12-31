//! Drive the actual retry button against an in-memory server and verify the
//! target block before letting the next metadata report update the window.
use super::*;
use fugue_protocol::{
    AgentCommandDetails, AgentCommandRun, Frame, FrameKind, RpcRequest, RpcResponse,
};
use serde_json::json;

fn check_retry(wire: &mut tokio::io::DuplexStream) {
    crate::remote::runtime().block_on(async {
        tokio::time::timeout(Duration::from_secs(3),async {
            loop{
                let frame=Frame::read_from(&mut *wire).await.unwrap().unwrap();
                if frame.kind!=FrameKind::RpcRequest{continue;}
                let request:RpcRequest=serde_json::from_slice(&frame.payload).unwrap();
                if request.method!="agent.launch"{continue;}
                assert_eq!(request.params,json!({
                    "command_id":"cmd_studio","wait":false,
                    "target":{"kind":"block","block_id":"block:focus"},
                    "resume_id":"dc78942c-fe83-4726-99c0-f43ccd66e91b","permission_mode":"default"
                }));
                let response=RpcResponse::ok(request.id,json!({"block_id":"block:focus"}));
                Frame::new(FrameKind::RpcResponse,0,serde_json::to_vec(&response).unwrap())
                    .write_to(&mut *wire).await.unwrap();
                break;
            }
        }).await.expect("no retry request from the notice");
    });
}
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
    wait!(400);
    let window = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let (pane, mut wire) = TerminalPane::fixture_focus();
    let (other, _other_wire) = TerminalPane::fixture_focus();
    *pane.program_name.lock().unwrap() = "pwsh.exe".into();
    *pane.cwd.lock().unwrap() = r"C:\Projects\Meridian".into();
    pane.fixture_output(b"PS C:\\Projects\\Meridian> ");
    let mut run = AgentCommandRun {
        id: "cmd_studio".into(),
        name: "Studio".into(),
        agent: Some("codex".into()),
        state: "starting".into(),
        ..Default::default()
    };
    pane.sample_run(Some(&run));
    macro_rules! shot {
        ($name:literal) => {{
            view.update_in(cx, |_, _, cx| cx.notify()).unwrap();
            wait!(540);
            capture(window.hwnd, concat!("run-", $name));
        }};
    }
    view.update_in(cx, |v, w, cx| {
        v.prefs.motion = crate::config::Motion::Natural;
        v.prefs.tab_style = TabStyle::Above;
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
        v.prefs.follow_system = false;
        v.prefs.notifications.position = 5;
        let session = v.active_session_mut().unwrap();
        session.client = None;
        session.server_session_id = None;
        session.remote_host_id = None;
        session.tabs = vec![
            crate::model::TabModel::single(pane.id),
            crate::model::TabModel::single(other.id),
        ];
        session.selected_tab = session.tabs[0].id;
        session.panes = HashMap::from([(pane.id, pane.clone()), (other.id, other.clone())]);
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    shot!("starting");
    run.state = "failed".into();
    run.code = Some("agent_command_missing".into());
    run.details = Some(AgentCommandDetails {
        word: Some("codex-studio".into()),
        ..Default::default()
    });
    pane.sample_run(Some(&run));
    shot!("failed");
    view.update_in(cx, |v, _, cx| {
        if !crate::config::reduce_motion() {
            assert!(v.command_notice.transition.intermediate);
        }
        let session = v.active_session_mut().unwrap();
        session.selected_tab = session.tabs[1].id;
        cx.notify();
    })
    .unwrap();
    shot!("other");
    assert!(pane.failed_command().is_some());
    view.update_in(cx, |v, _, cx| {
        let session = v.active_session_mut().unwrap();
        session.selected_tab = session.tabs[0].id;
        cx.notify();
    })
    .unwrap();
    wait!(470);
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("ctrl-shift-.").unwrap(), cx))
        .unwrap();
    shot!("dismissed");
    assert!(pane.failed_command().is_none());
    run.state = "starting".into();
    pane.sample_run(Some(&run));
    run.state = "failed".into();
    run.resume_id = Some("dc78942c-fe83-4726-99c0-f43ccd66e91b".into());
    run.permission_mode = Some("default".into());
    pane.sample_run(Some(&run));
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        v.prefs.notifications.position = 1;
        v.change_tab_style(TabStyle::Left);
        cx.notify();
    })
    .unwrap();
    shot!("reopen");
    let point = view
        .update_in(cx, |v, _, _| v.command_notice.retry.get().unwrap())
        .unwrap();
    window.click(point.x.into(), point.y.into());
    wait!(300);
    check_retry(&mut wire);
    run.state = "running".into();
    pane.sample_run(Some(&run));
    shot!("running");
    view.update_in(cx, |v, _, cx| {
        v.prefs.motion = crate::config::Motion::Off;
        v.prefs.notifications.position = 3;
        v.active_session_mut().unwrap().remote_host_id = Some(Uuid::new_v4());
        cx.notify();
    })
    .unwrap();
    run.state = "failed".into();
    pane.sample_run(Some(&run));
    shot!("remote");
    pane.sample_run(None);
    shot!("cleared");
    assert!(pane.failed_command().is_none());
}
