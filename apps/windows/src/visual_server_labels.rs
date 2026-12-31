//! Selection in the real settings window, backed only by synthetic links.
use super::*;

fn check_qr(name: &str, expected: &str) {
    let path = FuguePreferences::config_path().with_file_name(format!("server-labels-{name}.png"));
    let image = image::open(path).unwrap().to_luma8();
    let mut source = rqrr::PreparedImage::prepare_from_greyscale(
        image.width() as usize,
        image.height() as usize,
        |x, y| image.get_pixel(x as u32, y as u32).0[0],
    );
    let found = source
        .detect_grids()
        .into_iter()
        .any(|grid| grid.decode().is_ok_and(|(_, value)| value == expected));
    assert!(found, "Cannot read the complete QR link in {name}");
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
    macro_rules! update {
        ($v:ident, $ctx:ident, $code:expr) => {{
            view.update_in(cx, |$v, _, $ctx| {
                let result = $code;
                $ctx.notify();
                result
            })
            .unwrap()
        }};
    }
    update!(
        v,
        ctx,
        v.overlay = ActiveOverlay::Settings(Some(SettingsTab::RemoteHosts))
    );
    wait!(720);
    let handle = update!(v, ctx, v.settings_window.unwrap());
    let panel = handle
        .update(cx, |_, w, _| {
            w.activate_window();
            LightTarget::new(w)
        })
        .unwrap();
    let hwnd = panel.hwnd;
    macro_rules! shot {
        ($name:literal) => {{
            wait!(270);
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("server-labels-", $name)) })
                .await;
        }};
    }
    macro_rules! drag {
        ($rect:expr) => {{
            let r = $rect;
            let (x, y) = (f32::from(r.left()) + 1., f32::from(r.top()) + 5.);
            let (end, bottom) = (f32::from(r.right()) - 1., f32::from(r.bottom()) - 5.);
            panel.send(WM_MOUSEMOVE, x, y, false);
            panel.send(WM_LBUTTONDOWN, x, y, true);
            wait!(100);
            panel.send(WM_MOUSEMOVE, end, bottom, true);
            panel.send(WM_LBUTTONUP, end, bottom, false);
        }};
    }
    macro_rules! copy {
        () => {{
            gpui::AnyWindowHandle::from(handle)
                .update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse("ctrl-c").unwrap(), cx)
                })
                .unwrap();
            wait!(100);
            update!(v, ctx, v.services.take_host_selection())
        }};
    }
    update!(v, ctx, v.fixture_hosts("settings-remoteHosts-lan", ctx));
    wait!(300);
    shot!("lan");
    let long = format!(
        "https://relay.example/{}/mobile?token=fixture-token-only",
        "route-".repeat(31)
    );
    update!(v, ctx, v.fixture_pairing(&long));
    shot!("masked");
    let r = update!(v, ctx, v.fixture_pairing_rect(3, true));
    drag!(r);
    shot!("masked-range");
    assert_eq!(copy!(), crate::host_settings::masked_link(&long));
    panel.click(f32::from(r.right()) + 14., f32::from(r.center().y));
    shot!("shown");
    drag!(update!(v, ctx, v.fixture_pairing_rect(3, true)));
    shot!("shown-range");
    assert_eq!(copy!(), long);
    update!(v, ctx, {
        v.prefs.dark_mode = true;
        v.prefs.language = Language::SimplifiedChinese;
        v.fixture_pairing("http://192.0.2.50/mobile?token=rotated-demo");
    });
    wait!(260);
    shot!("changed");
    update!(v, ctx, v.fixture_pairing_rect(1, false));

    update!(v, ctx, v.fixture_service_page("settings-integrations", ctx));
    wait!(450);
    update!(v, ctx, v.fixture_web("relay"));
    shot!("relay");
    drag!(update!(v, ctx, v.fixture_relay_rect()));
    shot!("relay-range");
    update!(v, ctx, v.fixture_web("relay-selection"));
    update!(v, ctx, v.fixture_web("relay-refresh"));
    shot!("sessions");
    update!(v, ctx, v.fixture_web("relay-selection"));
    update!(v, ctx, v.fixture_web("relay-replace"));
    shot!("retry");
    update!(v, ctx, v.fixture_web("relay-deselected"));
    panel.click(369., 435.);
    wait!(370);
    shot!("web-qr");
    update!(v, ctx, v.fixture_web("qr"));
    let offset = update!(v, ctx, f32::from(v.services.scroll.offset().y));
    assert!(offset < 0.);
    panel.click(369., 435. + offset);
    shot!("web-closed");
    update!(v, ctx, assert_eq!(v.services.scroll.offset().y, px(0.)));
    check_qr(
        "lan",
        "http://192.0.2.50:17777/mobile?token=fixture-token-only",
    );
    check_qr("masked", &long);
    check_qr("shown", &long);
    check_qr("changed", "http://192.0.2.50/mobile?token=rotated-demo");
    check_qr(
        "web-qr",
        &format!(
            "https://relay.example.invalid/{}/w?token=test-only",
            "long-route-".repeat(5)
        ),
    );
}
