//! Same-window handoff, using a real private server and two offline CLI fixtures.
use super::*;
use fugue_protocol::SessionSnapshot;
use serde_json::{json, Value};
use std::fs;

async fn sheet_caption(t: LightTarget, cx: &mut gpui::AsyncWindowContext) {
    use windows_sys::Win32::UI::WindowsAndMessaging::{IsWindowVisible, WM_CLOSE};
    // Check the native resize edge as well as the GPUI button. An occluding
    // backdrop alone can hide a click but cannot intercept these messages.
    t.expect_hit(324., 1., false, cx).await;
    t.click(25., 25.);
    t.send(WM_CLOSE, 0., 0., false);
    cx.background_executor().timer(Duration::from_millis(150)).await;
    assert_ne!(unsafe { IsWindowVisible(t.hwnd as _) }, 0);
}

// A single-page document with two colored halves. A blank PDF viewer's
// navigation bar cannot satisfy the rendered-page assertions.
fn preview_pdf() -> String {
    let mut pdf = String::from("%PDF-1.4\n");
    let drawing = "0.85 0.24 0.36 rg 0 0 160 320 re f\n0.13 0.73 0.55 rg 160 0 160 320 re f\n";
    let stream = format!("<< /Length {} >>\nstream\n{drawing}endstream", drawing.len());
    let mut index = String::from("xref\n0 5\n0000000000 65535 f \n");
    for (n, object) in [
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 320 320] /Resources <<>> /Contents 4 0 R >>",
        &stream,
    ].into_iter().enumerate() {
        index.push_str(&format!("{:010} 00000 n \n", pdf.len()));
        pdf.push_str(&format!("{} 0 obj\n{object}\nendobj\n", n + 1));
    }
    pdf.push_str(&format!("{index}trailer\n<< /Size 5 /Root 1 0 R >>\nstartxref\n{}\n%%EOF\n", pdf.len()));
    pdf
}

fn prepare_worktree(cwd: &std::path::Path, clean: bool) {
    use std::os::windows::process::CommandExt;
    let git = |args: &[&str]| {
        let output = std::process::Command::new("git")
            .current_dir(cwd)
            .args([
                "-c",
                "core.hooksPath=disabled",
                "-c",
                "user.name=Fugue",
                "-c",
                "user.email=test@example.invalid",
            ])
            .args(args)
            .creation_flags(0x08000000)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    };
    let notes = cwd.join("notes.txt");
    if !clean {
        assert!(!notes.exists() && !cwd.join(".git").exists());
        git(&["init", "-q", "-b", "feature/meridian"]);
        // Windows may write helper files (Microsoft/) under this isolated home.
        // Only the test text file belongs to the worktree for this scenario.
        fs::write(
            cwd.join(".git/info/exclude"),
            "/*
!/notes.txt
",
        )
        .unwrap();
    }
    fs::write(&notes, "start\nbefore\nend\n").unwrap();
    git(&["add", "notes.txt"]);
    if !clean {
        if cwd.join("a/route.rs").is_file() {
            git(&["add", "-f", "a/route.rs", "src/ui/route.rs"]);
        }
        git(&["commit", "--no-gpg-sign", "-qm", "base"]);
        fs::write(&notes, "start\nafter\nready\nend\n").unwrap();
        git(&["add", "notes.txt"]);
    }
}

