//! Exercise the native Find panel against a simulated Codex server stream.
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
    macro_rules! key {
        ($seq:expr) => {{
            for k in $seq.split_whitespace() {
                cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(), cx))
                    .unwrap();
            }
            wait!(160);
        }};
    }
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    target.send(WM_MOUSEMOVE, 560., 380., false);
    macro_rules! shot {
        ($name:literal) => {{
            wait!(210);
            let hwnd = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("find-history-", $name)) })
                .await;
        }};
    }
    let (pane, mut wire) = TerminalPane::fixture_focus();
    let id = pane.id;
    let (old, active, prefs, copy) = view
        .update_in(cx, |v, w, cx| {
            let session = SessionModel::local_with_pane("Workspace".into(), pane.clone()).unwrap();
            let active = std::mem::replace(&mut v.active_session, session.id);
            let old = std::mem::replace(&mut v.sessions, vec![session]);
            let prefs = v.prefs.clone();
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.language = Language::English;
            v.prefs.motion = Motion::Snappy;
            v.focus_handle.focus(w);
            cx.notify();
            (old, active, prefs, v.fixture_copy.take())
        })
        .unwrap();
    wait!(320);
    let mut first = String::from("\x1b[?1049h\x1b[2J\x1b[HAgent build\r\n");
    for i in 1..=12 {
        first.push_str(&format!("Build {i:02}   completed\r\n"));
    }
    first.push_str("All tasks finished");
    pane.fixture_output(first.as_bytes());
    wait!(530);
    pane.fixture_output(b"\x1b[2J\x1b[HCurrent build 13\r\nRunning tests...");
    wait!(530);
    key!("ctrl-f");
    key!("b u i l d");
    macro_rules! check {
        ($s:expr) => {
            view.update_in(cx, |v, _, _| assert_eq!(v.find_bars[&id].count(), $s))
                .unwrap()
        };
    }
    shot!("mixed");
    check!("1/1 · +13");
    let b = view
        .update_in(cx, |v, _, _| v.find_bars[&id].bounds.get())
        .unwrap();
    let x = f32::from(b.right());
    let y = f32::from(b.bottom()) + 6.;
    key!("enter");
    shot!("context");
    target.send(WM_MOUSEMOVE, x - 23., y + 49., false);
    wait!(810);
    shot!("copy-tip");
    capture_tip_popup(view, cx, "find-history-copy-tip").await;
    view.update_in(cx, |v, _, _| {
        assert_eq!(
            v.tips.visible_control(),
            Some(ChromeControl::Find(id, find::Control::Copy(0)))
        )
    })
    .unwrap();
    target.send(WM_LBUTTONDOWN, x - 23., y + 49., true);
    shot!("copy-held");
    // At the beginning of the list the wheel cannot move the row, but
    // the gesture still cancels a pending copy.
    strip_scroll::wheel(target, x - 23., y + 49., 120);
    shot!("copy-cancelled");
    target.send(WM_LBUTTONUP, x - 23., y + 49., false);
    wait!(120);
    view.update_in(cx, |v, _, _| {
        assert!(v.fixture_copy.is_none());
        assert!(v.chrome_press.is_none());
    }).unwrap();
    target.send(WM_LBUTTONDOWN, x - 23., y + 49., true);
    wait!(100);
    target.send(WM_MOUSEMOVE, x - 176., y + 109., true);
    target.send(WM_LBUTTONUP, x - 176., y + 109., false);
    wait!(120);
    check!("History 1 of 13");
    view.update_in(cx, |v, _, _| assert!(v.fixture_copy.is_none()))
        .unwrap();
    target.click(x - 23., y + 49.);
    shot!("copied");
    view.update_in(cx, |v, _, _| {
        assert_eq!(
            v.fixture_copy.as_deref(),
            Some("Build 11   completed\nBuild 12   completed\nAll tasks finished")
        )
    })
    .unwrap();
    check!("History 1 of 13");
    target.send(WM_MOUSEMOVE, x - 20., y + 14., false);
    target.send(WM_LBUTTONDOWN, x - 20., y + 14., true);
    shot!("collapse-held");
    target.send(WM_LBUTTONUP, x - 20., y + 14., false);
    wait!(110);
    pane.fixture_peer_size(102, 24);
    shot!("collapsed");
    check!("History 1 of 13");
    target.click(x - 20., y + 14.);
    wait!(230);
    pane.select_cells((0, 0), (6, 0));
    let selection = pane.selected_text().unwrap();
    target.click(x - 46., y + 14.);
    wait!(140);
    pane.expect_input(&mut wire, &[b"\x1b[5~"]);
    assert_eq!(pane.selected_text(), Some(selection));
    *pane.selection.lock().unwrap() = None;
    target.send(WM_MOUSEMOVE, 560., 380., false);
    // Interrupt the glide to the oldest match. Manual scrolling wins;
    // keyboard selection remains at the last result until the next key.
    target.send(WM_MOUSEMOVE, x - 150., y + 70., false);
    wait!(70);
    for _ in 0..2 {
        cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("shift-enter").unwrap(), cx))
            .unwrap();
    }
    wait!(44);
    strip_scroll::wheel(target, x - 150., y + 70., 2400);
    shot!("interrupted");
    check!("History 13 of 13");
    key!("enter enter");
    check!("History 1 of 13");
    eprintln!("History wheel interrupted result centering and cancelled a copy press");
    key!("shift-enter shift-enter");
    shot!("last");
    check!("History 13 of 13");
    key!("enter");
    check!("1/1 · +13");
    key!("enter");
    check!("History 1 of 13");
    wait!(180);
    target.click(x - 176., y + 109.);
    shot!("clicked");
    check!("History 2 of 13");
    pane.fixture_peer_size(98, 24);
    pane.fixture_peer_size(100, 24);
    wait!(230);
    check!("History 2 of 13");
    key!("ctrl-f");
    check!("1/1 · +13");
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = true;
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.motion = Motion::Off;
        cx.notify();
    })
    .unwrap();
    key!("ctrl-f c o m p l e t e d");
    shot!("only-zh");
    check!("History 1 of 12");
    key!("shift-enter");
    shot!("wrap-zh");
    check!("History 12 of 12");
    key!("ctrl-f");
    check!("History 1 of 12");
    // Scroll one line at a time out of a live TUI, including a decomposed
    // accent. Selection stays on the same row as newer hits arrive.
    pane.fixture_output("\x1b[2J\x1b[HFirst Cafe\u{301}\r\nSecond Café".as_bytes());
    wait!(465);
    key!("ctrl-f");
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "café", w, cx))
        .unwrap();
    shot!("unicode-live");
    check!("Match 1 of 2");
    pane.fixture_output("\x1b[2J\x1b[HSecond Café\r\nThird Café".as_bytes());
    wait!(500);
    check!("1/2 · +1");
    key!("enter enter");
    check!("History 1 of 1");
    target.click(x - 23., y + 49.);
    wait!(90);
    view.update_in(cx, |v, _, _| {
        assert!(v
            .fixture_copy
            .as_deref()
            .unwrap()
            .contains("First Cafe\u{301}"));
    })
    .unwrap();
    // A repaint inserts a different match directly under a held Copy button.
    target.send(WM_LBUTTONDOWN, x - 23., y + 49., true);
    wait!(85);
    view.update_in(cx, |v, _, _| {
        assert_eq!(
            v.chrome_press,
            Some(ChromeControl::Find(id, find::Control::Copy(0)))
        )
    })
    .unwrap();
    pane.fixture_output("\x1b[2J\x1b[HThird Café\r\nRunning".as_bytes());
    wait!(460);
    view.update_in(cx, |v, _, _| assert!(v.chrome_press.is_none()))
        .unwrap();
    target.send(WM_LBUTTONUP, x - 23., y + 49., false);
    wait!(80);
    view.update_in(cx, |v, _, _| {
        assert!(v
            .fixture_copy
            .as_deref()
            .unwrap()
            .contains("First Cafe\u{301}"))
    })
    .unwrap();
    shot!("unicode-moved");
    check!("History 1 of 2");
    view.update_in(cx, |v, _, _| {
        let history = &v.find_bars[&id].search.history;
        assert_eq!(&*history.hits[history.selected.unwrap()].text, "Second Café");
        assert_eq!(&*history.hits[1].text, "First Cafe\u{301}");
    })
    .unwrap();
    key!("enter");
    check!("History 2 of 2");
    pane.fixture_output(b"\x1b[2J\x1b[HLive 00");
    wait!(465);
    pane.fixture_output(b"\x1b[2J\x1b[HLive 01 Live 02 Live 03");
    wait!(465);
    key!("ctrl-f l i v e");
    check!("1/3 · +1");
    key!("enter");
    check!("2/3 · +1");
    target.click(x - 176., y + 49.);
    shot!("anchor-click");
    check!("History 1 of 1");
    key!("shift-enter");
    shot!("anchor-back");
    check!("2/3 · +1");
    target.click(x - 176., y + 49.);
    wait!(135);
    key!("enter");
    shot!("anchor-forward");
    check!("3/3 · +1");
    eprintln!("Clicked history restored the middle live selection and advanced from it");
    key!("ctrl-f c o m p l e t e d");
    pane.fixture_output(b"\x1b[?1049l");
    wait!(410);
    shot!("exit");
    check!("No matches");
    pane.fixture_output(
        concat!(
            "\x1b[2J\x1b[H01 | re\u{301}sume\u{301} | x\u{301} | end\r\n",
            "02 | résumé | x\u{301} | end\r\n",
            "03 | resume | x | end\r\n"
        )
        .as_bytes(),
    );
    shot!("clusters");
    key!("escape k");
    pane.expect_input(&mut wire, &[b"k"]);
    view.update_in(cx, |v, w, cx| {
        assert!(v.find_bars.is_empty());
        v.sessions = old;
        v.active_session = active;
        v.prefs = prefs;
        v.fixture_copy = copy;
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    eprintln!("Alternate screen history, keyboard ring, row click, copy, collapse, native paging, Chinese and focus passed");
}
