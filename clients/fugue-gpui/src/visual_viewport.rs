//! Use the actual server session torn off in the window test. A second
//! client can append PTY bytes without moving the first client's viewport.
use super::*;

fn top(pane: &TerminalPane) -> String {
    let (rows, ..) = pane.snapshot_lines(
        crate::theme::FugueTheme::default_light(),
        Default::default(),
    );
    rows[0]
        .cells
        .iter()
        .map(|cell| cell.ch)
        .collect::<String>()
        .trim_end()
        .to_owned()
}

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    source: &TerminalPane,
    mirror: &TerminalPane,
    window: gpui::WindowHandle<FugueWorkspace>,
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
        ($expr:expr) => {{
            let started = std::time::Instant::now();
            while !$expr {
                assert!(
                    started.elapsed() < Duration::from_secs(8),
                    "Timeout at {}: source {:?}, mirror {:?}, first {:?}",
                    stringify!($expr),
                    source.history(),
                    mirror.history(),
                    top(mirror)
                );
                wait!(85);
            }
        }};
    }
    macro_rules! shot {
        ($hwnd:expr,$name:literal) => {{
            wait!(250);
            let hwnd = $hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("mirror-history-", $name)) })
                .await;
        }};
    }

    let primary = cx.update(|w, _| own_handle(w)).unwrap();
    let other = window.update(cx, |_, w, _| own_handle(w)).unwrap();
    source.write_input(b"1..170 | ForEach-Object { 'build-{0:D3} https://example.test/run/{0}' -f $_ }; echo done-$((17*10))\r");
    until!(
        source.search("done-170").total() > 0 && source.history().range > source.history().visible
    );
    wait!(400);
    assert_eq!(mirror.history().offset, 0);
    window
        .update(cx, |v, w, _| v.focus_handle.focus(w))
        .unwrap();
    gpui::AnyWindowHandle::from(window)
        .update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse("shift-pageup").unwrap(), cx);
        })
        .unwrap();
    until!(mirror.history().offset > 0);
    assert_eq!(source.history().offset, 0);
    let before = mirror.history();
    let first = top(mirror);
    assert!(first.starts_with("build-"), "first row {first:?}");
    let link = mirror.link_at((18, 0)).unwrap();
    assert!(link.starts_with("https://example.test/run/"));
    mirror.select_cells((0, 0), (8, 0));
    let selected = mirror.selected_text().unwrap();
    assert_eq!(&first[..9], selected);
    window.update(cx, |_, _, cx| cx.notify()).unwrap();
    shot!(other, "before");
    source.write_input(b"171..214 | ForEach-Object { 'build-{0:D3} https://example.test/run/{0}' -f $_ }; echo done-$((107*2))\r");
    until!(source.search("done-214").total() > 0);
    wait!(300);
    let after = mirror.history();
    assert!(after.range >= before.range + 44);
    assert_eq!(after.range - after.offset, before.range - before.offset);
    assert_eq!(top(mirror), first);
    assert_eq!(mirror.selected_text(), Some(selected));
    assert_eq!(mirror.link_at((18, 0)), Some(link));
    assert_eq!(source.history().offset, 0);
    assert_ne!(top(source), first);
    shot!(other, "after");
    shot!(primary, "live");
    mirror.write_input(b"echo resume-$((7*13))\r");
    until!(source.search("resume-91").total() > 0);
    assert!(mirror.selected_text().is_none());
    assert_eq!(mirror.history().offset, 0);
    assert_eq!(top(mirror), top(source));
    shot!(other, "resumed");

    // Measure an inactive window without disturbing the active mirror. On
    // activation immediately submit a command, without waiting for a paint.
    use windows_sys::Win32::UI::{
        Input::KeyboardAndMouse::{SetActiveWindow, VK_RETURN},
        WindowsAndMessaging::{
            GetWindowRect, SetWindowPos, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOZORDER, WM_KEYDOWN,
            WM_KEYUP,
        },
    };
    let activate_and_submit = |hwnd: isize| unsafe {
        SetActiveWindow(hwnd as _);
        let down = 1 | (0x1c << 16);
        assert_ne!(
            PostMessageW(hwnd as _, WM_KEYDOWN, VK_RETURN.into(), down),
            0
        );
        assert_ne!(
            PostMessageW(hwnd as _, WM_KEYUP, VK_RETURN.into(), down | (3 << 30)),
            0
        );
    };
    let mut outer: RECT = unsafe { std::mem::zeroed() };
    assert_ne!(unsafe { GetWindowRect(primary as _, &mut outer) }, 0);
    let height = outer.bottom - outer.top;
    let set_height = |height| unsafe {
        assert_ne!(
            SetWindowPos(
                primary as _,
                std::ptr::null_mut(),
                0,
                0,
                outer.right - outer.left,
                height,
                SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOZORDER
            ),
            0
        );
    };
    let metrics = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| *v.pane_metrics[&source.id].lock().unwrap())
            .unwrap()
    };
    let tall_target = window.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    tile_roundtrip::activate(tall_target, cx).await;
    let grid_rows = || {
        source
            .snapshot_lines(
                crate::theme::FugueTheme::default_light(),
                Default::default(),
            )
            .4
    };
    let tall = grid_rows();
    let short_height = (485. * tall_target.scale).round() as i32;
    assert!(height > short_height);
    set_height(short_height);
    until!(metrics(cx).rows < tall && metrics(cx).first_row > 0);
    wait!(320);
    assert_eq!(grid_rows(), tall);
    let short = metrics(cx).rows;
    assert_eq!(short + metrics(cx).first_row, tall);
    mirror.write_input(b"'short-grid-' + [Console]::WindowHeight");
    until!(source.search("short-grid-").total() > 0);
    shot!(primary, "pinned");
    activate_and_submit(primary);
    until!(grid_rows() == short && metrics(cx).first_row == 0);
    until!(source.search(&format!("short-grid-{short}")).total() > 0);
    shot!(primary, "short");
    source.write_input(b"'tall-grid-' + [Console]::WindowHeight");
    until!(mirror.search("tall-grid-").total() > 0);
    activate_and_submit(other);
    until!(grid_rows() == tall && metrics(cx).first_row + short == tall);
    until!(mirror.search(&format!("tall-grid-{tall}")).total() > 0);
    shot!(other, "tall");
    set_height(height);
    until!(metrics(cx).rows > short);
    eprintln!(
        "Mirror height on first Return: {tall} -> {short} -> {tall}, first row {}",
        tall - short
    );
    eprintln!(
        "Mirror history pinned {first} across {} rows, input restored live output",
        after.range - before.range
    );
}
