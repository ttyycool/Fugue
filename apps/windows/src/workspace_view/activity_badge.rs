//! Match AppDelegate.refreshActivityBadge. Count once across independent
//! workspaces and mirrors, then publish the same value to every visible icon.
use super::*;
use crate::notifications::Notifications;
use gpui::{App, WindowId};
use std::{collections::HashSet, time::Instant};

#[derive(Default)]
struct Count {
    server: HashSet<Uuid>,
    local: HashSet<(Uuid, String)>,
}
impl Count {
    fn add(&mut self, s: &SessionModel, prefs: &Notifications) {
        for tab in &s.tabs {
            for id in tab.pane_ids() {
                let Some(p) = s
                    .panes
                    .get(&id)
                    .filter(|p| !p.exit.finished())
                else {
                    continue;
                };
                let raw = p.reports.lock().unwrap();
                let activity = p.activity.lock().unwrap();
                if let Some(a) = activity
                    .as_ref()
                    .filter(|_| p.local_status.is_none() || raw.is_none())
                {
                    if !tab.muted
                        && !a.seen
                        && a.phase.is_attention()
                        && prefs.shows(a.phase, Channel::Badge)
                    {
                        self.server.insert(id);
                    }
                } else if let Some(records) = raw.as_ref() {
                    // Local reports persist after becoming visible, until acknowledged.
                    for (key, r) in records {
                        if crate::terminal::status::phase(r.state)
                            .is_some_and(|p| prefs.shows(p, Channel::Badge))
                        {
                            self.local.insert((id, key.clone()));
                        }
                    }
                }
            }
        }
    }
    fn total(&self) -> usize {
        self.server.len() + self.local.len()
    }
}

// The eye and tab dots follow the tab channel. The app badge has its own
// preferences, and a single pane can hold more than one unread task.
pub(super) fn has_unseen(p: &TerminalPane, prefs: &Notifications) -> bool {
    if p.exit.finished() {
        return false;
    }
    let raw = p.reports.lock().unwrap();
    let activity = p.activity.lock().unwrap();
    if let Some(a) = activity
        .as_ref()
        .filter(|_| p.local_status.is_none() || raw.is_none())
    {
        return !a.seen && a.phase.is_attention() && prefs.shows(a.phase, Channel::Tabs);
    }
    raw.as_ref().is_some_and(|map| {
        map.values().any(|r| {
            !r.seen
                && crate::terminal::status::phase(r.state)
                    .is_some_and(|phase| phase.is_attention() && prefs.shows(phase, Channel::Tabs))
        })
    })
}

#[derive(Default)]
struct Target {
    hwnd: isize,
    applied: Option<usize>,
    failed: Option<Instant>,
}
#[derive(Default)]
struct Badges {
    windows: HashMap<WindowId, Target>,
    updated: Option<Instant>,
    dirty: bool,
    count: usize,
    #[cfg(windows)]
    taskbar: crate::app_icon::badge::Taskbar,
}
impl gpui::Global for Badges {}

pub(super) fn init(cx: &mut App) {
    cx.set_global(Badges::default());
}
pub(super) fn changed(cx: &mut App) {
    cx.global_mut::<Badges>().dirty = true;
}
pub(super) fn track(win: &Window, id: WindowId, cx: &mut App) {
    changed(cx);
    #[cfg(windows)]
    if let Some(hwnd) = crate::app_icon::native::hwnd(win) {
        cx.global_mut::<Badges>()
            .windows
            .entry(id)
            .or_insert_with(|| Target {
                hwnd,
                // A new HWND has no overlay. Once hidden, explicitly restore
                // even a zero count in case tasks were cleared while hidden.
                applied: Some(0),
                ..Default::default()
            });
    }
}

