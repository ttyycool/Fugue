//! Drive the real GPUI window and swap chain through Windows DPI messages.
//! A synthetic suggested rectangle is local to this disposable HWND. No
//! monitor settings or physical mouse input are changed.
use super::*;

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    target: LightTarget,
    pane: &Arc<TerminalPane>,
    wire: &mut tokio::io::DuplexStream,
    cx: &mut gpui::AsyncWindowContext,
) {
    use windows_sys::Win32::UI::WindowsAndMessaging::{GetWindowRect, WM_DPICHANGED};
    let hwnd = target.hwnd;
    let mut outer: RECT = unsafe { std::mem::zeroed() };
    let mut client: RECT = unsafe { std::mem::zeroed() };
    unsafe {
        assert_ne!(GetWindowRect(hwnd as _, &mut outer), 0);
        assert_ne!(GetClientRect(hwnd as _, &mut client), 0);
    }
    let extra_w = outer.right - outer.left - client.right;
    let extra_h = outer.bottom - outer.top - client.bottom;
    let executor = cx.background_executor().clone();
    let wait = |ms| executor.timer(Duration::from_millis(ms));
    let old_motion = view
        .update_in(cx, |v, _, cx| {
            let motion = v.prefs.motion;
            v.prefs.motion = Motion::Natural;
            v.prefs.cursor_shaders = true;
            v.prefs.cursor_effect = crate::cursor_effect::Effect::Rainbow;
            cx.notify();
            motion
        })
        .unwrap();
    pane.fixture_output(b"\x1b[?12l\x1b[2 q\x1b[?1000h\x1b[?1006h\x1b]12;#00ff00\x07");
    wait(250).await;
    pane.expect_input(wire, &[]);
    for (dpi, name) in [
        (120, "cursor-dpi-125"),
        (144, "cursor-dpi-150"),
        (192, "cursor-dpi-200"),
        (96, "cursor-dpi-100"),
        ((target.scale * 96.).round() as i32, ""),
    ] {
        let scale = dpi as f32 / 96.;
        let suggested = if name.is_empty() {
            outer
        } else {
            RECT {
                left: 16,
                top: 16,
                right: 16 + 896 * dpi / 96 + extra_w,
                bottom: 16 + 480 * dpi / 96 + extra_h,
            }
        };
        // The RECT must stay valid for the entire synchronous call.
        executor
            .spawn(async move {
                let value = dpi as usize;
                unsafe {
                    SendMessageW(
                        hwnd as _,
                        WM_DPICHANGED,
                        value | (value << 16),
                        std::ptr::from_ref(&suggested) as isize,
                    );
                }
            })
            .await;
        wait(450).await;
        let t = view
            .update_in(cx, |v, w, _| {
                assert_eq!(w.scale_factor(), scale);
                assert!(v.terminal_focus.owns(pane));
                LightTarget::new(w)
            })
            .unwrap();
        pane.fixture_confirm_size();
        if name.is_empty() {
            break;
        }
        unsafe {
            assert_ne!(GetClientRect(hwnd as _, &mut client), 0);
            assert_eq!(
                (client.right, client.bottom),
                (896 * dpi / 96, 480 * dpi / 96),
                "stale minimum window size following the transition to {dpi} DPI"
            );
        }
        pane.fixture_output(b"\x1b[2J\x1b[HAgent probe\x1b[7;1HInput:\x1b[7;25H");
        wait(260).await;
        let m = view
            .update_in(cx, |v, w, _| {
                let metrics = *v.pane_metrics[&pane.id].lock().unwrap();
                let expected = v.prefs.terminal_cell(w.scale_factor());
                assert_eq!(
                    (metrics.cell_w, metrics.line_h),
                    (expected.width, expected.height)
                );
                assert_eq!(metrics.cursor, (24, 6));
                assert!(!v.blink.armed());
                metrics
            })
            .unwrap();
        eprintln!("Checking {dpi} DPI at scale {scale}, grid {}x{}, cell {}x{}", m.cols, m.rows, m.cell_w, m.line_h);
        t.expect_hit(23., 23., false, cx).await;
        t.expect_hit(46., 23., false, cx).await;
        t.expect_hit(69., 23., false, cx).await;
        t.expect_hit(570., 23., true, cx).await;
        cursor_roundtrip::move_caption(t, 570., 23., cx).await;
        // Check the SGR report from the exact screen cell the cursor occupies.
        let x = m.origin_x + 24.5 * m.cell_w;
        let y = m.origin_y + 6.5 * m.line_h;
        t.click(x, y);
        wait(160).await;
        pane.expect_input(wire, &[b"\x1b[<0;25;7M", b"\x1b[<0;25;7m"]);
        t.send(WM_MOUSEMOVE, 500., 220., false);
        wait(180).await;
        let (width, height) = (
            (m.cell_w * scale).round() as i32,
            (m.line_h * scale).round() as i32,
        );
        let (px, py) = ((x * scale).floor() as u32, (y * scale).floor() as u32);
        executor
            .spawn(async move {
                let frame = window_pixels(hwnd);
                let pixel = frame.get_pixel(px, py).0;
                assert!(
                    pixel[1] > pixel[0].saturating_add(55)
                        && pixel[1] > pixel[2].saturating_add(55),
                    "{name} no green cursor at {px},{py} {pixel:?}"
                );
                frame
                    .save(FuguePreferences::config_path().with_file_name(format!("{name}.png")))
                    .unwrap();
            })
            .await;
        println!(
            "DPI {dpi} cell {width}x{height} cursor {px},{py} SGR 25,7 and caption drag passed"
        );
    }
    pane.fixture_output(b"\x1b[?1000l\x1b[?1006l\x1b]112\x07\x1b[2J\x1b[H");
    view.update_in(cx, |v, _, cx| {
        v.prefs.cursor_shaders = false;
        v.prefs.cursor_effect = Default::default();
        v.prefs.motion = old_motion;
        cx.notify();
    })
    .unwrap();
    wait(350).await;
}
