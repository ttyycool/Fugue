//! One set of local sessions per mirror group, with a separate frame and
//! selection per window. Persist the structure before detaching any PTYs.
use super::*;
use gpui::{point, size, App, Bounds};
use serde::{Deserialize, Serialize};
use std::{
    path::{Path, PathBuf},
    time::Instant,
};
mod session;
pub(super) mod restart;
pub(super) use session::Session;

const FORMAT: &str = "fugue-gpui-session-restore-v1";
const DEBOUNCE: Duration = Duration::from_secs(2);
const PERIOD: Duration = Duration::from_secs(60);
const MAX_ATTEMPTS: u8 = 2;

#[derive(Default, Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
pub(super) struct Frame {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
}
impl Frame {
    pub fn read(win: &Window) -> Option<Self> {
        // GPUI opens from WINDOWPLACEMENT on Windows. Client coordinates from
        // WM_MOVE include a non-client offset and would drift on every restart.
        let b = win.window_bounds().get_bounds();
        let f = Self {
            x: b.left().into(),
            y: b.top().into(),
            w: b.size.width.into(),
            h: b.size.height.into(),
        };
        (f.w >= 550. && f.h >= 320. && f.x > -30000. && f.y > -30000.).then_some(f)
    }
    fn bounds(self, cx: &App) -> Option<Bounds<Pixels>> {
        self.placed(cx.displays().into_iter().map(|d| d.bounds()))
    }
    fn placed(self, displays: impl Iterator<Item = Bounds<Pixels>>) -> Option<Bounds<Pixels>> {
        let b = Bounds::new(point(px(self.x), px(self.y)), size(px(self.w), px(self.h)));
        if self.w < 550. || self.h < 320. {
            return None;
        }
        let d = displays.filter(|d| d.intersects(&b)).max_by(|a, c| {
            let overlap = |d: &Bounds<Pixels>| {
                let s = d.intersect(&b).size;
                f32::from(s.width) * f32::from(s.height)
            };
            overlap(a).total_cmp(&overlap(c))
        })?;
        // A monitor or its scale may have changed since the previous launch.
        // Older builds saved windows as small as 550 by 320. Preserve the
        // display and position while growing them to the current minimum.
        let w = b.size.width.max(px(window_size::BASE.0)).min(d.size.width);
        let h = b.size.height.max(px(window_size::BASE.1)).min(d.size.height);
        Some(Bounds::new(
            point(
                b.left().clamp(d.left(), d.right() - w),
                b.top().clamp(d.top(), d.bottom() - h),
            ),
            size(w, h),
        ))
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
struct View {
    // Older files only contained mirrors of one store.
    #[serde(default)]
    group: usize,
    frame: Frame,
    active: Uuid,
    selected: Vec<(Uuid, Uuid)>,
}
impl View {
    fn capture(ws: &FugueWorkspace, group: usize) -> Self {
        Self {
            group,
            frame: ws.restore_frame,
            active: ws.active_session,
            selected: ws
                .sessions
                .iter()
                .filter(|s| s.remote_host_id.is_none())
                .map(|s| (s.id, s.selected_tab))
                .collect(),
        }
    }
    fn apply(&self, sessions: &mut [SessionModel], active: &mut Uuid) {
        for session in sessions {
            if session.id == self.active {
                *active = self.active;
            }
            if let Some((_, tab)) = self.selected.iter().find(|(s, _)| *s == session.id) {
                if session.tabs.iter().any(|t| t.id == *tab) {
                    session.selected_tab = *tab;
                }
            }
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub(super) struct Snapshot {
    format: String,
    unconfirmed: u8,
    sessions: Vec<Session>,
    windows: Vec<View>,
}

impl Snapshot {
    fn capture(ws: &FugueWorkspace, cx: &App, closing: bool) -> Self {
        let mut snapshot = Self {
            format: FORMAT.into(),
            unconfirmed: 0,
            sessions: Vec::new(),
            windows: Vec::new(),
        };
        let mut groups = vec![ws.mirrors.clone()];
        let mut others = Vec::new();
        for handle in cx
            .windows()
            .into_iter()
            // A native close callback already owns this window. Reading its
            // handle again would re-enter GPUI before the entity check below.
            .filter(|w| w.window_id() != ws.window_id)
            .filter_map(|w| w.downcast::<FugueWorkspace>())
        {
            let Ok(entity) = handle.entity(cx) else {
                continue;
            };
            // The current workspace is already borrowed by the close handler.
            if entity.entity_id() == ws.restore_entity {
                continue;
            }
            let other = entity.read(cx);
            if groups
                .iter()
                .any(|g| std::rc::Rc::ptr_eq(g, &other.mirrors))
            {
                continue;
            }
            groups.push(other.mirrors.clone());
            others.push(entity);
        }
        if !closing || others.is_empty() {
            snapshot.add_group(ws, cx, 0);
        }
        for (index, entity) in others.into_iter().enumerate() {
            snapshot.add_group(entity.read(cx), cx, index + 1);
        }
        snapshot
    }

    fn add_group(&mut self, ws: &FugueWorkspace, cx: &App, group: usize) {
        let count = self.sessions.len();
        self.sessions.extend(
            ws.sessions
                .iter()
                .filter_map(|s| Session::capture_if(s, |id| !ws.guides.contains_key(&id))),
        );
        if self.sessions.len() == count {
            return;
        }
        for peer in ws.mirrors.borrow().iter().filter_map(|peer| peer.upgrade()) {
            if peer.entity_id() != ws.restore_entity {
                self.windows.push(View::capture(peer.read(cx), group));
            }
        }
        self.windows.push(View::capture(ws, group));
    }

    pub fn bounds(&self, cx: &App) -> Option<Bounds<Pixels>> {
        self.windows.first()?.frame.bounds(cx)
    }
    fn valid(&self) -> bool {
        self.format == FORMAT
            && !self.sessions.is_empty()
            && !self.windows.is_empty()
            && self.sessions.iter().all(Session::valid)
    }
    pub(super) fn recover(
        &mut self,
        sessions: &mut Vec<SessionModel>,
        client: Option<&Arc<FugueClient>>,
    ) -> usize {
        let mut live = std::mem::take(sessions);
        let mut mapped = HashMap::new();
        for saved in &self.sessions {
            let index = live
                .iter()
                .position(|s| s.server_session_id.is_some() && s.server_session_id == saved.server);
            let mut session = if let Some(i) = index {
                live.remove(i)
            } else {
                match saved.reopen(client) {
                    Ok(s) => s,
                    Err(e) => {
                        tracing::warn!("Cannot restore terminal session: {e}");
                        continue;
                    }
                }
            };
            for pane in session.panes.values() {
                pane.alerts.restored();
            }
            let tabs = saved.map_tabs(&mut session, index.is_some());
            mapped.insert(saved.id, (session.id, tabs));
            sessions.push(session);
        }
        // Save the new IDs, not the IDs from the previous process. If the UI
        // exits before its first autosave, the next launch must reuse the
        // sessions just created on the server.
        self.sessions = sessions.iter().filter_map(Session::capture).collect();
        sessions.append(&mut live);
        for window in &mut self.windows {
            window.active = mapped.get(&window.active).map(|v| v.0).unwrap_or_default();
            window.selected = window
                .selected
                .iter()
                .filter_map(|(s, t)| {
                    let (new, tabs) = mapped.get(s)?;
                    Some((*new, *tabs.get(t)?))
                })
                .collect();
        }
        mapped.len()
    }
    pub fn apply(self, ws: &mut FugueWorkspace, w: &mut Window, cx: &mut Context<FugueWorkspace>) {
        let Some(first) = self.windows.first() else {
            return;
        };
        let owner = first.group;
        let mut stores = HashMap::new();
        for placement in &self.windows {
            if placement.group == owner || stores.contains_key(&placement.group) {
                continue;
            }
            let mut moved = Vec::new();
            ws.sessions.retain(|s| {
                if placement.selected.iter().any(|(id, _)| id == &s.id) {
                    moved.push(s.clone());
                    false
                } else {
                    true
                }
            });
            if !moved.is_empty() {
                stores.insert(placement.group, ws.independent_seed(moved));
            }
        }
        // A vanished server session may have left the original window empty.
        let owner = if let Some(s) = ws.sessions.first() {
            ws.active_session = s.id;
            owner
        } else if let Some(id) = self
            .windows
            .iter()
            .find_map(|p| stores.contains_key(&p.group).then_some(p.group))
        {
            let seed = stores.remove(&id).unwrap();
            ws.sessions = seed.sessions;
            ws.active_session = seed.active_session;
            id
        } else {
            return;
        };
        let mut placed = false;
        for placement in self.windows {
            let mut seed = if placement.group == owner {
                if !placed {
                    placement.apply(&mut ws.sessions, &mut ws.active_session);
                    placed = true;
                    continue;
                }
                ws.seed()
            } else if let Some(original) = stores.get(&placement.group) {
                original.replica()
            } else {
                continue;
            };
            placement.apply(&mut seed.sessions, &mut seed.active_session);
            w.defer(cx, move |_, cx| {
                if let Err(e) = desktop::open_peer(seed, placement.frame.bounds(cx), cx) {
                    tracing::warn!("Could not reopen workspace: {e}");
                }
            });
        }
    }
}

fn file() -> PathBuf {
    FuguePreferences::config_path().with_file_name("session-restore.json")
}

fn write(path: &Path, snapshot: &Snapshot) -> anyhow::Result<()> {
    let Some(parent) = path.parent() else {
        anyhow::bail!("Missing restore directory")
    };
    std::fs::create_dir_all(parent)?;
    let mut tmp = tempfile::NamedTempFile::new_in(parent)?;
    serde_json::to_writer(tmp.as_file_mut(), snapshot)?;
    tmp.persist(path)?;
    Ok(())
}

fn take(path: &Path) -> Option<Snapshot> {
    let bytes = std::fs::read(path).ok()?;
    // Consume first. A crash during reconstruction must not trap the app in a loop.
    std::fs::remove_file(path).ok()?;
    let mut state: Snapshot = serde_json::from_slice(&bytes).ok()?;
    if !state.valid() || state.unconfirmed >= MAX_ATTEMPTS {
        return None;
    }
    state.unconfirmed += 1;
    Some(state)
}

#[derive(Default)]
struct Store {
    last: Option<Snapshot>,
    pending: Option<Instant>,
    saved: Option<Instant>,
    launched: Option<Instant>,
    attempts: u8,
    waiting_for_server: bool,
}
impl gpui::Global for Store {}

impl Store {
    fn due(&mut self, mut next: Snapshot, now: Instant) -> bool {
        if self
            .launched
            .is_some_and(|t| now.duration_since(t) >= PERIOD)
        {
            self.attempts = 0;
        }
        if self.waiting_for_server && next.sessions.is_empty() {
            return false;
        }
        self.waiting_for_server = false;
        next.unconfirmed = self.attempts;
        if self.last.as_ref() != Some(&next) {
            self.last = Some(next);
            self.pending = Some(now);
        }
        self.pending
            .is_some_and(|t| now.duration_since(t) >= DEBOUNCE)
            || self.saved.is_some_and(|t| now.duration_since(t) >= PERIOD)
    }
    fn commit(&mut self, now: Instant) {
        let Some(next) = &self.last else {
            return;
        };
        if next.sessions.is_empty() {
            let _ = std::fs::remove_file(file());
        } else if let Err(e) = write(&file(), next) {
            tracing::warn!("Cannot save sessions: {e}");
            self.pending = Some(now);
            self.saved = None;
            return;
        }
        self.pending = None;
        self.saved = Some(now);
    }
}

pub(super) fn begin(cx: &mut App) {
    cx.set_global(Store::default());
    cx.spawn(async move |cx| loop {
        cx.background_executor()
            .timer(Duration::from_millis(500))
            .await;
        if cx
            .update(|cx| {
                let Some(handle) = desktop::workspace(cx) else {
                    return;
                };
                let Ok(view) = handle.read(cx) else {
                    return;
                };
                if !view.prefs.restore_sessions_on_launch {
                    return;
                }
                let snapshot = Snapshot::capture(view, cx, false);
                let now = Instant::now();
                let store = cx.global_mut::<Store>();
                if store.due(snapshot, now) {
                    store.commit(now);
                }
            })
            .is_err()
        {
            break;
        }
    })
    .detach();
}

pub(super) fn load(args: &LaunchArgs) -> Option<Snapshot> {
    if args.new_session || !FuguePreferences::load().restore_sessions_on_launch {
        return None;
    }
    take(&file())
}

// A failed connection is not a failed layout reconstruction. Keep the
// saved sessions through idle autosaves and quitting an empty workspace.
pub(super) fn defer_startup(mut snapshot: Snapshot, cx: &mut App) {
    snapshot.unconfirmed = snapshot.unconfirmed.saturating_sub(1);
    opened(snapshot, cx);
    cx.global_mut::<Store>().waiting_for_server = true;
}

pub(super) fn opened(snapshot: Snapshot, cx: &mut App) {
    let now = Instant::now();
    let store = cx.global_mut::<Store>();
    store.launched = Some(now);
    store.waiting_for_server = false;
    store.attempts = snapshot.unconfirmed;
    store.last = Some(snapshot);
    store.commit(now);
}
pub(super) fn forget(cx: &mut App) {
    cx.set_global(Store::default());
    let _ = std::fs::remove_file(file());
}
impl FugueWorkspace {
    // Reconnect can finish after the first window opened offline. Restore
    // only that empty workspace, never replace a session selected meanwhile.
    pub(super) fn resume_startup(&self, cx: &mut Context<Self>) {
        if !self.sessions.is_empty() || !cx.global::<Store>().waiting_for_server {
            return;
        }
        let id = self.window_id;
        cx.defer(move |cx| {
            let Some(handle) = cx.windows().into_iter()
                .find(|w| w.window_id() == id)
                .and_then(|w| w.downcast::<FugueWorkspace>()) else { return };
            let _ = handle.update(cx, |ws, win, cx| {
                let store = cx.global::<Store>();
                if !store.waiting_for_server || !ws.sessions.is_empty() {
                    return;
                }
                let Some(mut saved) = store.last.clone() else { return };
                let Some(client) = ws.local_server.clone().filter(|c| c.is_connected()) else { return };
                let mut live = Vec::new();
                if let Err(e) = LaunchArgs::default().attach_sessions(&client, &mut live, true) {
                    tracing::warn!("Cannot reattach saved sessions: {e}");
                    return;
                }
                if saved.recover(&mut live, Some(&client)) == 0 {
                    ws.server_launch_error();
                } else {
                    ws.sessions = live;
                    opened(saved.clone(), cx);
                    saved.apply(ws, win, cx);
                    ws.follow_pane_change(None);
                }
                cx.notify();
            });
        });
    }

    pub(super) fn save_before_quit(&self, cx: &mut App, closing: bool) {
        if !self.prefs.restore_sessions_on_launch {
            return;
        }
        let snapshot = Snapshot::capture(self, cx, closing);
        if snapshot.sessions.is_empty() && cx.global::<Store>().waiting_for_server {
            return;
        }
        let mut store = Store {
            last: Some(snapshot),
            ..Default::default()
        };
        store.commit(Instant::now());
        cx.set_global(store);
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
mod fixture;
#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
pub(super) use fixture::exercise;

#[cfg(test)]
mod tests;