pub(super) fn poll(cx: &mut App) {
    let now = Instant::now();
    let badges = cx.global::<Badges>();
    if badges.updated.is_some_and(|t| {
        now.duration_since(t) < Duration::from_millis(if badges.dirty { 100 } else { 1000 })
    }) {
        return;
    }
    let mut live = HashSet::new();
    let mut count = Count::default();
    for handle in cx
        .windows()
        .into_iter()
        .filter_map(|w| w.downcast::<FugueWorkspace>())
    {
        let Ok(view) = handle.read(cx) else { continue };
        live.insert(view.window_id);
        for s in &view.sessions {
            count.add(s, &view.prefs.notifications);
        }
    }
    let total = count.total();
    if let Some(tray) = desktop::tray(cx) {
        tray.set_badge(total);
    }
    let badges = cx.global_mut::<Badges>();
    badges.count = total;
    badges.updated = Some(now);
    badges.dirty = false;
    badges.windows.retain(|id, _| live.contains(id));
    #[cfg(windows)]
    for target in badges.windows.values_mut() {
        if unsafe { windows_sys::Win32::UI::WindowsAndMessaging::IsWindowVisible(target.hwnd as _) }
            == 0
        {
            target.applied = None;
            continue;
        }
        if target.applied == Some(total)
            || target
                .failed
                .is_some_and(|t| now.duration_since(t) < Duration::from_secs(1))
        {
            continue;
        }
        match badges.taskbar.apply(target.hwnd, total) {
            Ok(()) => {
                target.applied = Some(total);
                target.failed = None;
            }
            Err(e) => {
                if target.failed.is_none() {
                    tracing::warn!("Taskbar badge not available: {e}");
                }
                target.failed = Some(now);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::notifications::Status;
    fn session(phase: Phase) -> (SessionModel, tokio::io::DuplexStream) {
        let (pane, wire) = TerminalPane::fixture_focus();
        let mut a = BlockActivity::idle(0);
        a.phase = phase;
        a.seen = false;
        *pane.activity.lock().unwrap() = Some(a);
        (
            SessionModel::local_with_pane("Project".into(), pane).unwrap(),
            wire,
        )
    }
    #[test]
    fn server_counts_distinct_unread_unmuted_blocks_across_windows() {
        let prefs = Notifications::default();
        let (a, _w) = session(Phase::Blocked);
        let (mut b, _other) = session(Phase::Error);
        let mirror = a.clone();
        let total = |s: &SessionModel| {
            let mut count = Count::default();
            for v in [&a, &mirror, s] {
                count.add(v, &prefs);
            }
            count.total()
        };
        assert_eq!(total(&b), 2);
        b.tabs[0].muted = true;
        assert_eq!(total(&b), 1);
        a.focused_pane()
            .unwrap()
            .activity
            .lock()
            .unwrap()
            .as_mut()
            .unwrap()
            .seen = true;
        assert_eq!(total(&b), 0);
        b.tabs[0].muted = false;
        b.focused_pane()
            .unwrap()
            .exit.record(0);
        assert_eq!(total(&b), 0);
    }
    #[test]
    fn tabs_and_badge_preferences_are_independent() {
        let (s, _w) = session(Phase::Error);
        let pane = s.focused_pane().unwrap();
        let mut prefs = Notifications::default();
        let count = |prefs: &Notifications| {
            let mut n = Count::default();
            n.add(&s, prefs);
            n.total()
        };
        prefs.toggle(Some(Status::Error), Some(Channel::Tabs));
        assert!(!has_unseen(&pane, &prefs));
        assert_eq!(count(&prefs), 1);
        prefs.toggle(Some(Status::Error), Some(Channel::Tabs));
        prefs.toggle(None, Some(Channel::Badge));
        assert!(has_unseen(&pane, &prefs));
        assert_eq!(count(&prefs), 0);
    }
    #[test]
    fn raw_reports_count_by_id_even_when_seen_and_ignore_idle() {
        let (s, _w) = session(Phase::Done);
        let p = s.focused_pane().unwrap();
        *p.activity.lock().unwrap() = None;
        let reports = [
            ("", 2, true),
            ("tests", 4, false),
            ("worker", 1, false),
            ("idle", 0, false),
        ]
        .map(|(id, state, seen)| {
            (
                id.into(),
                fugue_protocol::ProgramStatusRecord {
                    id: id.into(),
                    state,
                    seen,
                    app: String::new(),
                    message: String::new(),
                    title: String::new(),
                    progress: -1,
                    kind: 0,
                    updated_at_ms: 0,
                },
            )
        })
        .into();
        *p.reports.lock().unwrap() = Some(reports);
        let mut prefs = Notifications::default();
        let count = |prefs: &Notifications| {
            let mut n = Count::default();
            n.add(&s, prefs);
            n.add(&s, prefs);
            n.total()
        };
        assert_eq!(count(&prefs), 2);
        assert!(has_unseen(&p, &prefs));
        prefs.toggle(Some(Status::Working), Some(Channel::Badge));
        assert_eq!(count(&prefs), 3);
        p.reports.lock().unwrap().as_mut().unwrap().remove("tests");
        assert!(!has_unseen(&p, &prefs));
        assert_eq!(count(&prefs), 2);
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
pub(super) fn fixture(
    cx: &App,
) -> (
    usize,
    usize,
    usize,
    Option<(usize, crate::app_icon::Choice)>,
) {
    let state = cx.global::<Badges>();
    (
        state.count,
        state.windows.len(),
        state
            .windows
            .values()
            .filter(|w| w.applied == Some(state.count) && w.failed.is_none())
            .count(),
        desktop::tray(cx).map(|tray| tray.fixture_badge()),
    )
}
