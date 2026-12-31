//! Drives this window's registered OLE target without touching the desktop
//! cursor or the system clipboard.
use super::*;
use windows::Win32::{
    Foundation::{HWND, POINT, POINTL},
    Graphics::Gdi::ClientToScreen,
    System::{
        Com::{IDataObject, STGMEDIUM, STGMEDIUM_0, TYMED_HGLOBAL},
        Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE},
        Ole::{
            IDropTarget, CF_HDROP, CF_UNICODETEXT, DROPEFFECT, DROPEFFECT_COPY, DROPEFFECT_MOVE,
            DROPEFFECT_NONE,
        },
    },
    UI::Shell::SHCreateDataObject,
};

fn put(data: &IDataObject, format: u16, bytes: &[u8]) {
    unsafe {
        let h = GlobalAlloc(GMEM_MOVEABLE, bytes.len()).unwrap();
        let ptr = GlobalLock(h).cast::<u8>();
        assert!(!ptr.is_null());
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), ptr, bytes.len());
        let _ = GlobalUnlock(h);
        let medium = STGMEDIUM {
            tymed: TYMED_HGLOBAL.0 as u32,
            u: STGMEDIUM_0 { hGlobal: h },
            ..Default::default()
        };
        data.SetData(&paste_ui::drop_target::descriptor(format), &medium, true)
            .unwrap();
    }
}

fn wide(s: &str) -> Vec<u8> {
    s.encode_utf16()
        .chain([0])
        .flat_map(u16::to_le_bytes)
        .collect()
}

fn payload(text: &str, files: bool) -> IDataObject {
    let data: IDataObject = unsafe { SHCreateDataObject(None, None, None) }.unwrap();
    put(&data, CF_UNICODETEXT.0, &wide(text));
    if files {
        let mut bytes = vec![0; 20];
        bytes[0] = 20;
        bytes[16] = 1;
        bytes.extend(wide(r"C:\test files\O'Brien"));
        bytes.extend(wide(r"C:\Fugue\notes.txt"));
        bytes.extend([0, 0]);
        put(&data, CF_HDROP.0, &bytes);
    }
    data
}

