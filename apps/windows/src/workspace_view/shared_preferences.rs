//! macOS WorkspacePreferencesStore broadcasts appearance and interaction
//! changes even between unrelated sessions. Only sidebar geometry is local.
use super::*;

struct Shared {
    prefs: FuguePreferences,
    keys: keymap::State,
}
impl gpui::Global for Shared {}

impl Shared {
    fn snapshot(v: &FugueWorkspace) -> Self {
        Self {
            prefs: v.prefs.clone(),
            keys: v.keymap.mirror(),
        }
    }

    fn changed(&mut self, v: &FugueWorkspace) -> bool {
        // Never clone a theme or keymap on the terminal refresh path.
        self.prefs.sidebar_width = v.prefs.sidebar_width;
        self.prefs.sidebar_visible = v.prefs.sidebar_visible;
        let modes = self.keys.sync_modes(&v.keymap);
        if self.prefs == v.prefs {
            return modes;
        }
        self.prefs.clone_from(&v.prefs);
        true
    }

    fn apply(&self, v: &mut FugueWorkspace) -> bool {
        let modes = v.keymap.sync_modes(&self.keys);
        if modes || v.prefs.shortcuts != self.prefs.shortcuts {
            v.sequence = None;
            v.keymap.hint = None;
        }
        if v.prefs.trackpad_gestures != self.prefs.trackpad_gestures
            || v.prefs.sidebar_swipe != self.prefs.sidebar_swipe
        {
            v.gesture = Default::default();
        }
        if v.prefs.tab_style != self.prefs.tab_style {
            v.dismiss_activity_panel();
            v.activity_sidebar.cancel_transition();
            v.sidebar_motion = None;
        }
        if v.prefs == self.prefs {
            return modes;
        }
        apply_settings(&mut v.prefs, &self.prefs);
        true
    }
}

fn apply_settings(to: &mut FuguePreferences, from: &FuguePreferences) {
    let width = to.sidebar_width;
    let visible =
        to.sidebar_visible || (to.tab_style != from.tab_style && !from.tab_style.is_sidebar());
    to.clone_from(from);
    to.sidebar_width = width;
    to.sidebar_visible = visible;
}

#[cfg(windows)]
pub(super) fn reload(cx: &mut gpui::App) {
    let Some(handle) = SessionSource::all(cx).into_iter().next() else { return };
    let _ = handle.update(cx, |v, w, cx| {
        let mut prefs = FuguePreferences::load();
        if prefs.follow_system {
            prefs.dark_mode = w.map_or(v.prefs.dark_mode, |w| crate::config::system_dark(w));
        }
        let current = Shared { prefs, keys: v.keymap.mirror() };
        if current.apply(v) {
            cx.notify();
        }
    });
}

pub(super) fn observe(v: &mut FugueWorkspace, cx: &mut Context<FugueWorkspace>) {
    if let Some(current) = cx.try_global::<Shared>() {
        current.apply(v);
    } else {
        cx.set_global(Shared::snapshot(v));
    }
    // Keep the baseline in both callbacks. Receiving a change must never
    // publish it back with this window's sidebar geometry.
    let previous = std::rc::Rc::new(std::cell::RefCell::new(Shared::snapshot(v)));
    let local = previous.clone();
    cx.observe_self(move |v, cx| {
        if local.borrow_mut().changed(v) {
            cx.set_global(Shared::snapshot(v));
        }
    })
    .detach();
    cx.observe_global::<Shared>(move |v, cx| {
        if cx.global::<Shared>().apply(v) {
            previous.borrow_mut().changed(v);
            cx.notify();
        }
    })
    .detach();
}

#[test]
fn appearance_and_interaction_cross_sessions_but_sidebar_size_and_fold_are_local() {
    let mut source = FuguePreferences::default();
    source.app_icon = crate::app_icon::Choice::Twilight;
    source.app_icon_visibility = crate::app_icon::Visibility::Taskbar;
    source.language = Language::SimplifiedChinese;
    source.keep_running_after_last_window_closed = true;
    source.update_automation = crate::config::UpdateAutomation::Notify;
    source.show_window_on_launch = false;
    source.restore_sessions_on_launch = true;
    source.font_size = 24.;
    source.motion = Motion::Off;
    source.confirm_unsafe_paste = false;
    source.set_tab_style(TabStyle::Right);
    let mut second = FuguePreferences::default();
    second.set_tab_style(TabStyle::Left);
    second.sidebar_visible = false;
    second.sidebar_width = 315.;
    apply_settings(&mut second, &source);
    assert_eq!(
        second,
        FuguePreferences {
            sidebar_width: 315.,
            sidebar_visible: false,
            ..source.clone()
        }
    );
    source.set_tab_style(TabStyle::Above);
    apply_settings(&mut second, &source);
    assert!(second.sidebar_visible);
    assert_eq!(second.last_sidebar_style, TabStyle::Right);
    assert_eq!(second.sidebar_width, 315.);
}