struct Scratch {
    server: host_roundtrip::Sandbox,
    client: Arc<FugueClient>,
    before: SessionSnapshot,
}
fn start() -> Scratch {
    let mut server = host_roundtrip::Sandbox::new();
    let root = server.dir.path().to_owned();
    let cwd = root.join("Meridian");
    fs::create_dir_all(&cwd).unwrap();
    fs::create_dir_all(root.join("sessions")).unwrap();
    fs::write(root.join("isolated-switch"), "offline").unwrap();
    for exe in ["codex.exe", "claude.exe"] {
        fs::copy(std::env::current_exe().unwrap(), root.join(exe)).unwrap();
    }
    let summary = if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-links") {
        for dir in ["src/ui", "a", "docs"] {
            fs::create_dir_all(cwd.join(dir)).unwrap();
        }
        fs::write(cwd.join("a/route.rs"), "// Shorter unchanged file").unwrap();
        fs::write(cwd.join("src/ui/route.rs"), "// Before").unwrap();
        prepare_worktree(&cwd, false);
        fs::write(
            cwd.join("src/ui/route.rs"),
            "// Changed file\nfn route() {\n    let active = true;\n}\n",
        )
        .unwrap();
        fs::write(cwd.join("Makefile"), "all:\n\tcargo check\n").unwrap();
        fs::write(
            cwd.join("docs/guide.md"),
            "# Guide\n\n[Sibling file](sibling.rs#L2)\n",
        )
        .unwrap();
        fs::write(
            cwd.join("docs/sibling.rs"),
            "// Sibling file\nfn start() {}\n",
        )
        .unwrap();
        let detail = cwd.join("docs/说明 file.rs");
        fs::write(&detail, "// File URL\nfn detail() {}\n").unwrap();
        let url = url::Url::from_file_path(&detail).unwrap();
        let absolute = cwd.join("src/ui/route.rs");
        format!("All four corners are symmetric.\n\n`store.activeTranscript`   `foo.bar`   `--verbose`\n\n`route.rs:3:7`   `Makefile`   `src\\ui\\route.rs:2`\n\n[File URL]({url}#L2-L3)   [Drive path]({}#L3)   [Read guide](docs/guide.md)",absolute.display())
    } else {
        "All four corners are symmetric.".to_string()
    };
    let id = Uuid::new_v4();
    let mut lines = String::new();
    for (kind, payload) in [
        ("session_meta", json!({"id":id,"cwd":cwd})),
        ("turn_context", json!({"model":"codex"})),
        (
            "event_msg",
            json!({"type":"user_message","message":"Review the window frame."}),
        ),
        (
            "event_msg",
            json!({"type":"item_completed","item":{"type":"UserMessage","content":"Review the window frame."}}),
        ),
        (
            "event_msg",
            json!({"type":"item_completed","item":{"type":"AgentMessage","phase":"commentary","content":"I’ll check the **window corners** and compare both themes."}}),
        ),
        (
            "event_msg",
            json!({"type":"item_completed","item":{"type":"Reasoning","summary_text":"**Frame geometry**\n- Check the edge pixels at 125% scaling."}}),
        ),
        (
            "event_msg",
            json!({"type":"item_completed","item":{"type":"CommandExecution","command":"cargo test corners","duration_ms":1320,"exit_code":1,"aggregated_output":"\x1b[1;31mcorner mismatch\x1b[0m at 125%\n\x1b[38;5;34mexpected 12\x1b[0m, \x1b[4;38;2;62;126;233mfound 10\x1b[0m"}}),
        ),
        (
            "event_msg",
            json!({"type":"item_completed","item":{"type":"CommandExecution","command":"git status --short","duration_ms":28,"exit_code":0,"aggregated_output":" M src/frame.rs"}}),
        ),
        (
            "event_msg",
            json!({"type":"item_completed","item":{"type":"CommandExecution","command":"git diff --stat","duration_ms":42,"exit_code":0}}),
        ),
        (
            "event_msg",
            json!({"type":"item_completed","item":{"type":"CommandExecution","command":"cargo fmt --check","duration_ms":138,"exit_code":0}}),
        ),
        (
            "event_msg",
            json!({"type":"item_completed","item":{"type":"CommandExecution","command":"cargo check","duration_ms":67342,"exit_code":0}}),
        ),
        (
            "event_msg",
            json!({"type":"item_completed","item":{"type":"CommandExecution","command":"cargo test frame","duration_ms":920,"exit_code":0,"aggregated_output":"all tests passed"}}),
        ),
        (
            "event_msg",
            json!({"type":"item_completed","item":{"type":"FileChange","changes":{"src/frame.rs":{"type":"update","unified_diff":"@@ -28,3 +28,3 @@\n fn frame() {\n-    round(10);\n+    round(12);\n }"}}}}),
        ),
        (
            "event_msg",
            json!({"type":"item_completed","item":{"type":"AgentMessage","content":summary}}),
        ),
        (
            "event_msg",
            json!({"type":"agent_message","message":summary}),
        ),
        (
            "event_msg",
            json!({"type":"task_complete","turn_id":"test","last_agent_message":summary}),
        ),
    ] {
        lines.push_str(
            &json!({"type":kind,"timestamp":"2026-12-20T12:00:00Z","payload":payload}).to_string(),
        );
        lines.push('\n')
    }
    fs::write(
        root.join("sessions")
            .join(format!("rollout-2026-12-20T12-00-00-{id}.jsonl")),
        lines,
    )
    .unwrap();
    let client = server.start_isolated(true);
    let catalog = client
        .call_rpc("agent.catalog", json!({"models":false}))
        .unwrap();
    for name in ["codex", "claude"] {
        let agent = catalog["agents"]
            .as_array()
            .unwrap()
            .iter()
            .find(|a| a["id"] == name)
            .unwrap();
        let executable = std::path::Path::new(agent["executable"].as_str().unwrap());
        assert_eq!(
            executable.canonicalize().unwrap(),
            root.join(format!("{name}.exe")).canonicalize().unwrap()
        );
    }
    let session:SessionSnapshot=serde_json::from_value(client.call_rpc("session.create",json!({"label":"Meridian","cwd":cwd,"cols":112,"rows":28,"command":[root.join("codex.exe"),"--fugue-test-history",id]})).unwrap()).unwrap();
    client
        .call_rpc(
            "window.rename",
            json!({"window_id":session.windows[0].window_id,"label":"Codex · Meridian"}),
        )
        .unwrap();
    let notes = if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-switch") {
        // Codex has an empty structured conversation until its first turn.
        // Use a screen-only agent for the terminal fallback. Keep the test
        // executable outside the directory the launch catalog searches.
        let bin = root.join("notes-bin");
        fs::create_dir_all(&bin).unwrap();
        fs::write(bin.join("isolated-switch"), "offline").unwrap();
        let helper = bin.join("gemini.exe");
        fs::copy(std::env::current_exe().unwrap(), &helper).unwrap();
        json!([helper, "--fugue-test-buffer"])
    } else {
        json!([root.join("codex.exe"), "--fugue-test-history", Uuid::new_v4().to_string()])
    };
    client.call_rpc("window.new", json!({
        "session_id":session.session_id, "cwd":cwd, "label":"Notes", "focus":false, "command":notes
    })).unwrap();
    for _ in 0..100 {
        let before: SessionSnapshot = serde_json::from_value(
            client
                .call_rpc("session.view", json!({"session_id":session.session_id}))
                .unwrap(),
        )
        .unwrap();
        if before.windows[0].blocks[0].title.contains(&id.to_string()) {
            return Scratch {
                server,
                client,
                before,
            };
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    panic!("test terminal did not start")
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
    let Scratch {
        mut server,
        client,
        before,
    } = cx
        .background_executor()
        .spawn(async { std::panic::catch_unwind(start) })
        .await
        .unwrap();
    let attached = SessionModel::from_server_snapshot(&before, client.clone()).unwrap();
    let tab_id = attached.tabs[0].id;
    let old = attached.tabs[0].focused_pane;
    let other = attached.tabs[1].focused_pane;
    let root = server.dir.path().to_path_buf();
    view.update_in(cx, |v, w, cx| {
        v.active_session = attached.id;
        v.sessions = vec![attached];
        v.local_server = Some(client.clone());
        v.prefs.follow_system = false;
        v.prefs.dark_mode = false;
        v.prefs.language = Language::English;
        v.focus_destination(w);
        deck::show(w, cx);
        cx.notify();
    })
    .unwrap();
    wait!(550);
    let handle = cx.update(|_, cx| deck::handle(cx).unwrap()).unwrap();
    let t = handle.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    tile_roundtrip::activate(t, cx).await;
    macro_rules! key {
        ($s:literal) => {{
            gpui::AnyWindowHandle::from(handle)
                .update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse($s).unwrap(), cx);
                })
                .unwrap();
            wait!(230);
        }};
    }
    macro_rules! input {
        ($s:expr) => {{
            handle
                .update(cx, |v, w, cx| v.replace_text_in_range(None, $s, w, cx))
                .unwrap();
            wait!(155);
        }};
    }
    macro_rules! shot {
        ($name:literal) => {{
            wait!(295);
            let hwnd = t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("agents-live-switch-", $name)) })
                .await;
        }};
    }
    macro_rules! state {
        () => {
            handle.update(cx, |v, _, _| v.snapshot()).unwrap()
        };
    }
    macro_rules! draft {
        () => {
            handle.update(cx, |v, _, _| v.draft_state()).unwrap()
        };
    }
    for _ in 0..90 {
        if state!().1.iter().any(|(_, s)| s.contains("four corners")) {
            break;
        }
        wait!(100);
    }
    assert_eq!(state!().0, Some(old));
    assert!(
        state!().1.iter().any(|(_, s)| s.contains("four corners")),
        "source {:?}",
        state!()
    );
    macro_rules! work {
        ($step:expr,$middle:expr) => {
            handle
                .update(cx, |v, _, _| v.work_point($step, $middle))
                .unwrap()
                .expect("missing step button")
        };
    }
    macro_rules! toggle {
        ($step:expr,$middle:expr,$open:expr) => {{
            let (before, x, y) = work!($step, $middle);
            assert_ne!(before, $open);
            t.click(x, y);
            wait!(325);
            assert_eq!(work!($step, $middle).0, $open, "step {} at {x} {y}", $step);
        }};
    }
    assert!(work!(8, false).0);
    shot!("work");
    toggle!(1, true, true);
    shot!("burst");
    toggle!(1, true, false);
    toggle!(2, false, true);
    shot!("command");
    macro_rules! locate {
        ($s:expr, $i:expr) => {
            handle
                .update(cx, |v, _, _| v.transcript_point($s, $i))
                .unwrap()
                .expect("visible transcript text")
        };
    }
    macro_rules! appearance {
        ($dark:expr) => {{
            view.update_in(cx, |v, _, cx| {
                v.prefs.dark_mode = $dark;
                v.prefs.language = if $dark {
                    Language::SimplifiedChinese
                } else {
                    Language::English
                };
                cx.notify();
            })
            .unwrap();
            for _ in 0..30 {
                if handle.update(cx, |v, _, _| v.sample_appearance()).unwrap() == ($dark, $dark) {
                    break;
                }
                wait!(75);
            }
            assert_eq!(
                handle.update(cx, |v, _, _| v.sample_appearance()).unwrap(),
                ($dark, $dark)
            );
            wait!(220);
        }};
    }

    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-folders") {
        // The second server is reachable only through the same WebSocket
        // transport used by a configured host. It has no existing terminal.
        let (mut studio, record, peer, _events, info) = cx
            .background_executor()
            .spawn(async {
                let mut studio = host_roundtrip::Sandbox::new();
                let base = studio.dir.path();
                fs::write(base.join("isolated-switch"), "offline").unwrap();
                fs::copy(std::env::current_exe().unwrap(), base.join("claude.exe")).unwrap();
                for name in ["Projects/Alpha", "Projects/Beta", "Projects/Beta/nested"] {
                    fs::create_dir_all(base.join(name)).unwrap();
                }
                fs::write(base.join("Projects/Report.txt"), "not a folder").unwrap();
                let _daemon = studio.start_isolated(true);
                let record = studio.sidebar_record();
                let (peer, events) = FugueClient::connect_remote(&record).unwrap();
                let info = peer.fetch_info().unwrap();
                assert!(peer.supports_host_folders());
                (studio, record, peer, events, info)
            })
            .await;
        let target_id = record.id;
        view.update_in(cx, |v, _, cx| {
            v.remote_hosts.push(RemoteHostRuntime {
                record,
                status: RemoteHostStatus::Connected(info),
                client: Some(peer.clone()),
            });
            forward_events(
                peer.host_id,
                peer.subscribe_events(),
                v.async_tx.clone(),
                Arc::downgrade(&peer),
            );
            cx.notify();
        })
        .unwrap();
        key!("ctrl-t");
        wait!(470);
        let prompt = "Check the Studio folder";
        input!(prompt);
        macro_rules! heading {
            () => {
                handle.update(cx, |v, _, cx| v.header_sample(cx)).unwrap()
            };
        }
        macro_rules! double_title {
            () => {{
                let (x, y, _, _, _) = heading!();
                t.expect_hit(x, y, false, cx).await;
                t.click(x, y);
                wait!(65);
                t.click(x, y);
                wait!(220);
                assert!(heading!().4, "Title did not enter editing at {x}, {y}");
            }};
        }
        double_title!();
        shot!("header-edit");
        input!("  Studio notes  ");
        key!("enter");
        assert_eq!(heading!().2, "Studio notes");
        assert_eq!(draft!().unwrap().0, prompt);
        shot!("header-pending");
        let note = root.join("Meridian").join("Local notes.md");
        fs::write(&note, "Local fixture").unwrap();
        handle
            .update(cx, |v, _, cx| v.sample_attachment(note, cx))
            .unwrap();
        wait!(290);
        macro_rules! chip_count {
            () => {
                handle.update(cx, |v, _, _| v.chip_info().0).unwrap()
            };
        }
        macro_rules! ticket {
            () => {
                handle.update(cx, |v, _, _| v.folder_ticket()).unwrap()
            };
        }
        macro_rules! delay {
            () => {
                handle.update(cx, |v, _, _| v.delay_folder_reply()).unwrap()
            };
        }
        assert_eq!(chip_count!(), 1);
        shot!("local-attachment");
        macro_rules! folder_state {
            () => {
                handle.update(cx, |v, _, cx| v.path_state(cx)).unwrap()
            };
        }
        macro_rules! path_menu {
            () => {{
                let (x, y, _, _) = handle
                    .update(cx, |v, _, _| v.sample_folders(true))
                    .unwrap()
                    .unwrap();
                t.click(x, y);
                wait!(240);
                key!("up");
                key!("enter");
                assert!(folder_state!().1.is_some(), "{:?}", folder_state!());
            }};
        }
        macro_rules! set_path {
            ($value:literal) => {{
                key!("ctrl-a");
                input!($value);
                wait!(310);
                assert_eq!(folder_state!().1.as_deref(), Some($value));
            }};
        }
        let (x, y) = handle
            .update(cx, |v, _, _| v.sample_host_button())
            .unwrap()
            .unwrap();
        t.click(x, y);
        wait!(300);
        shot!("hosts");
        key!("down");
        key!("enter");
        for _ in 0..60 {
            if folder_state!().0 == Some(target_id) && folder_state!().4 {
                break;
            }
            wait!(110);
        }
        eprintln!("Studio selected: {:?}", folder_state!());
        assert_eq!(folder_state!().0, Some(target_id));
        assert!(folder_state!().4);
        assert_eq!(draft!().unwrap().0, prompt);
        assert_eq!(chip_count!(), 1);
        key!("ctrl-l");
        key!("enter");
        assert_eq!(ticket!(), None);
        assert!(!draft!().unwrap().2);
        assert_eq!(draft!().unwrap().0, prompt);
        assert!(!studio.dir.path().join("received.jsonl").exists());
        shot!("blocked-attachment");
        let (x, y) = handle
            .update(cx, |v, _, _| v.chip_location(0, true))
            .unwrap();
        t.click(x, y);
        wait!(2350);
        assert_eq!(chip_count!(), 0);
        shot!("studio");
        key!("ctrl-l");
        let first = delay!();
        key!("enter");
        let initial = ticket!().expect("folder validation must precede launch");
        key!("enter");
        assert_eq!(ticket!(), Some(initial));
        let pending = state!().0.unwrap();
        assert!(!draft!().unwrap().2 && state!().1.is_empty());
        shot!("checking");
        handle
            .update(cx, |v, _, cx| v.reader_switch(old, cx))
            .unwrap();
        wait!(190);
        assert!(ticket!().is_none());
        handle
            .update(cx, |v, _, cx| v.reader_switch(pending, cx))
            .unwrap();
        wait!(190);
        key!("ctrl-l");
        let second = delay!();
        key!("enter");
        let newer = ticket!().unwrap();
        assert_ne!(initial, newer);
        first.send(()).unwrap();
        wait!(350);
        assert_eq!(ticket!(), Some(newer));
        assert_eq!(draft!().unwrap().0, prompt);
        key!("escape");
        assert!(ticket!().is_none());
        second.send(()).unwrap();
        wait!(200);
        key!("ctrl-l");
        let third = delay!();
        key!("enter");
        assert!(ticket!().is_some());
        input!(" after edits");
        third.send(()).unwrap();
        wait!(290);
        assert_eq!(ticket!(), None);
        assert_eq!(draft!().unwrap().0, format!("{prompt} after edits"));
        assert!(!draft!().unwrap().2 && state!().1.is_empty());
        shot!("edited-before-reply");
        key!("ctrl-a");
        input!(prompt);
        assert!(!studio.dir.path().join("received.jsonl").exists());
        eprintln!("Guard passed: local attachment stays local, held checks, double Enter, return to draft, stale reply, Escape and newer edits");
        path_menu!();
        set_path!("~/Projects/");
        assert_eq!(folder_state!().2, ["~/Projects/Alpha/", "~/Projects/Beta/"]);
        shot!("folders");
        key!("down");
        key!("down");
        shot!("highlight");
        key!("tab");
        wait!(330);
        assert_eq!(folder_state!().1.as_deref(), Some("~/Projects/Beta/"));
        assert_eq!(folder_state!().2, ["~/Projects/Beta/nested/"]);
        shot!("nested");
        // A click, like Tab, fills the field without confirming the sheet.
        t.click(570., 445.);
        wait!(345);
        assert_eq!(
            folder_state!().1.as_deref(),
            Some("~/Projects/Beta/nested/")
        );
        shot!("clicked");
        key!("escape");
        assert!(folder_state!().1.is_none());
        assert_eq!(draft!().unwrap().0, prompt);
        path_menu!();
        set_path!("~/Projects/Report.txt");
        key!("enter");
        key!("enter");
        wait!(480);
        assert_eq!(folder_state!().3, "File", "{:?}", folder_state!());
        shot!("not-folder");
        key!("enter");
        set_path!("~/Meridian");
        key!("enter");
        wait!(395);
        assert_eq!(folder_state!().3, "Missing", "{:?}", folder_state!());
        assert!(!studio.dir.path().join("Meridian").exists());
        assert!(!studio.dir.path().join("received.jsonl").exists());
        shot!("missing");
        sheet_caption(t, cx).await;
        assert_eq!(folder_state!().3, "Missing");
        handle.update(cx, |v, w, cx| {
            assert!(v.selected_text_range(false, w, cx).is_none());
            v.replace_and_mark_text_in_range(None, "ni", Some(2..2), w, cx);
            assert!(v.marked_text_range(w, cx).is_none());
            v.replace_text_in_range(None, "你", w, cx);
        }).unwrap();
        key!("escape");
        assert_eq!(draft!().unwrap().0, prompt);
        appearance!(true);
        path_menu!();
        set_path!("~/Projects/");
        key!("down");
        key!("down");
        shot!("folders-dark");
        key!("enter");
        assert_eq!(
            handle
                .update(cx, |v, _, _| v.sample_folders(true))
                .unwrap()
                .unwrap()
                .2,
            "~/Projects/Beta/"
        );
        path_menu!();
        set_path!("~/Meridian");
        key!("enter");
        key!("enter");
        wait!(420);
        assert_eq!(folder_state!().3, "Missing");
        shot!("missing-dark");
        key!("enter");
        for _ in 0..120 {
            if state!()
                .1
                .iter()
                .any(|(_, s)| s.contains("replacement terminal is ready"))
            {
                break;
            }
            wait!(100);
        }
        let path = studio.dir.path().join("Meridian");
        assert!(path.is_dir());
        let records = fs::read_to_string(studio.dir.path().join("received.jsonl")).unwrap();
        assert_eq!(records.lines().count(), 1);
        let item: Value = serde_json::from_str(records.trim()).unwrap();
        assert_eq!(item["prompt"], prompt);
        assert_eq!(std::path::Path::new(item["cwd"].as_str().unwrap()), path);
        assert!(!root.join("received.jsonl").exists());
        eprintln!("Studio launch: {:?}", state!().1);
        assert!(state!()
            .1
            .iter()
            .any(|(_, s)| s.contains("replacement terminal is ready")));
        assert_eq!(folder_state!().0, Some(target_id));
        shot!("remote-started");
        assert_eq!(heading!().2, "Studio notes");
        assert!(heading!().3.starts_with("Studio:"), "{:?}", heading!());
        double_title!();
        input!("Cancelled");
        key!("escape");
        assert_eq!(heading!().2, "Studio notes");
        wait!(480);
        double_title!();
        handle
            .update(cx, |v, w, cx| {
                v.replace_and_mark_text_in_range(None, "测试", Some(2..2), w, cx)
            })
            .unwrap();
        shot!("header-ime");
        let renamed = "远程工作区 · Meridian";
        input!(renamed);
        key!("enter");
        wait!(500);
        assert_eq!(heading!().2, renamed);
        let remote = peer.clone();
        let saved = cx
            .background_executor()
            .spawn(async move { remote.fetch_state().unwrap() })
            .await;
        assert_eq!(saved.sessions[0].windows[0].label, renamed);
        shot!("header-renamed");
        key!("ctrl-b");
        wait!(500);
        shot!("header-compact");
        key!("ctrl-b");
        wait!(340);
        macro_rules! dimensions {
            () => {
                handle.update(cx, |v, _, _| v.split_sample()).unwrap()
            };
        }
        let full_width = handle
            .update(cx, |_, w, _| f32::from(w.viewport_size().width))
            .unwrap();
        let [left, right, bottom] = dimensions!().0;
        let center = full_width - right - 3.5;
        let y = 254.;
        macro_rules! press {
            ($x:expr,$y:expr) => {{
                t.send(WM_MOUSEMOVE, $x, $y, false);
                wait!(120);
                t.send(WM_LBUTTONDOWN, $x, $y, true);
                wait!(90);
                assert!(dimensions!().2, "divider missed at ({}, {})", $x, $y);
            }};
        }
        macro_rules! release {
            ($x:expr,$y:expr,$expect:expr) => {{
                t.send(WM_LBUTTONUP, $x, $y, false);
                wait!(250);
                let (values, _, dragging) = dimensions!();
                assert!(!dragging);
                let file = FuguePreferences::config_path().with_file_name("agents-layout.json");
                let stored: [f32; 3] = serde_json::from_slice(&fs::read(file).unwrap()).unwrap();
                assert_eq!(values, stored);
                for (value, expected) in values.into_iter().zip($expect) {
                    assert!(
                        (value - expected).abs() < 1.1,
                        "{values:?} vs {:?}",
                        $expect
                    );
                }
            }};
        }
        shot!("split-rest");
        t.send(WM_MOUSEMOVE, left - 6., y, false);
        shot!("split-hover");
        press!(left - 6., y);
        t.send(WM_MOUSEMOVE, left + 22., y, true);
        shot!("split-left");
        release!(left + 34., y, [left + 40., right, bottom]);
        press!(center, y);
        t.send(WM_MOUSEMOVE, center - 30., y, true);
        shot!("split-right");
        release!(center - 48., y, [left + 40., right + 48., bottom]);
        t.click(full_width - right - 48. - 7. - 18., 25.);
        wait!(440);
        assert!(!handle.update(cx, |v, _, _| v.inspector_state().0).unwrap());
        shot!("split-hidden");
        key!("ctrl-d");
        wait!(270);
        assert!(handle.update(cx, |v, _, _| v.inspector_state().0).unwrap());
        key!("ctrl-j");
        wait!(330);
        let line = dimensions!().1;
        let x = 560.;
        press!(x, line);
        t.send(WM_MOUSEMOVE, x, line - 36., true);
        shot!("split-bottom");
        release!(x, line - 48., [left + 40., right + 48., bottom + 48.]);
        t.send(WM_MOUSEMOVE, 799., 137., false);
        shot!("split-committed");
        key!("ctrl-j");
        wait!(240);
        assert_eq!(
            handle.update(cx, |v, _, _| v.terminal_state().1).unwrap(),
            0.
        );
        eprintln!("Splitters passed: hover, all three axes, final release, persisted dimensions, inspector and drawer toggles");
        key!("ctrl-k");
        input!("打开底部终端抽屉");
        shot!("header-command");
        key!("enter");
        wait!(320);
        assert!(handle.update(cx, |v, _, _| v.terminal_state().0).unwrap());
        let (sizes, divider, _) = dimensions!();
        t.click(full_width - sizes[1] - 59., divider + 20.);
        wait!(320);
        assert!(state!().3);
        key!("escape");
        assert!(!state!().3);
        // The WebSocket host serves an absolute image path and a multi-part
        // file. Downloads stay under the isolated fixture, including collisions.
        let picture = path.join("remote.png");
        image::RgbaImage::from_pixel(28, 18, image::Rgba([34, 128, 182, 255])).save(&picture).unwrap();
        handle.update(cx, |v, _, cx| v.review_preview(picture.to_str().unwrap(), None, cx)).unwrap();
        for _ in 0..60 {
            wait!(85);
            if handle.update(cx, |v, _, _| v.file_state().0).unwrap() == "picture" { break; }
        }
        assert_eq!(handle.update(cx, |v, _, _| v.file_state().0).unwrap(), "picture");
        shot!("remote-picture");
        t.click(full_width - 76., 63.);
        wait!(230);
        let cached = handle.update(cx, |v, _, _| v.take_preview_copy()).unwrap().expect("missing remote image Open action");
        let cached = std::path::PathBuf::from(cached.text().unwrap());
        assert_ne!(cached, picture);
        assert_eq!(cached.file_name().unwrap(), "remote.png");
        assert_eq!(fs::read(&cached).unwrap(), fs::read(&picture).unwrap());
        let payload: Vec<u8> = (0..750_013).map(|i| (i % 241) as u8).collect();
        fs::write(path.join("report.bin"), &payload).unwrap();
        let downloads = std::path::PathBuf::from(std::env::var_os("FUGUE_GPUI_DEV_DIR").unwrap()).join("Downloads");
        fs::create_dir_all(&downloads).unwrap();
        fs::write(downloads.join("report.bin"), b"old").unwrap();
        handle.update(cx, |v, _, cx| v.fixture_remote_file("report.bin", cx)).unwrap();
        wait!(175);
        key!("home");
        key!("down");
        shot!("remote-download");
        key!("enter");
        let saved = downloads.join("report 2.bin");
        for _ in 0..80 {
            if saved.exists() { break; }
            wait!(90);
        }
        assert_eq!(fs::read(downloads.join("report.bin")).unwrap(), b"old");
        assert!(fs::read(&saved).is_ok_and(|data| data == payload), "bad download at {saved:?}");
        assert_eq!(downloads.read_dir().unwrap().count(), 2);
        shot!("remote-saved");
        eprintln!("WebSocket image preview and multi-part download preserved the existing file");

        // This page only works with real resource requests. No inline copy
        // of the script, stylesheet or image is included in the HTML.
        let docs = path.join("review");
        fs::create_dir_all(docs.join("assets")).unwrap();
        fs::write(docs.join("index 1.html"), r#"<!doctype html><meta charset="utf-8">
            <link rel="stylesheet" href="assets/page.css?v=1"><title>loading</title>
            <img src="assets/test%20picture.png"><script src="assets/title.js"></script>"#).unwrap();
        fs::write(docs.join("assets/page.css"), "body{background:rgb(22,74,109);margin:0}img{width:160px;height:100px}").unwrap();
        fs::copy(&picture, docs.join("assets/test picture.png")).unwrap();
        let js = docs.join("assets/title.js");
        fs::write(&js, "document.title='Remote preview A'").unwrap();
        handle.update(cx, |v, _, cx| v.review_preview("review/index 1.html", None, cx)).unwrap();
        macro_rules! capture_remote {
            ($name:expr) => {{
                let png = FuguePreferences::config_path()
                    .with_file_name(format!("agents-live-switch-{}-content.png", $name));
                handle.update(cx, |v, _, _| v.capture_browser(t.hwnd, png.clone())).unwrap();
                for _ in 0..70 {
                    if image::image_dimensions(&png).is_ok() { break; }
                    wait!(90);
                }
                assert!(image::image_dimensions(&png).is_ok());
            }};
        }
        for (label, title) in [("remote-page", "Remote preview A"), ("remote-reload","Remote preview B")] {
            if label == "remote-reload" {
                fs::write(&js, "document.title='Remote preview B'").unwrap();
                fs::write(docs.join("assets/page.css"), "body{background:rgb(86,47,115);margin:0}img{width:160px;height:100px}").unwrap();
                key!("ctrl-r");
            }
            let mut last = None;
            for _ in 0..190 {
                wait!(95);
                last = handle.update(cx, |v, _, _| v.web_state()).unwrap();
                if last.as_ref().is_some_and(|s| s.1 == title && !s.4 && s.5.0) { break; }
            }
            let state = last.unwrap_or_else(|| panic!("Remote page missing: {label}"));
            assert!(state.1 == title && !state.4 && state.5.0, "{state:?}");
            assert!(state.0.starts_with("fugue-remote://studio/") && state.0.ends_with("/review/index%201.html"), "{state:?}");
            wait!(250);
            if label == "remote-page" { shot!("remote-page"); } else { shot!("remote-reload"); }
            capture_remote!(label);
        }
        eprintln!("WebSocket HTML with CSS, script, relative PNG and live reload passed");
        assert!(!cached.exists(), "image should be released when leaving its preview");
        fs::write(docs.join("vector.svg"), r##"<svg xmlns="http://www.w3.org/2000/svg" width="100%" height="100%">
            <rect width="100%" height="100%" fill="#b4448e"/>
            <rect width="50%" height="100%" fill="#2869c8"/></svg>"##).unwrap();
        fs::write(docs.join("sample.pdf"), preview_pdf()).unwrap();
        for (name, label) in [("vector.svg","remote-svg"), ("sample.pdf","remote-pdf")] {
            let src = format!("review/{name}");
            handle.update(cx, |v, _, cx| v.review_preview(&src, None, cx)).unwrap();
            for _ in 0..180 {
                wait!(100);
                if handle.update(cx, |v, _, _| v.web_state()).unwrap()
                    .is_some_and(|s| s.0.ends_with(name) && !s.4 && s.5.0) {break;}
            }
            let view = handle.update(cx, |v, _, _| v.web_state()).unwrap().unwrap();
            assert!(view.0.ends_with(name) && !view.4 && view.5.0, "{view:?}");
            if name.ends_with(".pdf") {
                wait!(2000);
                shot!("remote-pdf");
            } else {
                wait!(300);
                shot!("remote-svg");
            }
            capture_remote!(label);
        }
        fs::write(docs.join("snapshot.bin"), b"unknown extension").unwrap();
        fs::write(docs.join("binary.txt"), b"not\0text").unwrap();
        for (name, expected) in [("snapshot.bin", "unsupported"), ("binary.txt", "binary"), ("missing.txt", "unavailable")] {
            let src = format!("review/{name}");
            handle.update(cx, |v, _, cx| v.review_preview(&src, None, cx)).unwrap();
            for _ in 0..80 {
                wait!(90);
                if !handle.update(cx, |v, _, _| v.link_sample().3).unwrap() {break;}
            }
            assert!(handle.update(cx, |v, _, _| v.web_state()).unwrap().is_none());
            assert_eq!(handle.update(cx, |v, _, _| v.file_state().0).unwrap(), expected);
            let mid = full_width - dimensions!().0[1] / 2.;
            match expected {
                "unsupported" => {
                    shot!("remote-unsupported");
                    t.send(WM_MOUSEMOVE, mid, 517., false);
                    wait!(160);
                    shot!("remote-button");
                    t.send(WM_LBUTTONDOWN, mid, 517., true);
                    shot!("remote-pressed");
                    assert!(!downloads.join(name).exists(), "press should not start the transfer");
                    t.send(WM_LBUTTONUP, mid, 517., false);
                    for _ in 0..50 {
                        wait!(80);
                        if downloads.join(name).exists() {break;}
                    }
                    assert_eq!(fs::read(downloads.join(name)).unwrap(),b"unknown extension");
                }
                "binary" => shot!("remote-binary"),
                _ => shot!("remote-missing"),
            }
        }
        handle.update(cx, |v, _, cx| v.fixture_remote_file("review/missing.txt", cx)).unwrap();
        wait!(175);
        key!("home");
        key!("down");
        key!("enter");
        wait!(480);
        shot!("remote-failed");
        assert!(!downloads.join("missing.txt").exists());
        assert_eq!(downloads.read_dir().unwrap().count(), 3);
        eprintln!("Remote image open and cleanup, SVG/PDF, download press and release, binary and missing file states passed");
        let expected = state!().0.unwrap();
        // Focus in Terminal is in the sidebar menu. This remote session
        // has only one tab and no Web Shell link.
        let groups = handle.update(cx, |v, _, _| v.sidebar_probe().0).unwrap();
        t.right_click(102., *groups.last().unwrap().1.last().unwrap());
        wait!(180);
        let menu = handle.update(cx, |v, _, _| v.sidebar_actions().0).unwrap();
        assert!(menu.iter().any(|name| name == "在 Terminal 中聚焦"), "{menu:?}");
        key!("home");
        key!("down"); // mute
        key!("down"); // move to
        key!("down"); // focus in Terminal
        key!("enter");
        view.update_in(cx, |v, _, _| {
            let session = v.active_session().unwrap();
            assert_eq!(session.remote_host_id, Some(target_id));
            assert_eq!(session.focused_pane().unwrap().id, expected);
        })
        .unwrap();
        eprintln!("Header passed: double-click, pending name, remote launch, cancel, IME, server label, sidebar, preview and reveal");
        eprintln!("Folders passed: sessionless WebSocket host, scoped suggestions, navigation, Tab, Escape, regular file, missing path, edit, create and one remote prompt");
        studio.stop();
        server.stop();
        return;
    }
    macro_rules! context_checks {
        () => {{
            macro_rules! panel {
                () => {
                    handle.update(cx, |v, _, _| v.inspector_state()).unwrap()
                };
            }
            if panel!().0 {
                key!("ctrl-d");
            }
            assert!(!panel!().0);
            macro_rules! location {
                ($branch:expr) => {
                    handle
                        .update(cx, |v, _, _| v.context_sample($branch))
                        .unwrap()
                };
            }
            macro_rules! repository {
                ($clean:literal,$a:literal,$d:literal) => {{
                    let cwd = root.join("Meridian");
                    cx.background_executor()
                        .spawn(async move { prepare_worktree(&cwd, $clean) })
                        .await;
                    for _ in 0..125 {
                        if location!(true)
                            .is_some_and(|(_, _, b, a, d)| b == "feature/meridian" && (a, d) == ($a, $d))
                        {
                            break;
                        }
                        wait!(100);
                    }
                    let (x, y, b, a, d) = location!(true).expect("branch rendered");
                    assert_eq!((b.as_str(), a, d), ("feature/meridian", $a, $d));
                    (x, y)
                }};
            }
            let (bx, by) = repository!(false, 2, 1);
            shot!("context");
            let (x, y, path, _, _) = location!(false).unwrap();
            assert_eq!(std::path::Path::new(&path), root.join("Meridian"));
            t.click(x, y);
            wait!(240);
            let copy = handle
                .update(cx, |v, _, _| v.take_preview_copy())
                .unwrap()
                .unwrap();
            assert_eq!(copy.text().as_deref(), Some(path.as_str()));
            shot!("context-copy");
            wait!(2440);
            t.click(bx, by);
            wait!(480);
            let i = panel!();
            assert!(i.0 && i.2 == 0 && i.1 == 1, "{i:?}");
            shot!("context-changes");
            appearance!(true);
            shot!("context-dark");
            repository!(true, 0, 0);
            shot!("context-clean");
            eprintln!("Context passed: full working folder copied, hidden inspector, staged diff, branch jump and clean worktree");
        }};
    }
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-pictures") {
        use image::ImageEncoder;
        let cwd = root.join("Meridian");
        fs::write(cwd.join("diagram.svg"),r##"<svg xmlns="http://www.w3.org/2000/svg" width="960" height="1080">
            <rect width="960" height="1080" fill="#e5effd"/>
            <rect x="18" y="18" width="924" height="1044" fill="#204a68" rx="18"/>
            <g fill="#f7faff" font-family="sans-serif" font-size="54">
            <text x="60" y="110">Meridian</text>
            <text x="60" y="185" font-size="32">工作区预览</text>
            <text x="60" y="1010">03</text>
            </g>
            <path fill="none" stroke="#85e4bc" stroke-width="18" d="M60 720 L235 420 500 525 690 306 900 378"/>
            <circle cx="690" cy="306" r="34" fill="#ffbf50"/>
            </svg>"##).unwrap();
        let mut encoder = image::codecs::jpeg::JpegEncoder::new_with_quality(
            fs::File::create(cwd.join("portrait.jpg")).unwrap(),
            96,
        );
        encoder
            .set_exif_metadata(
                b"II\x2a\0\x08\0\0\0\x01\0\x12\x01\x03\0\x01\0\0\0\x06\0\0\0\0\0\0\0".to_vec(),
            )
            .unwrap();
        let portrait = image::RgbImage::from_fn(288, 144, |x, _| {
            if x < 144 {
                image::Rgb([32, 94, 152])
            } else {
                image::Rgb([223, 146, 63])
            }
        });
        encoder.encode_image(&portrait).unwrap();
        drop(encoder);
        fs::write(cwd.join("broken.png"), b"not an image").unwrap();
        fs::copy(
            std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("../../shared/resources/SettingsArt/InterfaceChoice-dark.heic"),
            cwd.join("Appearance.heic"),
        )
        .unwrap();
        macro_rules! open {
            ($path:literal,$mode:literal) => {{
                handle
                    .update(cx, |v, _, cx| v.review_preview($path, None, cx))
                    .unwrap();
                for _ in 0..90 {
                    wait!(90);
                    if handle
                        .update(cx, |v, _, _| v.review_offset().is_some())
                        .unwrap()
                    {
                        break;
                    }
                }
                let (mode, actual, _) = handle.update(cx, |v, _, _| v.file_state()).unwrap();
                assert_eq!((mode, actual), ($mode, false), "{}", $path);
            }};
        }
        macro_rules! scroll {
            () => {
                handle.update(cx, |v, _, _| v.image_scroll()).unwrap()
            };
        }
        macro_rules! copy {
            () => {{
                t.click(1304., 63.);
                wait!(210);
                let item = handle
                    .update(cx, |v, _, _| v.take_preview_copy())
                    .unwrap()
                    .expect("image item");
                let [gpui::ClipboardEntry::Image(data)] = item.entries() else {
                    panic!("Expected one image")
                };
                image::load_from_memory_with_format(data.bytes(), image::ImageFormat::Png)
                    .unwrap()
                    .into_rgba8()
            }};
        }
        open!("diagram.svg", "picture");
        shot!("picture-fit");
        t.click(1277., 63.);
        shot!("picture-actual");
        assert_eq!(scroll!(), (0., 0.));
        t.send(WM_MOUSEMOVE, 1120., 334., false);
        strip_scroll::wheel(t, 1120., 334., -240);
        wait!(230);
        strip_scroll::send_wheel(
            t,
            1120.,
            334.,
            240,
            windows_sys::Win32::UI::WindowsAndMessaging::WM_MOUSEHWHEEL,
        );
        shot!("picture-scrolled");
        let moved = scroll!();
        assert!(moved.0 > 0. && moved.1 > 0., "{moved:?}");
        assert_eq!(copy!().dimensions(), (960, 1080));
        shot!("picture-copy");
        t.click(1277., 63.);
        wait!(220);
        assert_eq!(scroll!(), (0., 0.));
        t.click(1277., 63.);
        wait!(220);
        assert_eq!(scroll!(), (0., 0.));
        open!("portrait.jpg", "picture");
        shot!("picture-portrait");
        let jpeg = copy!();
        assert_eq!(jpeg.dimensions(), (144, 288));
        assert!(jpeg.get_pixel(5, 5)[2] > 140 && jpeg.get_pixel(5, 280)[0] > 210);
        open!("broken.png", "bad");
        shot!("picture-error");
        t.click(1304., 63.);
        wait!(175);
        assert!(handle
            .update(cx, |v, _, _| v.take_preview_copy())
            .unwrap()
            .is_none());
        appearance!(true);
        shot!("picture-night-error");
        open!("Appearance.heic", "picture");
        shot!("picture-heic");
        assert_eq!(copy!().dimensions(), (492, 192));
        shot!("picture-night-copy");
        eprintln!("Pictures passed: SVG text, fit, scroll {moved:?}, reset, EXIF orientation, damaged PNG, system HEIF decoder, PNG clipboard");
        server.stop();
        return;
    }
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-links") {
        macro_rules! sample {
            () => {
                handle.update(cx, |v, _, _| v.link_sample()).unwrap()
            };
        }
        macro_rules! check {
            ($path:literal,$line:expr,$n:literal) => {{
                let expected = (String::from($path), $line, $n, false);
                for _ in 0..35 {
                    wait!(90);
                    if sample!() == expected {
                        break;
                    }
                }
                assert_eq!(sample!(), expected);
            }};
        }
        macro_rules! follow {
            ($label:expr,$index:expr) => {{
                let (x, y) = locate!($label, $index);
                t.click(x, y);
            }};
        }
        for _ in 0..30 {
            if handle.update(cx, |v, _, _| v.inspector_state().1).unwrap() >= 2 {
                break;
            }
            wait!(90);
        }
        shot!("paths-links");
        follow!("store.activeTranscript", 5);
        wait!(220);
        assert!(sample!().0.is_empty());
        let (x, y) = locate!("route.rs:3:7", 4);
        t.right_click(x, y);
        shot!("paths-menu");
        key!("end");
        shot!("paths-reveal");
        key!("enter");
        let found = handle.update(cx, |v, _, _| v.take_preview_copy()).unwrap().unwrap();
        assert_eq!(std::path::Path::new(&found.text().unwrap()),
            root.join("Meridian/src/ui/route.rs").canonicalize().unwrap());
        // Keyboard type selection while Control-dragging takes over from the
        // pointer. Releasing over Reveal must leave Copy Path selected.
        let before = handle.update(cx, |v, _, _| v.outgoing_prompt()).unwrap();
        t.control_down(x, y);
        wait!(175);
        t.send(WM_MOUSEMOVE, x + 128., y + 67., true);
        wait!(95);
        input!("Copy");
        t.left_up(x + 128., y + 67.);
        shot!("paths-type");
        assert!(handle.update(cx, |v, _, _| v.selection_menu_open()).unwrap());
        assert_eq!(handle.update(cx, |v, _, _| v.outgoing_prompt()).unwrap(), before);
        key!("enter");
        assert_eq!(
            handle
                .update(cx, |v, _, _| v.take_preview_copy())
                .unwrap()
                .unwrap()
                .text()
                .as_deref(),
            Some("route.rs:3:7")
        );
        t.control_down(x, y);
        wait!(170);
        t.send(WM_MOUSEMOVE, x + 128., y + 42., true);
        shot!("paths-drag");
        t.left_up(x + 128., y + 42.);
        wait!(190);
        let copy = handle.update(cx, |v, _, _| v.take_preview_copy()).unwrap().unwrap();
        assert_eq!(copy.text().as_deref(), Some("route.rs:3:7"));
        follow!("route.rs:3:7", 4);
        check!("src/ui/route.rs", Some(3), 5);
        key!("ctrl-r");
        check!("src/ui/route.rs", Some(3), 5);
        shot!("paths-found");
        t.click(1277., 63.);
        shot!("paths-cited");
        assert!(handle
            .update(cx, |v, _, _| v.outgoing_prompt())
            .unwrap()
            .unwrap()
            .contains("@src/ui/route.rs"));
        let close = handle
            .update(cx, |v, _, _| v.chip_location(0, true))
            .unwrap();
        t.click(close.0, close.1);
        wait!(260);
        follow!("route.rs:3:7", "route.rs:3:7   ".len() + 2);
        check!("Makefile", None, 3);
        shot!("paths-make");
        follow!("route.rs:3:7", "route.rs:3:7   Makefile   ".len() + 2);
        check!("src/ui/route.rs", Some(2), 5);
        shot!("paths-win");
        follow!("File URL", 2);
        check!("docs/说明 file.rs", Some(2), 3);
        shot!("paths-url");
        appearance!(true);
        follow!("File URL", "File URL   ".len() + 2);
        check!("src/ui/route.rs", Some(3), 5);
        shot!("paths-drive");
        follow!("File URL", "File URL   Drive path   ".len() + 2);
        check!("docs/guide.md", None, 4);
        shot!("paths-guide");
        let (x, y) = handle
            .update(cx, |v, _, _| v.document_link_position("Sibling file"))
            .unwrap()
            .unwrap();
        t.click(x, y);
        check!("docs/sibling.rs", Some(2), 3);
        shot!("paths-sibling");
        eprintln!("Paths passed: identifiers, copy, changed match, line/column, reload, cite, Makefile, backslashes, encoded file URL, drive path, relative Markdown");
        server.stop();
        return;
    }
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-web") {
        let site = deck_roundtrip::LocalSite::start();
        macro_rules! status {
            () => {
                handle.update(cx, |v, _, _| v.web_state()).unwrap().unwrap()
            };
        }
        macro_rules! panel {
            () => {
                handle.update(cx, |v, _, _| v.inspector_state()).unwrap()
            };
        }
        macro_rules! feedback {
            () => {
                handle.update(cx, |v, _, _| v.web_feedback()).unwrap()
            };
        }
        macro_rules! ready {
            ($name:literal) => {{
                for _ in 0..185 {
                    if status!().1 == $name && !status!().4 && status!().5 .0 {
                        break;
                    }
                    wait!(90);
                }
                wait!(230);
                let state = status!();
                assert!(
                    state.1 == $name && !state.4 && state.5 .0,
                    "{state:?} {:?}",
                    feedback!()
                );
                assert_eq!(feedback!(), (0., None));
            }};
        }
        macro_rules! go {
            ($path:literal) => {{
                key!("ctrl-l");
                input!(&format!("{}/{}", site.origin, $path));
                key!("enter");
            }};
        }
        macro_rules! grab {
            ($name:literal) => {{
                shot!($name);
                let path = FuguePreferences::config_path().with_file_name(concat!(
                    "agents-live-switch-",
                    $name,
                    "-page.png"
                ));
                handle
                    .update(cx, |v, _, _| v.capture_browser(t.hwnd, path.clone()))
                    .unwrap();
                for _ in 0..55 {
                    if path.is_file() {
                        break;
                    }
                    wait!(90);
                }
                let img = image::open(&path).unwrap();
                assert_eq!(
                    (img.width(), img.height()),
                    (status!().5 .1 as u32, status!().5 .2 as u32)
                );
            }};
        }
        handle
            .update(cx, |v, _, cx| {
                v.inspect_site(&format!("{}/one", site.origin), cx)
            })
            .unwrap();
        ready!("Meridian One");
        let height = status!().5 .2;
        grab!("site-start");
        go!("slow");
        for _ in 0..36 {
            if feedback!().0 >= 0.12 {
                break;
            }
            wait!(70);
        }
        shot!("site-loading");
        assert!(
            status!().1.is_empty() && status!().0.ends_with("/slow") && feedback!().0 > 0.,
            "{:?}",
            status!()
        );
        t.click(1304., 63.);
        wait!(470);
        shot!("site-stop");
        assert_eq!(feedback!(), (0., None));
        go!("slow");
        assert!(status!().4);
        go!("two");
        ready!("Meridian Two");
        assert!(status!().2);
        grab!("site-replaced");
        t.click(1250., 63.);
        ready!("Meridian One");
        assert!(status!().3);
        t.click(1277., 63.);
        ready!("Meridian Two");
        key!("ctrl-l");
        input!("草稿 仅本地");
        key!("ctrl-r");
        ready!("Meridian Two");
        assert_eq!(panel!().4, "草稿 仅本地");
        grab!("site-draft");
        key!("escape");
        assert_eq!(panel!().4, format!("{}/two", site.origin));
        go!("retry");
        for _ in 0..110 {
            if feedback!().1.is_some() {
                break;
            }
            wait!(85);
        }
        shot!("site-failed");
        assert!(feedback!().1.is_some(), "{:?}", status!());
        let failure = feedback!().1.unwrap();
        assert!(failure.starts_with("Could not load page:") && !failure.contains("WebView2"));
        assert!(status!().0.ends_with("/retry") && status!().5 .2 < height);
        appearance!(true);
        wait!(1150);
        assert_eq!(feedback!().0, 0., "unexpected automatic reload");
        shot!("site-failed-dark");
        assert!(feedback!().1.unwrap().starts_with("无法打开页面："));
        site.recover();
        t.click(1304., 63.);
        ready!("Meridian Restored");
        assert_eq!(status!().5 .2, height);
        assert_eq!(panel!().4, format!("{}/retry", site.origin));
        grab!("site-recovered");
        key!("ctrl-d");
        assert!(!status!().5 .0);
        key!("ctrl-d");
        ready!("Meridian Restored");
        t.click(1051., 25.);
        wait!(315);
        assert_eq!(panel!().2, 1);
        assert!(!status!().5 .0);
        t.click(1060., 94.);
        wait!(155);
        input!("保留筛选");
        assert_eq!(panel!().4, "保留筛选");
        key!("escape");
        // No repository is present. The Changes tab has no line counts.
        t.click(1123., 25.);
        ready!("Meridian Restored");
        assert_eq!(panel!().4, format!("{}/retry", site.origin));
        grab!("site-return");
        t.click(1358., 63.);
        wait!(300);
        assert_eq!(panel!().2, 1);
        assert_eq!(panel!().4, "保留筛选");
        shot!("site-closed");
        let sheet = format!("{}/sheet", site.origin);
        fs::write(
            root.join("Meridian/review.md"),
            format!("# Review\n\n[Return to draft]({sheet})\n"),
        )
        .unwrap();
        macro_rules! show_sheet {
            () => {
                handle
                    .update(cx, |v, _, cx| v.inspect_site(&sheet, cx))
                    .unwrap()
            };
        }
        macro_rules! hidden {
            () => {{
                assert!(handle
                    .update(cx, |v, _, _| v.web_state())
                    .unwrap()
                    .is_none());
                use windows_sys::Win32::{
                    Foundation::POINT,
                    UI::WindowsAndMessaging::{
                        ChildWindowFromPointEx, CWP_SKIPINVISIBLE, CWP_SKIPTRANSPARENT,
                    },
                };
                let pt = POINT {
                    x: (1120. * t.scale) as i32,
                    y: (360. * t.scale) as i32,
                };
                assert_eq!(
                    unsafe {
                        ChildWindowFromPointEx(
                            t.hwnd as _,
                            pt,
                            CWP_SKIPINVISIBLE | CWP_SKIPTRANSPARENT,
                        )
                    } as isize,
                    t.hwnd,
                    "hidden page captured mouse input"
                );
            }};
        }
        macro_rules! switch_to {
            ($id:expr) => {{
                handle
                    .update(cx, |v, _, cx| v.reader_switch($id, cx))
                    .unwrap();
                wait!(470);
                assert_eq!(state!().0, Some($id));
            }};
        }
        hidden!();
        show_sheet!();
        ready!("Meridian Sheet 1");
        assert!(status!().2);
        grab!("site-first");
        key!("ctrl-l");
        input!("unsent");
        handle
            .update(cx, |v, _, cx| v.review_preview("review.md", None, cx))
            .unwrap();
        for _ in 0..40 {
            wait!(100);
            if handle
                .update(cx, |v, _, _| v.document_link_position("Return to draft"))
                .unwrap()
                .is_some()
            {
                break;
            }
        }
        shot!("site-file");
        hidden!();
        let (x, y) = handle
            .update(cx, |v, _, _| v.document_link_position("Return to draft"))
            .unwrap()
            .unwrap();
        t.click(x, y);
        wait!(230);
        ready!("Meridian Sheet 1");
        assert_eq!(panel!().4, sheet);
        assert!(status!().2);
        grab!("site-from-file");
        t.click(1358., 63.);
        wait!(320);
        hidden!();
        assert_eq!(panel!().2, 1);
        assert_eq!(panel!().4, "保留筛选");
        switch_to!(other);
        hidden!();
        show_sheet!();
        ready!("Meridian Sheet 2");
        assert!(!status!().2 && !status!().3);
        grab!("site-second");
        go!("two");
        ready!("Meridian Two");
        assert!(status!().2);
        switch_to!(old);
        hidden!();
        assert_eq!(panel!().2, 1);
        shot!("site-still-closed");
        show_sheet!();
        ready!("Meridian Sheet 1");
        assert_eq!(panel!().4, sheet);
        assert!(status!().2 && !status!().3);
        grab!("site-reopened");
        t.click(1250., 63.);
        ready!("Meridian Restored");
        assert!(status!().3);
        grab!("site-history");
        switch_to!(other);
        ready!("Meridian Two");
        assert!(panel!().4.ends_with("/two") && !status!().3);
        grab!("site-other");
        switch_to!(old);
        ready!("Meridian Restored");
        assert!(panel!().4.ends_with("/retry") && status!().3);
        grab!("site-retained");
        // Run the packaged command over the same named pipe as a terminal,
        // never invoking a user's browser as a fallback.
        let endpoint = format!(r"\\.\pipe\fugue-test-{}-deck", std::process::id());
        let exe = std::env::var_os("FUGUE_TEST_CLI")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| {
                std::path::PathBuf::from(std::env::var_os("FUGUE_TEST_SERVER").unwrap())
                    .with_file_name("fugue.exe")
            });
        macro_rules! launch {
            ($block:expr,$($arg:expr),+)=>{{
                use std::os::windows::process::CommandExt;
                let mut cmd=std::process::Command::new(&exe);
                cmd.creation_flags(0x08000000).env_remove("FUGUE_PANE").env_remove("FUGUE_SESSION").env("FUGUE_DECK_SOCKET",&endpoint);
                let block:Option<&str>=$block;
                if let Some(id)=block{cmd.env("FUGUE_PANE",id);}
                $(cmd.arg($arg);)+
                cmd.arg("--json");
                cx.background_executor().spawn(async move{
                    let result=cmd.output().unwrap();
                    let reply:Value=serde_json::from_slice(&result.stdout).unwrap_or_else(|_|panic!("CLI {:?} {:?}",result.status,String::from_utf8_lossy(&result.stderr)));
                    assert_eq!(result.status.success(),reply["ok"]==true,"{reply}");
                    reply
                })
            }}
        }
        macro_rules! cli {
            ($($arg:expr),+)=>{{
                let result=launch!(None,$($arg),+).await;
                assert_eq!(result["ok"],true,"{result}");
                result
            }}
        }
        let one = format!("{}/one", site.origin);
        let two = format!("{}/two", site.origin);
        let slow = format!("{}/slow", site.origin);
        let opened = cli!("open", &one, "--id", "review", "--no-fallback");
        assert_eq!(opened["opened_in"], "deck");
        ready!("Meridian One");
        grab!("site-named");
        let private = cli!("browser", "navigate", &two, "--id", "qa", "--ephemeral");
        assert_eq!(private["ephemeral"], true);
        ready!("Meridian Two");
        grab!("site-private");
        let list = cli!("browser", "ls");
        let pages = list["pages"].as_array().unwrap();
        assert!(
            pages
                .iter()
                .any(|p| p["id"] == "qa" && p["ephemeral"] == true && p["title"] == "Meridian Two"),
            "{list}"
        );
        assert!(pages
            .iter()
            .any(|p| p["id"] == "review" && p["ephemeral"] == false));
        t.click(1045., 93.);
        ready!("Meridian One");
        grab!("site-selected");
        assert_eq!(
            cli!("browser", "navigate", &two, "--id", "review")["title"],
            "Meridian Two"
        );
        assert_eq!(
            cli!("browser", "back", "--id", "review")["title"],
            "Meridian One"
        );
        assert_eq!(
            cli!("browser", "forward", "--id", "review")["title"],
            "Meridian Two"
        );
        assert_eq!(
            cli!("browser", "reload", "--id", "review")["title"],
            "Meridian Two"
        );
        let slow_load = launch!(
            None,
            "browser",
            "navigate",
            &slow,
            "--id",
            "review",
            "--wait-ms",
            "16000"
        );
        for _ in 0..50 {
            wait!(90);
            if status!().0.ends_with("/slow") && feedback!().0 >= 0.12 {
                break;
            }
        }
        assert!(status!().0.ends_with("/slow"));
        shot!("site-active");
        t.click(1346., 97.);
        let stop = slow_load.await;
        assert!(
            stop["error"]
                .as_str()
                .is_some_and(|s| s.contains("stopped")),
            "{stop}"
        );
        shot!("site-paused");
        let denied = launch!(None, "browser", "reload", "--id", "review").await;
        assert_eq!(denied["ok"], false);
        t.click(1346., 97.);
        wait!(290);
        assert_eq!(cli!("browser", "close", "--id", "review")["closed"], true);
        hidden!();
        let again = cli!("browser", "navigate", &one, "--id", "qa");
        assert_eq!(again["ephemeral"], true);
        ready!("Meridian One");
        assert_eq!(cli!("browser", "close", "--id", "default")["closed"], true);
        appearance!(false);
        grab!("site-private-alone");
        let block = before.windows[1].blocks[0].block_id.as_str();
        let background = launch!(Some(block), "open", &one, "--no-fallback", "--id", "side").await;
        assert_eq!(background["ok"], true, "{background}");
        assert_eq!(state!().0, Some(old));
        switch_to!(other);
        ready!("Meridian One");
        grab!("site-background");
        switch_to!(old);
        ready!("Meridian One");
        assert!(cli!("browser", "close", "--id", "qa")["closed"] == true);
        hidden!();
        let unknown = launch!(Some("block:absent"), "open", &two, "--no-fallback").await;
        assert_eq!(unknown["ok"], false);
        hidden!();
        // Deck exempts 127.0.0.1 but not the rest of the loopback range.
        // Use a second local address to verify no traffic before approval.
        view.update_in(cx, |v, _, cx| {
            v.prefs.require_external_domain_approval = true;
            cx.notify();
        })
        .unwrap();
        let outside = deck_roundtrip::LocalSite::loopback(2);
        let review = format!("{}/sheet", outside.origin);
        macro_rules! approval {
            () => {
                handle.update(cx, |v, _, _| v.approval_host()).unwrap()
            };
        }
        macro_rules! ask {
            () => {{
                let req = launch!(None, "browser", "navigate", &review);
                for _ in 0..45 {
                    wait!(85);
                    if approval!().is_some() {
                        break;
                    }
                }
                assert_eq!(approval!().as_deref(), Some("127.0.0.2"));
                assert_eq!(outside.requests(), 0);
                req
            }};
        }
        key!("ctrl-d");
        assert!(!panel!().0);
        let pending = ask!();
        wait!(350);
        assert!(panel!().0);
        shot!("site-consent-first");
        t.click(1348., 59.);
        let refused = pending.await;
        assert!(
            refused["error"]
                .as_str()
                .is_some_and(|s| s.contains("declined")),
            "{refused}"
        );
        assert_eq!(outside.requests(), 0);
        hidden!();
        assert_eq!(cli!("browser", "navigate", &one)["ok"], true);
        ready!("Meridian One");
        assert_eq!(approval!(), None);
        grab!("site-local");
        let pending = ask!();
        grab!("site-consent");
        appearance!(true);
        grab!("site-consent-dark");
        t.click(1346., 128.);
        let refused = pending.await;
        assert!(
            refused["error"]
                .as_str()
                .is_some_and(|s| s.contains("stopped")),
            "{refused}"
        );
        assert_eq!(outside.requests(), 0);
        assert!(approval!().is_none());
        shot!("site-consent-stopped");
        t.click(1346., 97.);
        wait!(240);
        let pending = ask!();
        switch_to!(other);
        ready!("Meridian One");
        grab!("site-consent-switch");
        assert_eq!(outside.requests(), 0);
        t.click(1280., 97.);
        let allowed = pending.await;
        assert_eq!(allowed["ok"], true, "{allowed}");
        assert!(outside.requests() > 0);
        assert_eq!(state!().0, Some(other));
        assert_eq!(status!().0, one);
        switch_to!(old);
        ready!("Meridian Sheet 1");
        assert_eq!(status!().0, review);
        grab!("site-approved");
        let known = cli!("browser", "navigate", format!("{}/two", outside.origin));
        assert_eq!(known["title"], "Meridian Two");
        ready!("Meridian Two");
        assert!(approval!().is_none());
        grab!("site-remembered");
        eprintln!("Consent passed: disabled by default, local exemption, no request on decline or stop, original owner, remembered host");
        eprintln!("Named pages passed: CLI open, navigate, ls, back, forward, reload, close, InPrivate, pill switch, stop, resume, background routing and invalid pane");
        eprintln!("Browser passed: actual WebView2, stop, superseded load, history, draft, failure, localized retry, restored filter, file replacement, close, same-URL reuse, two independent conversations");
        server.stop();
        return;
    }
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-context") {
        use std::os::windows::process::CommandExt;
        macro_rules! files {
            () => {
                handle.update(cx, |v, _, _| v.folder_sample()).unwrap()
            };
        }
        macro_rules! panel {
            () => {
                handle.update(cx, |v, _, _| v.inspector_state()).unwrap()
            };
        }
        let app = root.join("Meridian/app");
        if std::env::var_os("FUGUE_GPUI_PREVIEW_ONLY").is_some() {
            // Recheck the preview without replaying the long patch and directory scenarios.
            fs::create_dir_all(app.join("source")).unwrap();
            let cwd = root.join("Meridian");
            cx.background_executor()
                .spawn(async move { prepare_worktree(&cwd, false) })
                .await;
            for _ in 0..90 {
                if panel!().1 > 0 {
                    break;
                }
                wait!(100);
            }
            assert_eq!(panel!().1, 1);
        } else {
            shot!("diff-outside");
            context_checks!();
            let cwd = root.join("Meridian");
            cx.background_executor()
                .spawn(async move {
                    fs::write(cwd.join("notes.txt"), "start\nafter\nready\nend\n").unwrap();
                    let result = std::process::Command::new("git")
                        .current_dir(&cwd)
                        .args(["add", "notes.txt"])
                        .creation_flags(0x08000000)
                        .output()
                        .unwrap();
                    assert!(result.status.success());
                })
                .await;
            macro_rules! diff_state {
                () => {
                    handle.update(cx, |v, _, _| v.diff_sample()).unwrap()
                };
            }
            for _ in 0..125 {
                if diff_state!().2 > 0 {
                    break;
                }
                wait!(110);
            }
            wait!(380);
            let (x, y, end) = handle.update(cx, |v, _, _| v.diff_point(false)).unwrap();
            eprintln!("Diff row {:?}", (x, y, end, diff_state!()));
            let text = x + 73.;
            t.click(text + 4., y);
            wait!(165);
            assert_eq!(handle.update(cx, |v, _, _| v.chip_info().0).unwrap(), 0);
            t.send(WM_MOUSEMOVE, text, y, false);
            wait!(110);
            t.send(WM_LBUTTONDOWN, text, y, true);
            wait!(90);
            t.send(WM_MOUSEMOVE, text + 16., y, true);
            wait!(90);
            t.send(WM_LBUTTONUP, text + 29., y, false);
            shot!("diff-select");
            let selected = diff_state!().0.unwrap();
            assert!(
                selected.len() >= 3 && "after".contains(&selected),
                "{selected:?}"
            );
            assert_eq!(handle.update(cx, |v, _, _| v.chip_info().0).unwrap(), 0);
            t.click(end - 12., y);
            shot!("diff-cite");
            assert_eq!(handle.update(cx, |v, _, _| v.chip_info().0).unwrap(), 1);
            assert!(handle
                .update(cx, |v, _, _| v.outgoing_prompt())
                .unwrap()
                .unwrap()
                .contains("@notes.txt:L2"));
            let close = handle
                .update(cx, |v, _, _| v.chip_location(0, true))
                .unwrap();
            t.click(close.0, close.1);
            wait!(210);
            t.send(WM_MOUSEMOVE, end - 20., 113., false);
            shot!("diff-actions");
            t.click(end - 20., 113.);
            shot!("diff-copied");
            assert_eq!(
                handle
                    .update(cx, |v, _, _| v.take_preview_copy())
                    .unwrap()
                    .unwrap()
                    .text()
                    .as_deref(),
                Some("notes.txt")
            );
            t.click(x + 74., 113.);
            shot!("diff-fold");
            assert_eq!(
                handle.update(cx, |v, _, _| v.inspector_state().3).unwrap(),
                1
            );
            let right = handle
                .update(cx, |_, w, _| f32::from(w.viewport_size().width))
                .unwrap();
            t.click(right - 87., 25.);
            wait!(390);
            assert_eq!(
                handle.update(cx, |v, _, _| v.inspector_state().3).unwrap(),
                0
            );
            let cwd = root.join("Meridian");
            cx.background_executor().spawn(async move{
            let mut content=String::from("start\n");
            for n in 1..=880{
                if n%8==1{
                    content.push_str(&format!("line {n:03}  horizontal scrolling and wrapped text should keep the old and new line numbers aligned.\n"));
                }else{
                    content.push_str(&format!("line {n:03}  Meridian\n"));
                }
            }
            content.push_str("end\n");
            fs::write(cwd.join("notes.txt"),content).unwrap();
            let result=std::process::Command::new("git").current_dir(&cwd).args(["add","notes.txt"]).creation_flags(0x08000000).output().unwrap();
            assert!(result.status.success());
        }).await;
            for _ in 0..130 {
                if diff_state!().2 > 200 {
                    break;
                }
                wait!(110);
            }
            shot!("diff-large");
            let (_, built, total, extent, _) = diff_state!();
            assert!(
                built < 130 && total == 242 && extent > 3000.,
                "{:?}",
                diff_state!()
            );
            t.click(right - 55., 25.);
            shot!("diff-wrap");
            assert!(
                diff_state!().4 && diff_state!().3 > extent,
                "{:?}",
                diff_state!()
            );
            t.click(right - 55., 25.);
            wait!(470);
            let (x, y, _) = handle.update(cx, |v, _, _| v.diff_rail()).unwrap();
            t.send(WM_MOUSEMOVE, x, y, false);
            wait!(100);
            t.send(WM_LBUTTONDOWN, x, y, true);
            wait!(90);
            t.send(WM_MOUSEMOVE, x - 70., 848., true);
            wait!(130);
            t.send(WM_LBUTTONUP, x - 70., 848., false);
            wait!(210);
            let (_, _, offset) = handle.update(cx, |v, _, _| v.diff_rail()).unwrap();
            assert!((offset - diff_state!().3).abs() < 2., "Changes scrollbar did not reach the end: {offset}");
            shot!("diff-limit");
            let (x, y, _) = handle.update(cx, |v, _, _| v.diff_point(true)).unwrap();
            eprintln!("More button at {x},{y} {:?}", diff_state!());
            t.click(x + 40., y);
            wait!(440);
            assert!(
                diff_state!().2 > 870 && diff_state!().1 < 150 && diff_state!().3 > extent + 9000.,
                "{:?}",
                diff_state!()
            );
            handle.update(cx, |v, _, cx| v.diff_bottom(cx)).unwrap();
            shot!("diff-end");
            eprintln!("Changes passed: selection, cite, copy, collapse, wrap, show remaining, scroll to last line {:?}",diff_state!());
            for name in ["assets", "source"] {
                fs::create_dir_all(app.join(name)).unwrap();
            }
            for name in ["main.rs","Config.toml","View.swift","Parser.py","Index.ts","README.txt","test.js","notes.bin","文档与附件预览测试-This-is-a-long-name-with-a-visible-extension-and-a-long-suffix-文档记录.md"] {
            fs::write(app.join(name),"// Meridian\nfn main() {}\n").unwrap();
        }
            appearance!(false);
            t.click(1097., 25.);
            shot!("files-root");
            assert_eq!(panel!().2, 1);
            assert_eq!(files!().1[0], "app");
            t.click(1010., 134.);
            t.send(WM_MOUSEMOVE, 820., 180., false);
            shot!("files-light");
            assert_eq!(files!().0, "app");
            assert_eq!(files!().1.len(), 11);
            appearance!(true);
            shot!("files-dark");
            t.click(1050., 101.);
            wait!(175);
            input!(".RS");
            assert_eq!(files!().1, ["main.rs"]);
            t.send(WM_MOUSEMOVE, 1351., 143., false);
            shot!("files-hover");
            t.click(1351., 143.);
            shot!("files-cite");
            assert_eq!(handle.update(cx, |v, _, _| v.chip_info().0).unwrap(), 1);
            assert!(handle
                .update(cx, |v, _, _| v.outgoing_prompt())
                .unwrap()
                .unwrap()
                .contains("@app/main.rs"));
            let close = handle
                .update(cx, |v, _, _| v.chip_location(0, true))
                .unwrap();
            t.click(close.0, close.1);
            wait!(220);
            t.click(1010., 143.);
            for _ in 0..30 {
                if panel!().5 > 0 {
                    break;
                }
                wait!(95);
            }
            shot!("files-preview");
            assert_eq!(panel!().2, 2);
            assert!(panel!().5 > 0);
            t.click(1097., 25.);
            wait!(280);
            assert_eq!(panel!().2, 1);
            assert_eq!(panel!().4, ".RS");
            t.click(1050., 101.);
            wait!(165);
            key!("ctrl-a");
            input!("missing");
            shot!("files-miss");
            assert!(files!().1.is_empty());
            key!("ctrl-a");
            input!("asset");
            assert_eq!(files!().1, ["assets"]);
            t.click(1010., 143.);
            shot!("files-empty");
            assert_eq!(files!().0, "app/assets");
            assert_eq!(panel!().4, "");
            t.click(966., 64.);
            wait!(350);
            assert_eq!(files!().0, "app");
            handle
                .update(cx, |v, _, cx| v.sample_missing_folder(cx))
                .unwrap();
            shot!("files-error");
            assert!(files!().2);
            fs::create_dir(app.join("later")).unwrap();
            t.click(1120., 414.);
            shot!("files-retry");
            assert_eq!(files!().0, "app/later");
            assert!(!files!().2);
            t.click(1000., 64.);
            wait!(360);
            assert_eq!(files!().0, "");
            eprintln!("Files passed: navigation, themes, filters, citation, preview, empty states, breadcrumbs and retry");
        }
        let doc="app/source/跨平台工作区文件名预览测试-very-long-file-name-with-important-extension-at-the-end-重要.rs";
        let lines = (1..=2130)
            .map(|idx| format!("let row = {idx}; // Meridian\n"))
            .collect::<String>();
        fs::write(root.join("Meridian").join(doc), &lines).unwrap();
        fs::write(
            app.join("intro.md"),
            "# Meridian\n\n**Preview** this file.\n",
        )
        .unwrap();
        fs::write(app.join("broken.txt"), b"Binary\0data").unwrap();
        fs::write(app.join("sample.svg"),r##"<svg xmlns="http://www.w3.org/2000/svg" width="860" height="480"><rect width="860" height="480" fill="#23558a"/><circle cx="430" cy="240" r="143" fill="#76ddbb"/></svg>"##).unwrap();
        macro_rules! open_preview {
            ($file:expr,$line:expr,$mode:expr) => {{
                handle
                    .update(cx, |v, _, cx| v.review_preview($file, $line, cx))
                    .unwrap();
                for _ in 0..55 {
                    wait!(85);
                    if handle
                        .update(cx, |v, _, _| v.review_offset().is_some())
                        .unwrap()
                    {
                        break;
                    }
                }
                wait!(230);
                assert_eq!(panel!().2, 2);
                assert_eq!(
                    handle.update(cx, |v, _, _| v.file_state().0).unwrap(),
                    $mode
                );
            }};
        }
        macro_rules! offset {
            () => {
                handle
                    .update(cx, |v, _, _| v.review_offset())
                    .unwrap()
                    .unwrap()
            };
        }
        appearance!(false);
        open_preview!(doc, Some(140), "source");
        shot!("preview-target");
        assert_eq!(panel!().5, 2000);
        let centered = offset!();
        assert!(
            centered > 2000. && centered < 2250.,
            "target offset {centered}"
        );
        t.click(1097., 25.);
        wait!(215);
        assert_eq!(panel!().2, 1);
        t.click(1154., 25.);
        wait!(260);
        assert_eq!(panel!().2, 2);
        assert_eq!(offset!(), centered);
        t.click(1304., 63.);
        wait!(245);
        assert_eq!(
            handle
                .update(cx, |v, _, _| v.take_preview_copy())
                .unwrap()
                .unwrap()
                .text()
                .as_deref(),
            Some(lines.as_str())
        );
        appearance!(true);
        open_preview!(doc, Some(4500), "source");
        shot!("preview-tail");
        assert!(offset!() > 35100., "tail offset {}", offset!());
        fs::write(app.join("syntax.py"),"@route\nasync def 预览(count=42):\n    path = 'asset#1'  #保留文件名\n    return count // 2\n").unwrap();
        open_preview!("app/syntax.py", None, "source");
        shot!("preview-syntax");
        open_preview!("app/intro.md", None, "markdown");
        t.send(WM_MOUSEMOVE, 1094., 190., false);
        shot!("preview-rendered");
        t.send(WM_MOUSEMOVE, 1250., 63., false);
        wait!(750);
        shot!("preview-source-hint");
        t.click(1250., 63.);
        wait!(265);
        assert_eq!(
            handle.update(cx, |v, _, _| v.file_state().0).unwrap(),
            "source"
        );
        assert_eq!(offset!(), 0.);
        shot!("preview-code");
        t.send(WM_MOUSEMOVE, 1252., 63., false);
        wait!(750);
        shot!("preview-render-hint");
        appearance!(false);
        shot!("preview-theme-hint");
        t.send(WM_MOUSEMOVE, 1094., 190., false);
        appearance!(true);
        open_preview!("app/sample.svg", None, "picture");
        shot!("preview-photo");
        t.click(1277., 63.);
        wait!(240);
        assert!(handle.update(cx, |v, _, _| v.file_state().1).unwrap());
        shot!("preview-original");
        open_preview!("app/broken.txt", None, "binary");
        shot!("preview-binary");
        let (x, y) = handle
            .update(cx, |v, _, _| v.source_sample(0))
            .unwrap()
            .unwrap();
        t.send(WM_LBUTTONDOWN, x + 2., y, true);
        wait!(95);
        t.send(WM_MOUSEMOVE, x + 62., y, true);
        wait!(95);
        t.send(WM_LBUTTONUP, x + 78., y, false);
        shot!("preview-selection");
        assert!(handle.update(cx, |v, _, _| v.file_state().2).unwrap());
        open_preview!("app/missing.rs", None, "unavailable");
        shot!("preview-missing");
        t.click(1358., 63.);
        wait!(270);
        assert_eq!(panel!().2, 1);
        assert_eq!(files!().0, "");
        eprintln!("Preview passed: line 140 centered, scroll restored, copy full text, 2000 line footer, markdown, photo, unavailable selection, close");
        server.stop();
        return;
    }
    // Replay on a fresh thread only. The handoff fixture contains prior
    // turns, which must remain visible during the first transcript read.
    macro_rules! opening {
        () => {{
            macro_rules! blank {
                ($source:expr,$history:expr)=>{handle.update(cx,|v,_,cx|v.sample_opening($source,$history,cx)).unwrap()};
            }
            appearance!(true);
            blank!(None,false);
            shot!("opening");
            wait!(580);
            shot!("syncing");
            assert!(state!().1.is_empty());
            blank!(None,true);
            wait!(620);
            shot!("syncing-history");
            assert_eq!(state!().1.len(),1);
            blank!(Some("track_a_log"),false);
            shot!("empty");
            blank!(Some("track_a_app_server"),false);
            shot!("empty-hosted");
            appearance!(false);
            blank!(Some("track_a_log"),false);
            shot!("empty-light");
            eprintln!("Empty states passed: first read, delayed progress with and without prior turns, agent and hosted log");
        }};
    }
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-opening") {
        opening!();
        server.stop();
        return;
    }
    macro_rules! select_text {
        ($s:literal) => {{
            let (x, y) = locate!($s, 0);
            let (end, _) = locate!($s, $s.len());
            t.send(WM_MOUSEMOVE, x, y, false);
            wait!(115);
            t.send(WM_LBUTTONDOWN, x, y, true);
            wait!(100);
            t.send(WM_MOUSEMOVE, end, y, true);
            wait!(125);
            t.send(WM_LBUTTONUP, end, y, false);
            wait!(120);
            assert_eq!(
                handle
                    .update(cx, |v, _, _| v.transcript_selection())
                    .unwrap()
                    .as_deref(),
                Some($s)
            );
        }};
    }
    appearance!(true);
    shot!("command-dark");
    select_text!("corner mismatch");
    shot!("command-selected");
    appearance!(false);
    toggle!(2, false, false);
    toggle!(8, false, false);
    toggle!(1, false, true);
    shot!("thought");
    toggle!(1, false, false);
    toggle!(8, false, true);
    eprintln!("Work steps passed: 8 steps, middle fold, command, thought and default edit");
    let user = "检查标题栏，保留当前标签。";
    key!("ctrl-l");
    input!(user);
    shot!("source");
    key!("ctrl-shift-m");
    input!("sonnet");
    for _ in 0..220 {
        if handle
            .update(cx, |v, _, _| v.has_live_switch_model("sonnet"))
            .unwrap()
        {
            break;
        }
        wait!(115);
    }
    assert!(
        handle
            .update(cx, |v, _, _| v.has_live_switch_model("sonnet"))
            .unwrap(),
        "no test model in live catalog"
    );
    key!("ctrl-1");
    let chosen = handle
        .update(cx, |v, w, _| v.model_state(w))
        .unwrap()
        .unwrap();
    assert_eq!(
        (chosen.1.as_str(), chosen.4["model"].as_str()),
        ("claude", Some("sonnet"))
    );
    shot!("picker");
    key!("escape");
    assert!(
        handle
            .update(cx, |v, _, _| v.switch_state())
            .unwrap()
            .unwrap()
            .0
    );
    shot!("staged");
    assert_eq!(draft!().unwrap().0, user);
    assert!(!root.join("received.jsonl").exists());
    key!("ctrl-l");
    key!("enter");
    for _ in 0..310 {
        if state!().0 != Some(old)
            && state!()
                .1
                .iter()
                .any(|(_, s)| s.contains("replacement terminal"))
        {
            break;
        }
        if draft!().is_some_and(|d| d.3.is_some()) {
            break;
        }
        wait!(110);
    }
    shot!("result");
    let after: SessionSnapshot = serde_json::from_value(
        client
            .call_rpc("session.view", json!({"session_id":before.session_id}))
            .unwrap(),
    )
    .unwrap();
    eprintln!(
        "Live handoff tabs {:?}, draft {:?}, rows {:?}",
        after
            .windows
            .iter()
            .map(|w| (
                &w.label,
                w.blocks
                    .iter()
                    .map(|b| (&b.program_name, &b.agent, b.exited))
                    .collect::<Vec<_>>()
            ))
            .collect::<Vec<_>>(),
        draft!(),
        state!().1
    );
    if state!().0 == Some(old) || !root.join("received.jsonl").exists() {
        for block in &after.windows[0].blocks {
            eprintln!(
                "Test program {} viewport {:?}",
                block.program_name,
                client
                    .capture_vt(&block.block_id)
                    .map(|vt| vt.chars().take(1350).collect::<String>())
            );
        }
        server.stop();
        panic!("handoff did not reach the replacement terminal");
    }
    let calls = fs::read_to_string(root.join("received.jsonl")).unwrap();
    assert_eq!(calls.lines().count(), 1);
    let receipt: Value = serde_json::from_str(calls.trim()).unwrap();
    assert_eq!(receipt["cwd"], json!(root.join("Meridian")));
    let prompt = receipt["prompt"].as_str().unwrap().replace("\r\n", "\n");
    assert!(
        prompt.contains("User: Review the window frame.")
            && prompt.contains("Assistant: All four corners are symmetric.")
            && prompt.ends_with(&format!("[Current request]\n{user}")),
        "bad receipt {prompt:?}"
    );
    assert!(
        !prompt.contains("cargo test")
            && !prompt.contains("Frame geometry")
            && !prompt.contains("round(12)")
            && !prompt.contains("compare both themes")
    );
    assert_eq!(before.windows.len(), 2);
    assert_eq!(after.windows.len(), 2);
    assert!(after
        .windows
        .iter()
        .zip(&before.windows)
        .all(|(a, b)| a.window_id == b.window_id));
    assert_eq!(
        after.windows[1].blocks[0].block_id,
        before.windows[1].blocks[0].block_id
    );
    assert_eq!(after.windows[0].blocks.len(), 1);
    assert_ne!(
        after.windows[0].blocks[0].block_id,
        before.windows[0].blocks[0].block_id
    );
    assert_eq!(after.windows[0].label, "Claude · Meridian");
    let now = state!();
    assert!(now
        .1
        .iter()
        .any(|(user, s)| !*user && s.contains("four corners")));
    assert!(now.1.iter().any(|(human, s)| *human && s == user));
    assert!(now
        .1
        .iter()
        .any(|(human, s)| !*human && s.contains("replacement terminal")));
    assert!(now
        .1
        .iter()
        .all(|(_, s)| !s.contains("Context handoff from")));
    view.update_in(cx, |v, _, _| {
        let s = v.active_session().unwrap();
        assert_eq!(s.tabs[0].id, tab_id);
        assert_eq!(s.tabs[1].focused_pane, other);
        assert_eq!(s.tabs[0].label.as_deref(), Some("Claude · Meridian"));
        assert_eq!(Some(s.tabs[0].focused_pane), now.0);
    })
    .unwrap();
    assert!(draft!().unwrap().0.is_empty());
    key!("ctrl-l");
    key!("up");
    assert_eq!(draft!().unwrap().0, user);
    shot!("history");
    key!("down");
    assert!(draft!().unwrap().0.is_empty());
    // Append event rows to the same private Claude log after checking that Up
    // restored the original request. Never invoke a real command or API.
    let log_path;
    {
        use std::io::Write;
        let folder = fs::read_dir(root.join(".claude/projects"))
            .unwrap()
            .flatten()
            .map(|f| f.path())
            .find(|p| p.is_dir())
            .unwrap();
        let log = fs::read_dir(folder)
            .unwrap()
            .flatten()
            .map(|f| f.path())
            .find(|p| p.extension().is_some_and(|s| s == "jsonl"))
            .unwrap();
        log_path = log.clone();
        let mut file = fs::OpenOptions::new().append(true).open(log).unwrap();
        for line in [
            json!({"type":"user","uuid":"cmd","message":{"role":"user","content":"<command-name>/status</command-name>"}}),
            json!({"type":"user","uuid":"out","message":{"role":"user","content":"<local-command-stdout>Meridian is connected.\nWorkspace ready.</local-command-stdout>"}}),
            json!({"type":"user","uuid":"stop","message":{"role":"user","content":"[Request interrupted by user]"}}),
            json!({"type":"assistant","uuid":"err","isApiErrorMessage":true,"message":{"id":"failed","role":"assistant","content":[{"type":"text","text":"The selected model is unavailable. Choose another model and try again."}]}}),
        ] {
            writeln!(file, "{line}").unwrap();
        }
    }
    for _ in 0..85 {
        if state!()
            .1
            .last()
            .is_some_and(|(_, s)| s.starts_with("The selected model"))
        {
            break;
        }
        wait!(105);
    }
    let rows = state!().1;
    assert!(
        rows.iter().any(|(_, s)| s == "/status") && rows.iter().any(|(_, s)| s == "已中断"),
        "events {rows:?}"
    );
    wait!(310);
    let (x, y) = locate!("Meridian is connected.", 0);
    t.send(WM_MOUSEMOVE, x + 16., y, false);
    shot!("events");
    select_text!("The selected model");
    shot!("error-selected");
    appearance!(true);
    shot!("events-dark");
    macro_rules! queue {
        () => {
            handle.update(cx, |v, _, _| v.queue_sample()).unwrap()
        };
    }
    key!("ctrl-l");
    input!("Check the title bar");
    handle.update(cx, |v, _, _| v.sample_change(true)).unwrap();
    key!("enter");
    assert!(draft!().unwrap().0.is_empty());
    input!("Keep this draft");
    shot!("queue-held");
    let (x, y) = queue!().1.expect("edit held prompt");
    t.click(x, y);
    wait!(350);
    assert_eq!(
        draft!().unwrap().0,
        "Check the title bar
Keep this draft"
    );
    assert!(!root.join("typed.txt").exists());
    handle.update(cx, |v, _, _| v.sample_change(false)).unwrap();
    shot!("queue-restored");
    key!("ctrl-a");
    input!("Check the title bar");
    key!("enter");
    for _ in 0..60 {
        if !draft!().unwrap().2 {
            break;
        }
        wait!(100);
    }
    assert!(draft!().unwrap().0.is_empty(), "{:?}", draft!());
    assert_eq!(queue!().0, 1);
    input!("Also inspect all four corners");
    key!("enter");
    for _ in 0..60 {
        if !draft!().unwrap().2 {
            break;
        }
        wait!(100);
    }
    assert_eq!(queue!().0, 2, "{:?}", draft!());
    shot!("queue");
    appearance!(false);
    shot!("queue-light");
    let typed = fs::read_to_string(root.join("typed.txt")).unwrap();
    assert_eq!(
        typed.lines().collect::<Vec<_>>(),
        ["Check the title bar", "Also inspect all four corners"]
    );
    for (i, msg) in ["Check the title bar", "Also inspect all four corners"]
        .into_iter()
        .enumerate()
    {
        use std::io::Write;
        let mut file = fs::OpenOptions::new().append(true).open(&log_path).unwrap();
        writeln!(file,"{}",json!({"type":"user","uuid":format!("delivery-{i}"),"message":{"role":"user","content":msg}})).unwrap();
        drop(file);
        for _ in 0..80 {
            if queue!().0 == 1 - i {
                break;
            }
            wait!(105);
        }
        assert_eq!(queue!().0, 1 - i, "{:?}", state!().1);
        assert_eq!(state!().1.iter().filter(|(_, s)| s == msg).count(), 1);
        if i == 0 {
            wait!(2250);
            assert_eq!(queue!().0, 1);
        }
    }
    shot!("queue-delivered");
    macro_rules! photo {
        () => {
            handle.update(cx, |v, _, _| v.photo_state()).unwrap()
        };
    }
    // Feed the earlier window captures through the actual private Claude log.
    // The only way their pixels reach this view is via block.turn_image.
    let add_photos = |id: &str, caption: &str, names: &[&str]| {
        use base64::{engine::general_purpose::STANDARD, Engine};
        use std::io::Write;
        let mut content = vec![];
        if !caption.is_empty() {
            content.push(json!({"type":"text","text":caption}));
        }
        for name in names {
            let src = FuguePreferences::config_path()
                .with_file_name(format!("agents-live-switch-{name}.png"));
            content.push(json!({"type":"image","source":{"type":"base64","media_type":"image/png","data":STANDARD.encode(fs::read(src).unwrap())}}));
        }
        let mut file = fs::OpenOptions::new().append(true).open(&log_path).unwrap();
        writeln!(
            file,
            "{}",
            json!({"type":"user","uuid":id,"message":{"role":"user","content":content}})
        )
        .unwrap();
    };
    add_photos("snapshot", "", &["work"]);
    for _ in 0..90 {
        if photo!().0 == 1 && photo!().4.is_some() {
            break;
        }
        wait!(120);
    }
    assert_eq!(photo!().0, 1, "{:?} {:?}", photo!(), state!().1);
    assert!(state!().1.last().unwrap().1.is_empty());
    shot!("photo-single");
    let (x, y) = photo!().4.unwrap();
    t.click(x, y);
    for _ in 0..60 {
        if photo!().2 {
            break;
        }
        wait!(100);
    }
    assert!(photo!().2, "{:?} {x} {y}", photo!());
    shot!("photo-fit");
    let covered = draft!().map(|d| d.0);
    handle.update(cx, |v, w, cx| {
        assert!(v.selected_text_range(false, w, cx).is_none());
        v.replace_and_mark_text_in_range(None, "ni", Some(2..2), w, cx);
        assert!(v.marked_text_range(w, cx).is_none());
        v.replace_text_in_range(None, "你", w, cx);
    }).unwrap();
    assert_eq!(draft!().map(|d| d.0), covered);
    t.click(685., 412.);
    wait!(220);
    assert!(photo!().3);
    shot!("photo-actual");
    t.click(685., 412.);
    wait!(220);
    assert!(photo!().2 && !photo!().3);
    let animated = handle.update(cx, |v, _, cx| v.sample_photo_exit(true, cx)).unwrap();
    key!("escape");
    if animated {
        assert!(photo!().2, "image was released before the backdrop faded");
        shot!("photo-half");
        handle.update(cx, |v, _, cx| v.sample_photo_exit(false, cx)).unwrap();
        wait!(160);
    } else {
        assert!(!photo!().2);
        shot!("photo-instant");
    }
    assert!(!photo!().2);
    assert_eq!(photo!().4, Some((x, y)));
    assert_eq!(draft!().map(|d| d.0), covered);
    shot!("photo-restored");
    appearance!(true);
    add_photos(
        "comparison",
        "对照 [Image #8] 和 [Image #9]，检查窗口切换后的状态。",
        &["command-dark", "picker", "source", "work"],
    );
    for _ in 0..90 {
        if photo!().0 == 4 && photo!().4.is_some() {
            break;
        }
        wait!(120);
    }
    assert_eq!(photo!().0, 4, "{:?} {:?}", photo!(), state!().1);
    shot!("photo-grid");
    let (x, y) = photo!().4.unwrap();
    t.click(x, y);
    for _ in 0..60 {
        if photo!().2 {
            break;
        }
        wait!(100);
    }
    assert!(photo!().2);
    shot!("photo-dark");
    t.click(38., 332.);
    wait!(255);
    assert!(!photo!().2);
    appearance!(false);
    shot!("photo-light");
    // A final mouse move can be coalesced into button-up on Windows.
    let sample="Selection sample\n\n3. First item\n4. Second item\n\n| Key | Value |\n| --- | --- |\n| Name | Meridian |\n\n~~~rust\nlet x = 1;\nlet y = 2;\n~~~\n\nClosing line.";
    {
        use std::io::Write;
        let mut file = fs::OpenOptions::new().append(true).open(&log_path).unwrap();
        writeln!(file,"{}",json!({"type":"assistant","uuid":"select-a","message":{"role":"assistant","id":"selection","content":[{"type":"text","text":sample}]}})).unwrap();
        writeln!(file,"{}",json!({"type":"user","uuid":"select-b","message":{"role":"user","content":"Reply here"}})).unwrap();
    }
    for _ in 0..90 {
        if state!()
            .1
            .last()
            .is_some_and(|(_, msg)| msg == "Reply here")
        {
            break;
        }
        wait!(100);
    }
    wait!(320);
    macro_rules! selection {
        () => {
            handle
                .update(cx, |v, _, _| v.transcript_selection())
                .unwrap()
        };
    }
    let (start, top) = locate!("Selection sample", 0);
    let (end, _) = locate!("Selection sample", 9);
    let (reply, bottom) = locate!("Reply here", 5);
    assert!(
        top > 50. && bottom < 740.,
        "selection bounds {top} {bottom}"
    );
    shot!("select-idle");
    t.send(WM_MOUSEMOVE, start, top, false);
    wait!(120);
    t.send(WM_LBUTTONDOWN, start, top, true);
    t.send(WM_LBUTTONUP, end, top, false);
    wait!(240);
    assert_eq!(selection!().as_deref(), Some("Selection"));
    shot!("select-release");
    key!("ctrl-a");
    let all="Selection sample\n\n3. First item\n4. Second item\n\nKey\tValue\nName\tMeridian\n\n\x60\x60\x60rust\nlet x = 1;\nlet y = 2;\n\x60\x60\x60\n\nClosing line.";
    assert_eq!(selection!().as_deref(), Some(all));
    shot!("select-message");
    t.send(WM_MOUSEMOVE, reply, bottom, false);
    wait!(135);
    t.send(WM_LBUTTONDOWN, reply, bottom, true);
    wait!(120);
    t.send(WM_MOUSEMOVE, start + 35., top, true);
    wait!(125);
    t.send(WM_LBUTTONUP, start - 12., top, false);
    wait!(210);
    assert_eq!(selection!(), Some(format!("{all}\n\nReply")));
    shot!("select-across");
    t.right_click(start + 15., top);
    wait!(295);
    assert!(handle
        .update(cx, |v, _, _| v.selection_menu_open())
        .unwrap());
    shot!("select-menu");
    key!("escape");
    let (cx1, cy1) = locate!("Closing line.", 0);
    t.send(WM_MOUSEMOVE, cx1 - 10., cy1, false);
    wait!(115);
    t.send(WM_LBUTTONDOWN, cx1 - 10., cy1, true);
    wait!(90);
    t.send(WM_MOUSEMOVE, cx1 + 28., cy1, true);
    wait!(120);
    t.send(WM_LBUTTONUP, cx1 + 220., cy1, false);
    wait!(210);
    assert_eq!(selection!().as_deref(), Some("Closing line."));
    shot!("select-margin");
    let scroll = handle.update(cx, |v, _, _| v.selection_scroll()).unwrap();
    t.send(WM_MOUSEMOVE, reply, bottom, false);
    wait!(120);
    t.send(WM_LBUTTONDOWN, reply, bottom, true);
    wait!(105);
    t.send(WM_MOUSEMOVE, 365., 10., true);
    wait!(340);
    t.send(WM_LBUTTONUP, 365., 10., false);
    wait!(240);
    let moved = handle.update(cx, |v, _, _| v.selection_scroll()).unwrap();
    assert!(moved > scroll + 8., "{scroll} -> {moved}");
    wait!(160);
    assert_eq!(
        handle.update(cx, |v, _, _| v.selection_scroll()).unwrap(),
        moved
    );
    shot!("select-scroll");

    macro_rules! reader {
        () => {
            handle.update(cx, |v, _, _| v.reader_sample()).unwrap()
        };
    }
    let append_reading = |range: std::ops::Range<usize>| {
        use std::io::Write;
        let mut batch = String::new();
        for i in range {
            let line = if i % 2 == 0 {
                json!({"type":"user","uuid":format!("user-{i}"),"message":{"role":"user","content":format!("Review {i:02} · Check the window after resizing.")}})
            } else {
                json!({"type":"assistant","uuid":format!("review-{i}"),"message":{"id":format!("answer-{i}"),"role":"assistant","content":[{"type":"text","text":format!("Result {i:02} · The title and the controls stayed aligned.")}]}})
            };
            batch.push_str(&line.to_string());
            batch.push('\n');
        }
        fs::OpenOptions::new()
            .append(true)
            .open(&log_path)
            .unwrap()
            .write_all(batch.as_bytes())
            .unwrap();
    };
    append_reading(0..88);
    for _ in 0..100 {
        if reader!().2.is_some() {
            break;
        }
        wait!(110);
    }
    assert!(
        reader!().2.is_some(),
        "no earlier cursor: {:?}, turns {}",
        reader!(),
        state!().1.len()
    );
    handle.update(cx, |v, _, cx| v.reader_top(cx)).unwrap();
    wait!(450);
    assert!(reader!().0);
    assert!(!state!().1.iter().any(|(_, m)| m.starts_with("Review 00")));
    shot!("earlier");
    appearance!(true);
    shot!("earlier-dark");
    let y = locate!("Review 08", 0).1;
    let (bx, by) = reader!().2.unwrap();
    t.click(bx, by);
    for _ in 0..85 {
        if reader!().2.is_none() && state!().1.iter().any(|(_, m)| m.starts_with("Review 00")) {
            break;
        }
        wait!(95);
    }
    wait!(400);
    let after = locate!("Review 08", 0).1;
    assert!(
        reader!().2.is_none() && (after - y).abs() <= 1.,
        "earlier cursor should be exhausted with the anchor unchanged {y} -> {after}: {:?}",
        reader!()
    );
    shot!("prepended");
    append_reading(88..90);
    for _ in 0..100 {
        if state!()
            .1
            .last()
            .is_some_and(|(_, m)| m.starts_with("Result 89"))
        {
            break;
        }
        wait!(105);
    }
    wait!(300);
    let log = state!().1;
    // The carried conversation also starts with "Review the window frame.".
    // Check each generated id separately so a duplicate cannot hide a gap.
    for i in 0..90 {
        let kind = if i % 2 == 0 { "Review" } else { "Result" };
        let prefix = format!("{kind} {i:02} · ");
        assert_eq!(
            log.iter().filter(|(_, s)| s.starts_with(&prefix)).count(),
            1,
            "{prefix}"
        );
    }
    assert!(log.last().unwrap().1.starts_with("Result 89"));
    assert!(reader!().0 && (locate!("Review 08", 0).1 - y).abs() <= 1.);
    shot!("reading");
    let active = state!().0.unwrap();
    for key in [other, active] {
        handle
            .update(cx, |v, _, cx| v.reader_switch(key, cx))
            .unwrap();
        wait!(350);
        assert_eq!(state!().0, Some(key));
    }
    for _ in 0..85 {
        if state!()
            .1
            .last()
            .is_some_and(|(_, m)| m.starts_with("Result 89"))
        {
            break;
        }
        wait!(105);
    }
    wait!(450);
    assert_eq!(state!().1, log);
    assert!(
        reader!().0 && (locate!("Review 08", 0).1 - y).abs() <= 1.,
        "restore {:?} vs {y}",
        reader!()
    );
    shot!("bookmark");
    let (x, y) = reader!().3;
    t.click(x, y);
    wait!(495);
    assert!(
        !reader!().0 && reader!().1.abs() <= 2.,
        "jump failed {:?}",
        reader!()
    );
    shot!("latest");
    let subdir = log_path.with_extension("").join("subagents");
    fs::create_dir_all(&subdir).unwrap();
    let child_log = subdir.join("agent-a10.jsonl");
    let child_meta = child_log.with_extension("meta.json");
    let description = "Inspect window chrome";
    let set_meta = |finished: bool| {
        fs::write(&child_meta,json!({"agentType":"Explore","description":description,"model":"Sonnet","finished":finished}).to_string()).unwrap();
    };
    set_meta(false);
    let task="Review the title bar in both appearances.\n1. Check the drag area.\n2. Inspect corners.\n3. Test resizing.\n4. Compare the zoom states.\n5. Check inactive colors.\n6. Confirm that Esc closes the sheet.\n7. Summarize the findings.";
    let child_rows = [
        json!({"type":"user","isSidechain":true,"uuid":"task","message":{"role":"user","content":task}}),
        json!({"type":"assistant","isSidechain":true,"uuid":"child-answer","message":{"id":"child-1","role":"assistant","content":[{"type":"text","text":"I checked the **title bar** in both appearances."},{"type":"tool_use","id":"read-step","name":"Read","input":{"file_path":"src/chrome.rs"}}]}}),
    ];
    fs::write(
        &child_log,
        child_rows
            .iter()
            .map(|r| format!("{r}\n"))
            .collect::<String>(),
    )
    .unwrap();
    fs::write(subdir.join("agent-a12.jsonl"), "").unwrap();
    fs::write(
        subdir.join("agent-a12.meta.json"),
        json!({"parentAgentId":"a10"}).to_string(),
    )
    .unwrap();

    use fugue_protocol::{
        ApiRetry, Background, BgPhase, BgTask, BgTaskKind, BlockActivity, WorkingDetail, WorkingSub,
    };
    let status = |phase: Option<BgPhase>, sub: WorkingSub| {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_millis() as i64;
        let mut a = BlockActivity::idle(now - 65000);
        a.phase = fugue_protocol::Phase::Working;
        a.working = Some(WorkingDetail {
            sub,
            message: String::new(),
            retry: (sub == WorkingSub::ApiRetry).then_some(ApiRetry {
                seconds: 3,
                attempt: 2,
            }),
        });
        a.background = phase.map(|phase| Background {
            phase,
            own_turn_over: phase != BgPhase::Alongside,
            agents: 3,
            shells: 2,
            other: 1,
            tasks: [
                ("a10", description),
                ("a11", "Verify text metrics"),
                ("a12", "Compare all four corners"),
                ("b02", "cargo check"),
                ("b04", "Capture the window"),
                ("x", "Log results"),
            ]
            .into_iter()
            .map(|(id, name)| BgTask {
                id: id.into(),
                title: name.into(),
                kind: match &id[..1] {
                    "a" => BgTaskKind::Agent,
                    "b" => BgTaskKind::Shell,
                    _ => BgTaskKind::Other,
                },
                since_ms: now - 65000,
            })
            .collect(),
        });
        a
    };
    macro_rules! replay {
        ($phase:expr,$sub:expr,$name:literal) => {{
            handle
                .update(cx, |v, _, cx| v.replay_status(status($phase, $sub), cx))
                .unwrap();
            shot!($name);
        }};
    }
    macro_rules! child_state {
        () => {
            handle.update(cx, |v, _, _| v.subagent_sample()).unwrap()
        };
    }
    replay!(None, WorkingSub::Turn, "thinking");
    replay!(None, WorkingSub::ApiRetry, "retry");
    replay!(None, WorkingSub::Compacting, "compact");
    replay!(Some(BgPhase::Alongside), WorkingSub::Turn, "alongside");
    replay!(
        Some(BgPhase::WaitingForAgents),
        WorkingSub::BackgroundOnly,
        "waiting"
    );
    let (x, y) = handle
        .update(cx, |v, _, _| v.first_task())
        .unwrap()
        .unwrap();
    t.send(WM_MOUSEMOVE, x, y, false);
    shot!("waiting-hover");
    let previous = draft!().unwrap().0;
    let typed = fs::read(root.join("typed.txt")).unwrap();
    t.click(x, y);
    for _ in 0..70 {
        if child_state!().1 {
            break;
        }
        wait!(100);
    }
    let s = child_state!();
    assert!(
        s.0 && s.1 && s.2 && s.4 == description && s.5 == 2,
        "subagent at {x} {y}: {s:?}"
    );
    shot!("child");
    sheet_caption(t, cx).await;
    key!("ctrl-w");
    assert!(child_state!().0);
    input!("Must never reach the shell");
    key!("enter");
    assert_eq!(previous, draft!().unwrap().0);
    assert_eq!(typed, fs::read(root.join("typed.txt")).unwrap());
    let (x, y) = handle.update(cx, |v, _, _| v.task_toggle_point()).unwrap();
    t.click(x, y);
    wait!(250);
    assert!(child_state!().3);
    shot!("child-open");
    {
        use std::io::Write;
        let mut file = fs::OpenOptions::new()
            .append(true)
            .open(&child_log)
            .unwrap();
        writeln!(file,"{}",json!({"type":"user","isSidechain":true,"uuid":"follow","message":{"role":"user","content":"What about the inactive window?"}})).unwrap();
        writeln!(file,"{}",json!({"type":"assistant","isSidechain":true,"uuid":"child-last","message":{"id":"child-2","role":"assistant","content":[{"type":"text","text":"The controls desaturate. The drag area stays in the same position."}]}})).unwrap();
    }
    set_meta(true);
    for _ in 0..80 {
        if !child_state!().2 && child_state!().5 == 4 {
            break;
        }
        wait!(100);
    }
    let s = child_state!();
    assert!(s.0 && s.1 && !s.2 && s.3 && s.5 == 4, "updated {s:?}");
    shot!("child-end");
    appearance!(false);
    shot!("child-light");
    key!("escape");
    assert!(!child_state!().0);
    assert_eq!(state!().1, log);
    replay!(
        Some(BgPhase::TurnEnded),
        WorkingSub::BackgroundOnly,
        "background"
    );
    macro_rules! folders {
        ($path:expr) => {
            handle
                .update(cx, |v, _, _| v.sample_folders($path))
                .unwrap()
                .expect("draft folder anchor")
        };
    }
    key!("ctrl-t");
    wait!(450);
    let pending_id = state!().0;
    let (x, y, initial, _) = folders!(false);
    assert!(initial.ends_with("Meridian"), "initial cwd {initial}");
    assert!((300.0..410.0).contains(&y), "headline y={y}");
    shot!("draft");
    input!("Review the changes");
    t.click(x, y);
    wait!(280);
    assert!(folders!(false).3 >= 2);
    shot!("draft-menu");
    key!("escape");
    assert_eq!(folders!(false).2, initial);
    assert_eq!(draft!().unwrap().0, "Review the changes");
    key!("ctrl-shift-m");
    assert!(handle
        .update(cx, |v, w, _| v.model_state(w))
        .unwrap()
        .is_some());
    shot!("draft-model");
    key!("escape");
    appearance!(true);
    shot!("draft-dark");
    let (x, y, _, _) = folders!(true);
    t.click(x, y);
    wait!(280);
    assert!(folders!(true).3 >= 3);
    shot!("draft-recent");
    key!("down");
    key!("enter");
    assert_ne!(folders!(true).2, initial);
    assert_eq!(draft!().unwrap().0, "Review the changes");
    shot!("draft-changed");
    key!("ctrl-shift-n");
    assert_ne!(state!().0, pending_id);
    assert!(draft!().unwrap().0.is_empty());
    key!("ctrl-w");
    assert_eq!(state!().0, pending_id);
    assert_eq!(draft!().unwrap().0, "Review the changes");
    key!("ctrl-w");
    appearance!(false);
    handle
        .update(cx, |v, _, cx| v.reader_switch(other, cx))
        .unwrap();
    wait!(310);
    view.update_in(cx, |v, _, _| {
        let pane = &v.active_session().unwrap().panes[&other];
        assert!(pane.write_input(b"ready\r"));
    })
    .unwrap();
    macro_rules! buffer {
        ($s:expr) => {
            handle.update(cx, |v, _, _| v.buffer_sample($s)).unwrap()
        };
    }
    for _ in 0..55 {
        if buffer!("Meridian workspace ready").is_some() {
            break;
        }
        wait!(95);
    }
    let notes = state!();
    assert_eq!(notes.0, Some(other));
    assert!(notes.5.contains("Meridian workspace ready"), "Notes screen {notes:?}");
    let (x, y, _) = buffer!("Meridian workspace ready")
        .unwrap_or_else(|| panic!("Missing Notes fallback, turns {:?}", notes.1));
    shot!("buffer");
    t.click(x, y);
    wait!(180);
    key!("ctrl-a");
    assert!(buffer!("Meridian")
        .unwrap()
        .2
        .unwrap()
        .contains("workspace ready"));
    shot!("buffer-selected");
    view.update_in(cx, |v, _, _| {
        assert!(v.active_session().unwrap().panes[&other].write_input(b"pending\r"));
    })
    .unwrap();
    for _ in 0..55 {
        if buffer!("Agent log pending").is_some() {
            break;
        }
        wait!(95);
    }
    assert!(state!().5.contains("Agent log pending"));
    assert!(buffer!("Agent log pending").is_some());
    key!("ctrl-j");
    assert!(handle.update(cx, |v, _, _| v.terminal_state()).unwrap().0);
    shot!("buffer-drawer");
    key!("ctrl-j");
    appearance!(true);
    shot!("buffer-dark");
    handle
        .update(cx, |v, _, cx| v.reader_switch(active, cx))
        .unwrap();
    wait!(390);
    key!("ctrl-t");
    wait!(540);
    let pending = state!().0;
    let first_prompt = "Inspect the Meridian workspace";
    input!(first_prompt);
    handle
        .update(cx, |v, _, cx| v.sample_launch(true, cx))
        .unwrap();
    assert_eq!(state!().1, vec![(true, first_prompt.into())]);
    shot!("starting");
    handle
        .update(cx, |v, _, cx| v.sample_launch(false, cx))
        .unwrap();
    assert!(state!().1.is_empty());
    assert_eq!(draft!().unwrap().0, first_prompt);
    shot!("launch-restored");
    key!("enter");
    for _ in 0..110 {
        let current = state!();
        if current.0 != pending
            && current
                .1
                .iter()
                .any(|(_, s)| s.contains("replacement terminal is ready"))
        {
            break;
        }
        wait!(100);
    }
    let (launched, turns, _, _, _, _) = state!();
    eprintln!("Initial delivery: pane {launched:?}, draft {pending:?}, turns {turns:?}");
    assert_ne!(launched, pending);
    assert_eq!(
        turns
            .iter()
            .filter(|(user, s)| *user && s == first_prompt)
            .count(),
        1
    );
    assert!(turns
        .iter()
        .any(|(_, s)| s.contains("replacement terminal is ready")));
    let records = fs::read_to_string(root.join("received.jsonl")).unwrap();
    assert_eq!(
        records
            .lines()
            .filter(|line| serde_json::from_str::<Value>(line).unwrap()["prompt"] == first_prompt)
            .count(),
        1
    );
    shot!("launched");
    opening!();
    handle
        .update(cx, |v, _, cx| v.reader_switch(active, cx))
        .unwrap();
    wait!(525);
    context_checks!();
    eprintln!("Opening passed: cover, delayed spinner, empty and hosted thread, live shell, selection, drawer, restored launch and single delivery");
    eprintln!("Draft passed: centered headline, current folder, recents, host catalog, dismissal, independent session and restored draft");
    eprintln!("Background passed: thinking, retry, compacting, nested agents, read-only task, refresh, Esc and turn ended");
    eprintln!("Paging passed: 80 turn tail, earlier records, stable anchor, detached append, bookmark and jump");
    eprintln!("Selection passed: button-up endpoint, current message, formatted table, list and fence, backwards across rows, context menu, margin and autoscroll");
    eprintln!("Photos passed: real turn_image, single, numbered grid, shared thumbnail, fit, actual size, Esc and backdrop");

    eprintln!("Queue passed: edit restores held draft, two prompt submissions, delayed log delivery without duplicate turns");
    eprintln!("Event rows passed: command, output, notice, error, colored output, selection and theme switch");
    eprintln!("Live handoff passed: private server, catalog, two ConPTY agents, same session, tab order, default title, prompt, retained turns, history and sibling");
    server.stop();
}