struct Probe {
    receiver: IDropTarget,
    hwnd: isize,
    scale: f32,
}
impl Probe {
    fn position(&self, x: f32, y: f32) -> POINTL {
        let mut p = POINT {
            x: (x * self.scale).round() as i32,
            y: (y * self.scale).round() as i32,
        };
        assert!(unsafe { ClientToScreen(HWND(self.hwnd as _), &mut p) }.as_bool());
        POINTL { x: p.x, y: p.y }
    }
    fn reject(&self, data: &IDataObject, p: POINTL) {
        assert_eq!(
            self.enter(data, p, DROPEFFECT_COPY),
            DROPEFFECT_NONE,
            "unexpected drop feedback at ({}, {})",
            p.x,
            p.y
        );
        assert_eq!(self.submit(data, p), DROPEFFECT_NONE);
    }
    fn enter(&self, data: &IDataObject, p: POINTL, mut effect: DROPEFFECT) -> DROPEFFECT {
        unsafe {
            self.receiver
                .DragEnter(data, Default::default(), p, &mut effect)
                .unwrap();
        }
        effect
    }
    fn submit(&self, data: &IDataObject, p: POINTL) -> DROPEFFECT {
        let mut effect = DROPEFFECT_COPY;
        unsafe {
            self.receiver
                .Drop(data, Default::default(), p, &mut effect)
                .unwrap();
        }
        effect
    }
    fn over(&self, p: POINTL) -> DROPEFFECT {
        let mut effect = DROPEFFECT_COPY;
        unsafe {
            self.receiver
                .DragOver(Default::default(), p, &mut effect)
                .unwrap();
        }
        effect
    }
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
    wait!(600);
    let (probe, left, right) = view
        .update_in(cx, |v, w, cx| {
            v.prefs.confirm_unsafe_paste = true;
            v.prefs.language = Language::English;
            v.prefs.dark_mode = false;
            v.prefs.tab_style = TabStyle::Above;
            v.fixture_copy = Some("unchanged".into());
            v.active_session_mut().unwrap().new_tab_at(None).unwrap();
            let left = v.focused_pane().unwrap();
            v.active_session_mut()
                .unwrap()
                .split_focused(SplitAxis::Columns)
                .unwrap();
            let right = v.focused_pane().unwrap();
            assert_ne!(left.id, right.id);
            cx.notify();
            (
                Probe {
                    receiver: v
                        .native_drop
                        .target
                        .clone()
                        .expect("registered OLE receiver"),
                    hwnd: own_handle(w),
                    scale: w.scale_factor(),
                },
                left,
                right,
            )
        })
        .unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(360);
            let hwnd = probe.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("drop-", $name)) })
                .await;
        }};
    }
    wait!(1300);
    let (l, r) = view
        .update_in(cx, |v, _, _| {
            let pos = |id| {
                let m = *v.pane_metrics[&id].lock().unwrap();
                probe.position(m.origin_x + 100., m.origin_y + 110.)
            };
            (pos(left.id), pos(right.id))
        })
        .unwrap();
    let title = probe.position(90., 15.);
    let words = payload("fugue-drop-文字", false);
    assert_eq!(probe.enter(&words, l, DROPEFFECT_MOVE), DROPEFFECT_NONE);
    unsafe {
        probe.receiver.DragLeave().unwrap();
    }
    assert_eq!(probe.enter(&words, title, DROPEFFECT_COPY), DROPEFFECT_NONE);
    assert_eq!(probe.over(l), DROPEFFECT_COPY);
    unsafe {
        probe.receiver.DragLeave().unwrap();
    }
    assert_eq!(
        view.update_in(cx, |v, _, _| v.focused_pane().unwrap().id)
            .unwrap(),
        right.id
    );
    shot!("before");
    assert_eq!(probe.enter(&words, r, DROPEFFECT_COPY), DROPEFFECT_COPY);
    assert_eq!(probe.over(l), DROPEFFECT_COPY);
    assert_eq!(probe.submit(&words, l), DROPEFFECT_COPY);
    shot!("text");
    assert_eq!(left.search("fugue-drop-").total(), 1);
    assert_eq!(right.search("fugue-drop-").total(), 0);
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.focused_pane().unwrap().id, left.id);
        v.open_find(left.id, w);
        cx.notify();
    })
    .unwrap();
    shot!("find");
    let bar = view
        .update_in(cx, |v, _, _| v.find_bars[&left.id].bounds.get())
        .unwrap();
    assert!(f32::from(bar.size.width) > 100.);
    let search = probe.position(f32::from(bar.left()) + 44., f32::from(bar.top()) + 10.);
    assert_eq!(
        probe.enter(&words, search, DROPEFFECT_COPY),
        DROPEFFECT_NONE
    );
    assert_eq!(probe.submit(&words, search), DROPEFFECT_NONE);
    view.update_in(cx, |v, _, cx| {
        v.close_find(left.id);
        cx.notify();
    })
    .unwrap();
    wait!(300);
    let multiline = payload("first dropped line\r\nsecond dropped line", false);
    assert_eq!(probe.enter(&multiline, l, DROPEFFECT_COPY), DROPEFFECT_COPY);
    assert_eq!(probe.submit(&multiline, r), DROPEFFECT_COPY);
    shot!("review");
    view.update_in(cx, |v, _, _| {
        assert!(v.paste_prompt.is_some());
        assert_eq!(v.focused_pane().unwrap().id, right.id);
    })
    .unwrap();
    assert_eq!(probe.enter(&words, l, DROPEFFECT_COPY), DROPEFFECT_NONE);
    assert_eq!(probe.submit(&words, l), DROPEFFECT_NONE);
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx))
        .unwrap();
    shot!("cancel");
    assert_eq!(right.search("first dropped").total(), 0);
    let files = payload("wrong-format", true);
    assert_eq!(probe.enter(&files, r, DROPEFFECT_COPY), DROPEFFECT_COPY);
    assert_eq!(probe.submit(&files, r), DROPEFFECT_COPY);
    shot!("files");
    assert_eq!(right.search("wrong-format").total(), 0);
    assert_eq!(right.search("test files").total(), 1);
    assert_eq!(right.search("notes.txt").total(), 1);
    assert_eq!(left.search("fugue-drop-").total(), 1);
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.fixture_copy.as_deref(), Some("unchanged"));
        assert!(!v.native_drop.active() && v.paste_prompt.is_none());
    })
    .unwrap();
    // The secondary Settings window makes the terminal inactive. Ask OLE to
    // deliver to the terminal as it would from another foreground app.
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::OpenSettings, w, cx);
        cx.notify();
    })
    .unwrap();
    for _ in 0..35 {
        if view
            .update_in(cx, |v, w, _| {
                v.settings_window.is_some() && !w.is_window_active()
            })
            .unwrap()
        {
            break;
        }
        wait!(80);
    }
    assert!(!cx.update(|w, _| w.is_window_active()).unwrap());
    let background = payload(" deferred-input", false);
    assert_eq!(
        probe.enter(&background, l, DROPEFFECT_COPY),
        DROPEFFECT_COPY
    );
    assert_eq!(probe.submit(&background, l), DROPEFFECT_COPY);
    for _ in 0..25 {
        if left.search("deferred-input").total() > 0 {
            break;
        }
        wait!(75);
    }
    assert_eq!(left.search("deferred-input").total(), 1);
    assert_eq!(right.search("deferred-input").total(), 0);
    assert!(cx.update(|w, _| w.is_window_active()).unwrap());
    shot!("activated");
    let blocked = payload("blocked-text", false);
    let gutter = view
        .update_in(cx, |v, w, cx| {
            let a = v.pane_drag.cards.frame(left.id).unwrap();
            let b = v.pane_drag.cards.frame(right.id).unwrap();
            let gutter = probe.position((f32::from(a.right()) + f32::from(b.left())) * 0.5, 330.);
            v.prefs.motion = Motion::Snappy;
            v.execute_command(AppCommand::ToggleFloating, w, cx);
            cx.notify();
            gutter
        })
        .unwrap();
    shot!("floating");
    let (face, header, edge) = view
        .update_in(cx, |v, _, _| {
            let tab = v.active_session().unwrap().active_tab().unwrap();
            assert_eq!(tab.floating.len(), 1);
            let card = v.pane_drag.cards.frame(left.id).expect("floating card");
            assert!(
                f32::from(card.top()) > 60.,
                "floating layout did not render"
            );
            let x = f32::from(card.center().x);
            let y = f32::from(card.center().y);
            (
                probe.position(x, y),
                probe.position(x, f32::from(card.top()) + 15.),
                probe.position(f32::from(card.right()) + 2., y),
            )
        })
        .unwrap();
    probe.reject(&blocked, header);
    probe.reject(&files, edge);
    // Keep the drag alive while the underlying pane gets exposed.
    let exposed = payload(" exposed-target", false);
    assert_eq!(
        probe.enter(&exposed, face, DROPEFFECT_COPY),
        DROPEFFECT_COPY
    );
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::MinimizeFloating, w, cx);
        cx.notify();
    })
    .unwrap();
    // The exposed terminal must accept input before the animation tail
    // expires. The outgoing snapshot is visual only.
    shot!("minimized");
    let restore = view
        .update_in(cx, |v, w, _| {
            let tab = v.active_session().unwrap().active_tab().unwrap();
            assert!(tab.floating[0].minimized);
            assert_eq!(v.focused_pane().unwrap().id, right.id);
            let pad = v.prefs.pane_style.gap_px();
            probe.position(
                f32::from(w.viewport_size().width) - pad - 100.,
                f32::from(w.viewport_size().height) - pad - 27.,
            )
        })
        .unwrap();
    assert_eq!(probe.over(restore), DROPEFFECT_NONE);
    assert_eq!(probe.over(face), DROPEFFECT_COPY);
    assert_eq!(probe.submit(&exposed, face), DROPEFFECT_COPY);
    probe.reject(&files, restore);
    shot!("exposed");
    assert_eq!(right.search("exposed-target").total(), 1);
    assert_eq!(left.search("exposed-target").total(), 0);
    view.update_in(cx, |v, w, cx| {
        let id = v.active_session().unwrap().active_tab().unwrap().floating[0]
            .id
            .clone();
        v.restore_floating(&id, w, cx);
    })
    .unwrap();
    wait!(460);
    let front = payload(" floating-target", false);
    assert_eq!(probe.enter(&front, face, DROPEFFECT_COPY), DROPEFFECT_COPY);
    assert_eq!(probe.submit(&front, face), DROPEFFECT_COPY);
    shot!("restored");
    assert_eq!(left.search("floating-target").total(), 1);
    assert_eq!(right.search("floating-target").total(), 0);
    for pane in [&left, &right] {
        assert_eq!(pane.search("blocked-text").total(), 0);
    }
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::ToggleFloating, w, cx);
        cx.notify();
    })
    .unwrap();
    wait!(460);
    probe.reject(&blocked, gutter);
    // An alternate-screen snapshot produces a real Find history list.
    let (pane, _wire) = TerminalPane::fixture_focus();
    let id = pane.id;
    view.update_in(cx, |v, _, cx| {
        let session = SessionModel::local_with_pane("Workspace".into(), pane.clone()).unwrap();
        v.active_session = session.id;
        v.sessions.push(session);
        cx.notify();
    })
    .unwrap();
    wait!(350);
    pane.fixture_output(
        b"\x1b[?1049h\x1b[2J\x1b[HBuild 01 completed\r\nBuild 02 completed\r\nFinished",
    );
    wait!(530);
    pane.fixture_output(b"\x1b[2J\x1b[HCurrent build 03\r\nRunning tests...");
    wait!(530);
    view.update_in(cx, |v, w, cx| {
        v.open_find(id, w);
        cx.notify();
    })
    .unwrap();
    wait!(160);
    for k in ["b", "u", "i", "l", "d"] {
        cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(), cx))
            .unwrap();
    }
    shot!("history");
    let bar = view
        .update_in(cx, |v, _, _| {
            let b = &v.find_bars[&id];
            assert!(!b.search.history.hits.is_empty());
            b.bounds.get()
        })
        .unwrap();
    let x = f32::from(bar.right());
    let y = f32::from(bar.bottom()) + 6.;
    let row = probe.position(x - 150., y + 48.);
    let disclosure = probe.position(x - 20., y + 14.);
    probe.reject(&blocked, disclosure);
    probe.reject(&files, row);
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    target.click(x - 20., y + 14.);
    shot!("collapsed");
    probe.reject(&blocked, disclosure);
    assert_eq!(probe.enter(&blocked, row, DROPEFFECT_COPY), DROPEFFECT_COPY);
    unsafe {
        probe.receiver.DragLeave().unwrap();
    }
    assert_eq!(pane.search("blocked-text").total(), 0);
    eprintln!("Shielding passed: divider, floating title, resize grip, restore button, retarget after minimize, history list and collapse");
    eprintln!("Native drop passed: text, split target, move denied, leave, Find, modal, CRLF review, cancel, file priority");
}

