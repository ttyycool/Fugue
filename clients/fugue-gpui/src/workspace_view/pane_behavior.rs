use super::font_ui::{Field, Menu};
use super::*;
use crate::palette_options::BorderColor;

// COLORREF is 0x00BBGGRR while Fugue stores 0x00RRGGBB.
#[cfg(any(test, windows))]
fn swap_red_blue(rgb: u32) -> u32 {
    ((rgb & 0xff) << 16) | (rgb & 0xff00) | ((rgb >> 16) & 0xff)
}

#[cfg(windows)]
fn pick_color(
    hwnd: isize,
    initial: u32,
    configure: impl FnOnce(&mut windows_sys::Win32::UI::Controls::Dialogs::CHOOSECOLORW),
) -> Option<u32> {
    use windows_sys::Win32::UI::Controls::Dialogs::{
        ChooseColorW, CC_FULLOPEN, CC_RGBINIT, CHOOSECOLORW,
    };
    let mut swatches = [0xffffff; 16];
    swatches[0] = swap_red_blue(0x4c8bf5);
    // The chooser owns no buffers after this synchronous call returns.
    let mut picker = CHOOSECOLORW {
        lStructSize: std::mem::size_of::<CHOOSECOLORW>() as u32,
        hwndOwner: hwnd as _,
        rgbResult: swap_red_blue(initial),
        lpCustColors: swatches.as_mut_ptr(),
        Flags: CC_FULLOPEN | CC_RGBINIT,
        ..unsafe { std::mem::zeroed() }
    };
    configure(&mut picker);
    (unsafe { ChooseColorW(&mut picker) } != 0).then(|| swap_red_blue(picker.rgbResult))
}

impl FugueWorkspace {
    #[cfg(windows)]
    fn choose_border_color(&mut self, window: &Window, cx: &mut Context<Self>) {
        use raw_window_handle::{HasWindowHandle, RawWindowHandle};
        let Ok(handle) = HasWindowHandle::window_handle(window) else {
            return;
        };
        let RawWindowHandle::Win32(raw) = handle.as_raw() else {
            return;
        };
        let hwnd = raw.hwnd.get();
        let initial = self.prefs.behavior.custom_rgb;
        cx.spawn(async move |view, cx| {
            let result = cx
                .background_executor()
                .spawn(async move { pick_color(hwnd, initial, |_| {}) })
                .await;
            if let Some(color) = result {
                let _ = view.update(cx, |this, cx| {
                    this.prefs.behavior.custom_rgb = color;
                    this.prefs.save();
                    cx.notify();
                });
            }
        })
        .detach();
    }

    fn border_options(&self, cx: &Context<Self>) -> gpui::Div {
        let t = self.theme();
        let row = |s| {
            div()
                .flex()
                .items_center()
                .justify_between()
                .min_h(px(40.))
                .border_t_1()
                .border_color(t.border)
                .child(self.tr(s))
        };
        let color = self.prefs.behavior.custom_rgb;
        div()
            .flex()
            .flex_col()
            .child(row("Color").child(self.font_dropdown(Menu::Border, cx)))
            .when(
                self.prefs.behavior.border_color == BorderColor::Custom,
                |d| {
                    let well = div()
                        .id("custom-highlight")
                        .w(px(44.))
                        .h(px(23.))
                        .rounded(px(5.))
                        .border_1()
                        .border_color(t.border)
                        .bg(t.surface)
                        .p(px(3.))
                        .child(div().size_full().bg(rgb(color)).rounded(px(3.)));
                    #[cfg(windows)]
                    let well =
                        well.cursor_pointer()
                            .on_click(cx.listener(|this, _, window, cx| {
                                this.choose_border_color(window, cx);
                            }));
                    d.child(row("Custom color").child(well))
                },
            )
            .child(row("Transition").child(self.font_dropdown(Menu::Transition, cx)))
    }

