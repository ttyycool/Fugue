//! Drive the root command list, style pages and update choices using the keyboard.
use super::*;
use crate::palette_options::{Setting, Switch};
use palette_results::Target;

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    macro_rules! wait {
        ($ms:literal) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    macro_rules! key {
        ($key:expr) => {{
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse($key).unwrap(), cx))
                .unwrap();
            wait!(100);
        }};
    }
    macro_rules! search { ($title:expr,$cmd:expr) => {{
        key!("ctrl-shift-p");
        view.update_in(cx,|v,w,cx|{
            let text=$title;
            v.replace_text_in_range(None,text,w,cx);
            assert!(matches!(&v.overlay,ActiveOverlay::CommandPalette{query,selected:0} if query==text));
            let rows=v.palette_rows(text, w, cx);
            assert_eq!(rows[0].target,Target::Command($cmd),"{}",text);
            assert!(rows.iter().all(|r| r.section!=Some("Pinned")));
        }).unwrap();
        wait!(155);
    }};}
    let t = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    t.send(WM_MOUSEMOVE, 19., 511., false);
    macro_rules! shot {
        ($name:expr) => {{
            wait!(220);
            let hwnd = t.hwnd;
            let name = format!("palette-catalog-{}", $name);
            cx.background_executor()
                .spawn(async move { capture(hwnd, &name) })
                .await;
        }};
    }
    let prefs = view
        .update_in(cx, |v, w, cx| {
            let old = v.prefs.clone();
            v.prefs = FuguePreferences::default();
            v.prefs.language = Language::English;
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.pinned_palette_commands = [
                "newTab",
                "subpage.cursorStyle",
                "choice.inactiveFade",
                "colorScheme.light",
            ]
            .map(String::from)
            .to_vec();
            v.prefs.save();
            v.focus_handle.focus(w);
            cx.notify();
            old
        })
        .unwrap();
    wait!(350);
    key!("ctrl-shift-p");
    view.update_in(cx, |v, w, cx| {
        let rows = v.palette_rows("", w, cx);
        assert_eq!(rows[0].section, Some("Pinned"));
        assert_eq!(rows[0].target, Target::Command(AppCommand::NewTab));
        assert_eq!(
            rows[1].target,
            Target::Command(AppCommand::Preference(Setting::Cursor))
        );
        assert_eq!(rows[2].detail, "Surface & Content");
        assert!(rows[3].checked);
        assert_eq!(rows[4].section, Some("Commands"));
        for &toggle in Switch::ALL {
            assert_eq!(
                rows.iter()
                    .filter(|r| r.target == Target::Command(AppCommand::TogglePreference(toggle)))
                    .count(),
                1
            );
        }
    })
    .unwrap();
    shot!("pinned");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "   ", w, cx);
        let rows = v.palette_rows("   ", w, cx);
        assert!(rows.iter().all(|r| r.section.is_none()));
        assert_eq!(
            rows[0].target,
            Target::Command(AppCommand::OpenSessionSwitcher)
        );
    })
    .unwrap();
    shot!("spaces");
    key!("escape");
    view.update_in(cx, |v, w, cx| {
        assert!(
            matches!(&v.overlay, ActiveOverlay::CommandPalette { query, .. } if query.is_empty())
        );
        assert_eq!(v.palette_rows("", w, cx)[0].section, Some("Pinned"));
    })
    .unwrap();
    key!("escape");
    search!("rename workspace", AppCommand::RenameSession);
    shot!("workspace");
    key!("enter");
    view.update_in(cx, |v, _, cx| {
        assert!(matches!(
            v.overlay,
            ActiveOverlay::Value {
                page: ValuePage::Session,
                ..
            }
        ));
        v.overlay = ActiveOverlay::None;
        cx.notify();
    })
    .unwrap();
    wait!(180);
    search!("choose machine", AppCommand::NewSessionOnHost);
    shot!("machine");
    key!("enter");
    let (name, label) = view.update_in(cx, |v, _, cx| {
        assert!(matches!(&v.overlay, ActiveOverlay::Hosts(p) if p.kind == host_palette::Kind::Session));
        v.overlay = ActiveOverlay::None;
        let s = v.active_session_mut().unwrap();
        let name = std::mem::replace(&mut s.name, "Cafe\u{301} Studio".into());
        let label = s.active_tab_mut().unwrap().label.replace("Café Notes".into());
        cx.notify();
        (name,label)
    }).unwrap();
    wait!(200);
    key!("ctrl-shift-p");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "CAFÉ", w, cx);
        let rows = v.palette_rows("CAFÉ", w, cx);
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].target, Target::Session(v.active_session, None));
        assert_eq!(
            rows[1].target,
            Target::Session(
                v.active_session,
                Some(v.active_session().unwrap().selected_tab)
            )
        );
    })
    .unwrap();
    key!("down");
    shot!("accent");
    key!("enter");
    view.update_in(cx, |v, _, cx| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        let s = v.active_session_mut().unwrap();
        s.name = name;
        s.active_tab_mut().unwrap().label = label;
        cx.notify();
    })
    .unwrap();
    wait!(170);
    for (page, name, initial, next, key) in [
        (Setting::Interface, "interface", 0, 1, "down"),
        (Setting::Cursor, "cursor", 0, 1, "down"),
        (Setting::Inactive, "fade", 3, 2, "up"),
        (Setting::Updates, "updates", 1, 0, "up"),
    ] {
        let command = AppCommand::Preference(page);
        search!(page.title(), command);
        key!("enter");
        macro_rules! selected { ($index:expr) => {{
            view.update_in(cx,|v,_,_|{
                assert!(matches!(v.overlay,ActiveOverlay::Value{page:ValuePage::Preference(p),selected,..} if p==page && selected==$index),"{:?} {}",page,$index);
                assert!(page.items(&v.prefs,"")[$index].checked);
            }).unwrap();
        }};}
        selected!(initial);
        shot!(name);
        key!(key);
        key!("enter");
        assert!(page.items(&FuguePreferences::load(), "")[next].checked);
        search!(page.title(), command);
        key!("enter");
        selected!(next);
        shot!(format!("{name}-saved"));
        key!(if key == "down" { "up" } else { "down" });
        key!("enter");
        assert!(page.items(&FuguePreferences::load(), "")[initial].checked);
    }
    for &toggle in Switch::ALL {
        let command = AppCommand::TogglePreference(toggle);
        let mut expected = FuguePreferences::load();
        for i in 0..2 {
            let title = toggle.title(&expected);
            search!(title, command);
            if toggle == Switch::ForceCursor {
                shot!(if i == 0 { "force" } else { "force-saved" });
            }
            key!("enter");
            toggle.toggle(&mut expected);
            let actual = FuguePreferences::load();
            assert!(actual == expected, "Failed to persist {title}");
            view.update_in(cx, |v, _, _| {
                assert!(matches!(v.overlay, ActiveOverlay::None))
            })
            .unwrap();
        }
    }
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    search!("新建 machine", AppCommand::NewSessionOnHost);
    shot!("machine-zh");
    key!("escape");
    key!("escape");
    search!("更改自动更新方式", AppCommand::Preference(Setting::Updates));
    key!("enter");
    shot!("updates-zh");
    key!("down");
    key!("enter");
    assert_eq!(FuguePreferences::load().update_automation, crate::config::UpdateAutomation::Install);
    search!("更改自动更新方式", AppCommand::Preference(Setting::Updates));
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.palette_rows("更改自动更新方式", w, cx)[0].detail, "空闲时自动安装");
    }).unwrap();
    key!("enter");
    shot!("updates-zh-saved");
    key!("up");
    key!("enter");
    assert_eq!(FuguePreferences::load().update_automation, crate::config::UpdateAutomation::Download);
    search!("更改光标样式", AppCommand::Preference(Setting::Cursor));
    key!("enter");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "下划线", w, cx)
    })
    .unwrap();
    shot!("filtered");
    key!("enter");
    assert_eq!(
        FuguePreferences::load().cursor_style,
        crate::config::CursorStyle::Underline
    );
    search!("更改光标样式", AppCommand::Preference(Setting::Cursor));
    key!("enter");
    shot!("chinese");
    key!("escape");
    view.update_in(cx, |v, w, cx| {
        v.overlay = ActiveOverlay::None;
        v.prefs = prefs;
        v.prefs.save();
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    eprintln!("Palette catalog verified pinned ordering, three style pages, update choices, 17 switches in both directions and Chinese filtering");
}