pub(super) async fn verify_composer(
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
    wait!(480);
    view.update_in(cx, |v, w, cx| {
        v.prefs.follow_system = false;
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = false;
        deck::show(w, cx);
    })
    .unwrap();
    wait!(720);
    let handle = cx
        .update(|_, cx| deck::handle(cx).expect("Agents"))
        .unwrap();
    let probe = handle
        .update(cx, |v, w, cx| {
            v.drop_test_tab(false, cx);
            Probe {
                receiver: v.drop_site().target.clone().unwrap(),
                hwnd: own_handle(w),
                scale: w.scale_factor(),
            }
        })
        .unwrap();
    macro_rules! shot {
        ($name:literal) => {{
            wait!(360);
            let hwnd = probe.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("card-", $name)) })
                .await;
        }};
    }
    macro_rules! region {
        ($editor:expr) => {
            handle
                .update(cx, |v, _, _| v.drop_site().composer_bounds($editor))
                .unwrap()
        };
    }
    macro_rules! state {
        () => {
            handle
                .update(cx, |v, _, _| {
                    (v.draft_state().unwrap().0, v.chip_info().0, v.drop_status())
                })
                .unwrap()
        };
    }
    let words = payload("构建说明", false);
    let files = payload("wrong-flavor", true);
    shot!("empty");
    let card = region!(false);
    let editor = region!(true);
    let x = f32::from(card.center().x);
    let below = probe.position(x, f32::from(card.bottom()) + 14.);
    let above = probe.position(x, f32::from(card.top()) - 21.);
    let tools = probe.position(f32::from(card.left()) + 19., f32::from(card.bottom()) - 19.);
    let field = probe.position(x, f32::from(editor.center().y));
    probe.reject(&files, above);
    probe.reject(&files, below);
    probe.reject(&words, tools);
    assert_eq!(probe.enter(&files, tools, DROPEFFECT_COPY), DROPEFFECT_COPY);
    shot!("hover");
    assert_eq!(state!(), (String::new(), 0, (true, 0)));
    assert_eq!(probe.over(field), DROPEFFECT_COPY);
    assert_eq!(probe.over(above), DROPEFFECT_NONE);
    assert_eq!(state!(), (String::new(), 0, (false, 0)));
    assert_eq!(probe.over(field), DROPEFFECT_COPY);
    unsafe {
        probe.receiver.DragLeave().unwrap();
    }
    shot!("leave");
    assert_eq!(state!(), (String::new(), 0, (false, 0)));
    assert_eq!(probe.enter(&words, field, DROPEFFECT_COPY), DROPEFFECT_COPY);
    assert_eq!(probe.submit(&words, field), DROPEFFECT_COPY);
    wait!(230);
    let prefix = payload("Fugue ", false);
    let start = probe.position(f32::from(editor.left()) + 15., f32::from(editor.top()) + 8.);
    assert_eq!(
        probe.enter(&prefix, start, DROPEFFECT_COPY),
        DROPEFFECT_COPY
    );
    assert_eq!(probe.submit(&prefix, start), DROPEFFECT_COPY);
    shot!("text");
    assert_eq!(state!(), ("Fugue 构建说明".to_owned(), 0, (false, 0)));
    assert_eq!(probe.enter(&files, field, DROPEFFECT_COPY), DROPEFFECT_COPY);
    assert_eq!(probe.submit(&files, tools), DROPEFFECT_COPY);
    shot!("files");
    assert_eq!(state!(), ("Fugue 构建说明".to_owned(), 2, (false, 0)));
    let b = region!(false);
    let chips = probe.position(f32::from(b.left()) + 50., f32::from(b.top()) + 16.);
    assert_eq!(probe.enter(&files, chips, DROPEFFECT_COPY), DROPEFFECT_COPY);
    assert_eq!(probe.submit(&files, chips), DROPEFFECT_COPY);
    assert_eq!(state!().1, 2);
    // PNG bytes with an alternate Unicode label. No clipboard or disk file.
    let png = payload("not a path", false);
    let mut bytes = Vec::new();
    let image = image::RgbaImage::from_fn(70, 44, |x, y| {
        image::Rgba(if y + x / 4 > 33 {
            [27, 92, 181, 255]
        } else {
            [103, 201, 243, 255]
        })
    });
    image
        .write_to(
            &mut std::io::Cursor::new(&mut bytes),
            image::ImageFormat::Png,
        )
        .unwrap();
    let id = unsafe {
        windows::Win32::System::DataExchange::RegisterClipboardFormatW(windows::core::w!("PNG"))
    };
    put(&png, id as u16, &bytes);
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::English;
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    wait!(500);
    assert_eq!(probe.enter(&png, chips, DROPEFFECT_COPY), DROPEFFECT_COPY);
    shot!("image-hover");
    assert_eq!(state!().2, (true, 0));
    assert_eq!(probe.submit(&png, chips), DROPEFFECT_COPY);
    for _ in 0..30 {
        if state!().2 .1 == 1 {
            break;
        }
        wait!(60);
    }
    shot!("image");
    assert_eq!(state!(), ("Fugue 构建说明".to_owned(), 3, (false, 1)));

    // Keep the same OLE drag active across a tab change. Only the current
    // editor can receive the release. This tab has no live server.
    assert_eq!(probe.enter(&files, chips, DROPEFFECT_COPY), DROPEFFECT_COPY);
    handle
        .update(cx, |v, _, cx| v.drop_test_tab(true, cx))
        .unwrap();
    wait!(450);
    let b = region!(false);
    let remote = probe.position(f32::from(b.center().x), f32::from(b.bottom()) - 15.);
    assert_eq!(probe.over(remote), DROPEFFECT_COPY);
    assert_eq!(probe.submit(&files, remote), DROPEFFECT_COPY);
    shot!("remote");
    assert_eq!(
        state!(),
        (
            "C:\\test files\\O'Brien\nC:\\Fugue\\notes.txt".to_owned(),
            0,
            (false, 0)
        )
    );
    let remote = region!(true).center();
    let remote = probe.position(f32::from(remote.x), f32::from(remote.y));
    assert_eq!(probe.enter(&png, remote, DROPEFFECT_COPY), DROPEFFECT_COPY);
    assert_eq!(probe.submit(&png, remote), DROPEFFECT_NONE);
    assert_eq!(state!().1, 0);
    handle.update(cx, |v, _, cx| v.close_drop_tab(cx)).unwrap();
    wait!(380);
    assert_eq!(state!(), ("Fugue 构建说明".to_owned(), 3, (false, 1)));
    shot!("return");
    eprintln!("Composer drop passed: full card, editor point, exit, light/dark, file priority, dedup, PNG, remote path fallback and draft return");
}