    pub(super) fn pane_behavior(&self, cx: &Context<Self>) -> gpui::AnyElement {
        let t = self.theme();
        let p = self.prefs.behavior;
        let card = || {
            div()
                .flex()
                .flex_col()
                .rounded(px(12.))
                .bg(t.capsule_fill())
                .px(px(10.))
        };
        let heading = |s| {
            div()
                .mt(px(14.))
                .mb(px(8.))
                .pl(px(10.))
                .font_weight(FontWeight::SEMIBOLD)
                .child(self.tr(s))
        };
        let row = |s| {
            div()
                .flex()
                .items_center()
                .justify_between()
                .min_h(px(40.))
                .child(self.tr(s))
        };
        let toggle = |key, on, change: fn(&mut FuguePreferences)| {
            self.settings_switch(key, on, true, cx.listener(move |this, _, _, cx| {
                change(&mut this.prefs);
                this.prefs.save();
                cx.notify();
            }))
        };

        let fields = div()
            .flex()
            .gap(px(8.))
            .child(self.stepper(Field::Horizontal, cx))
            .child(self.stepper(Field::Vertical, cx));
        let padding = card()
            .child(
                row("Padding")
                    .border_b_1()
                    .border_color(t.border)
                    .child(fields),
            )
            .child(row("Color").child(self.font_dropdown(Menu::Padding, cx)));
        let help="Y also sets the space above the text when pane headers are hidden. Background uses the pane background. Extend carries edge-cell backgrounds into the padding when appropriate. Extend Always extends them without those checks.";
        let highlight = card()
            .child(row("Highlight active pane edges").child(toggle(
                "highlight-edges",
                self.prefs.highlight_active_pane,
                |p| p.highlight_active_pane ^= true,
            )))
            .when(self.prefs.highlight_active_pane, |d| {
                d.child(self.border_options(cx))
            });
        let fade = card()
            .mt(px(18.))
            .child(
                row("Fade inactive panes")
                    .border_b_1()
                    .border_color(t.border)
                    .child(self.font_dropdown(Menu::Inactive, cx)),
            )
            .child(row("Fade panes for inactive windows").child(toggle(
                "inactive-windows",
                p.inactive_windows,
                |p| p.behavior.inactive_windows ^= true,
            )));
        let focus = card()
            .child(
                row("Autobalance splits")
                    .border_b_1()
                    .border_color(t.border)
                    .child(toggle("autobalance", p.autobalance, |p| {
                        p.behavior.autobalance ^= true
                    })),
            )
            .child(
                row("Focus follows mouse").child(toggle("follow-mouse", p.follow_mouse, |p| {
                    p.behavior.follow_mouse ^= true
                })),
            );
        div()
            .text_size(px(13.))
            .flex()
            .flex_col()
            .child(self.anchor("padding", padding))
            .child(
                div()
                    .mt(px(6.))
                    .px(px(10.))
                    .text_size(px(10.))
                    .text_color(t.secondary)
                    .child(self.tr(help)),
            )
            .child(self.anchor("active-pane", heading("Active Pane")))
            .child(highlight)
            .child(fade)
            .child(self.anchor("splits-focus", heading("Splits & Focus")))
            .child(focus)
            .into_any_element()
    }
}

#[test]
fn native_picker_roundtrip() {
    assert_eq!(swap_red_blue(0x4c8bf5), 0xf58b4c);
    assert_eq!(swap_red_blue(swap_red_blue(0x1177ff)), 0x1177ff);
}

#[cfg(all(test, windows))]
#[test]
#[ignore = "Requires an interactive Windows desktop"]
fn native_picker_accept_and_cancel() {
    use windows_sys::Win32::{
        Foundation::HWND,
        UI::{
            Controls::Dialogs::{CC_ENABLEHOOK, CHOOSECOLORW, SETRGBSTRINGW},
            WindowsAndMessaging::{
                PostMessageW, RegisterWindowMessageW, IDCANCEL, IDOK, WM_COMMAND, WM_INITDIALOG,
            },
        },
    };
    // Only address the common dialog created by this test. No global input or window search.
    unsafe extern "system" fn init(hwnd: HWND, msg: u32, _w: usize, l: isize) -> usize {
        if msg == WM_INITDIALOG {
            let choose = unsafe { (*(l as *const CHOOSECOLORW)).lCustData };
            unsafe {
                if choose == IDOK as isize {
                    PostMessageW(
                        hwnd,
                        RegisterWindowMessageW(SETRGBSTRINGW),
                        0,
                        swap_red_blue(0xcf316d) as isize,
                    );
                }
                PostMessageW(hwnd, WM_COMMAND, choose as usize, 0);
            }
        }
        0
    }
    let invoke = |button: i32| {
        pick_color(0, 0x4c8bf5, |dialog| {
            dialog.Flags |= CC_ENABLEHOOK;
            dialog.lCustData = button as isize;
            dialog.lpfnHook = Some(init);
        })
    };
    assert_eq!(invoke(IDCANCEL), None);
    assert_eq!(invoke(IDOK), Some(0xcf316d));
}
