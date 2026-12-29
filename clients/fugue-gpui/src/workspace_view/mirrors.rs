//! A mirror has independent window state, sharing the session list and live PTYs.
//! GPUI delivers view notifications on the foreground thread. Only propagate
//! changes to session structure and shared preferences, never local selection.
use super::*;
mod lift;
mod snapshot;
#[cfg(windows)]
mod panel;
#[cfg(windows)]
pub(super) use panel::configure as configure_passive_popup;
use std::{cell::RefCell, rc::Rc};

pub(super) type Group = Rc<RefCell<Vec<gpui::WeakEntity<FugueWorkspace>>>>;

pub(super) struct Seed {
    pub prefs: FuguePreferences,
    pub keymap: keymap::State,
    pub guides: HashMap<Uuid,onboarding::Guide>,
    pub moved_find: find::Handoff,
    pub sessions: Vec<SessionModel>,
    pub active_session: Uuid,
    pub local_server: Option<Arc<FugueClient>>,
    pub local_server_info: Option<ServerInfoSummary>,
    pub remote_hosts: Vec<RemoteHostRuntime>,
    pub registry: Rc<RefCell<host_registry::Registry>>,
    pub async_tx: mpsc::Sender<AsyncEvent>,
    pub async_rx: Rc<mpsc::Receiver<AsyncEvent>>,
    pub group: Group,
    pub structures: session_sync::Updates,
}

impl Seed {
    pub(super) fn replica(&self) -> Self {
        Self {
            prefs: self.prefs.clone(),
            keymap: self.keymap.mirror(),
            guides: self.guides.clone(),
            moved_find: Default::default(),
            sessions: mirror_sessions(&self.sessions, &[]),
            active_session: self.active_session,
            local_server: self.local_server.clone(),
            local_server_info: self.local_server_info.clone(),
            remote_hosts: self.remote_hosts.clone(),
            registry: self.registry.clone(),
            async_tx: self.async_tx.clone(),
            async_rx: self.async_rx.clone(),
            group: self.group.clone(),
            structures: self.structures.clone(),
        }
    }
}

fn mirror_sessions(source: &[SessionModel], previous: &[SessionModel]) -> Vec<SessionModel> {
    source
        .iter()
        .map(|session| {
            let local = previous.iter().find(|s| s.id == session.id);
            let mut copy = session.clone();
            if let Some(old) = local {
                copy.collapsed = old.collapsed;
                if session.tabs.iter().any(|t| t.id == old.selected_tab) {
                    copy.selected_tab = old.selected_tab;
                }
            }
            for (id, pane) in &mut copy.panes {
                *pane = local
                    .and_then(|s| s.panes.get(id))
                    .or_else(|| previous.iter().find_map(|s| s.panes.get(id)))
                    .filter(|p| p.shares_terminal(pane))
                    .cloned()
                    .unwrap_or_else(|| pane.mirror());
            }
            copy
        })
        .collect()
}

fn same_sessions(a: &[SessionModel], b: &[SessionModel]) -> bool {
    a.len() == b.len()
        && a.iter().zip(b).all(|(a, b)| {
            a.id == b.id
                && a.name == b.name
                && a.cwd == b.cwd
                && a.remote_host_id == b.remote_host_id
                && a.remote_host_name == b.remote_host_name
                && a.tabs == b.tabs
                && a.panes.len() == b.panes.len()
                && a.panes
                    .iter()
                    .all(|(id, pane)| b.panes.get(id).is_some_and(|p| p.shares_terminal(pane)))
        })
}

impl FugueWorkspace {
    pub(super) fn seed(&self) -> Seed {
        Seed {
            prefs: self.prefs.clone(),
            keymap: self.keymap.mirror(),
            guides:self.guides.clone(),
            moved_find: Default::default(),
            sessions: mirror_sessions(&self.sessions, &[]),
            active_session: self.active_session,
            local_server: self.local_server.clone(),
            local_server_info: self.local_server_info.clone(),
            remote_hosts: self.remote_hosts.clone(),
            registry: self.registry.clone(),
            async_tx: self.async_tx.clone(),
            async_rx: self.async_rx.clone(),
            group: self.mirrors.clone(),
            structures: self.structures.clone(),
        }
    }

    pub(super) fn join_mirrors(&mut self, cx: &mut Context<Self>) {
        self.mirrors
            .borrow_mut()
            .retain(|peer| peer.upgrade().is_some());
        self.mirrors.borrow_mut().push(cx.weak_entity());
        cx.observe_self(|this, cx| {
            this.publish_tab_drop(cx);
            if Rc::strong_count(&this.mirrors) < 2 {
                return;
            }
            let peers = this
                .mirrors
                .borrow()
                .iter()
                .filter_map(|peer| peer.upgrade())
                .filter(|peer| peer != &cx.entity())
                .collect::<Vec<_>>();
            for peer in peers {
                peer.update(cx, |other, cx| {
                    let mut changed = false;
                    if this.guides!=other.guides {
                        other.guides.clone_from(&this.guides);
                        changed=true;
                    }
                    if !same_sessions(&this.sessions, &other.sessions) {
                        let previous = other.focused_pane().map(|pane| pane.id);
                        other.sessions = mirror_sessions(&this.sessions, &other.sessions);
                        if !other.sessions.iter().any(|s| s.id == other.active_session) {
                            other.active_session = this.active_session;
                        }
                        other.follow_pane_change(previous);
                        changed = true;
                    }
                    if this.remote_hosts.len() != other.remote_hosts.len()
                        || this
                            .remote_hosts
                            .iter()
                            .zip(&other.remote_hosts)
                            .any(|(a, b)| {
                                a.record != b.record || a.status != b.status
                                    || match (&a.client, &b.client) {
                                        (Some(a), Some(b)) => !Arc::ptr_eq(a, b),
                                        (None, None) => false,
                                        _ => true,
                                    }
                            })
                    {
                        other.remote_hosts = this.remote_hosts.clone();
                        changed = true;
                    }
                    if changed {
                        cx.notify();
                    }
                });
            }
        })
        .detach();
        cx.on_release(|this, cx| {
            let peers = this
                .mirrors
                .borrow()
                .iter()
                .filter_map(|p| p.upgrade())
                .collect::<Vec<_>>();
            for peer in peers {
                peer.update(cx, |_, cx| cx.notify());
            }
        })
        .detach();
    }

    pub(super) fn close_mirror_group(&self, cx: &mut Context<Self>) {
        let group = self.mirrors.clone();
        cx.defer(move |cx| {
            for w in cx.windows() {
                if let Some(handle) = w.downcast::<Self>() {
                    let _ = handle.update(cx, |view, window, cx| {
                        if Rc::ptr_eq(&group, &view.mirrors) {
                            close_native(window, cx);
                        }
                    });
                }
            }
        });
    }

    pub(super) fn mirror_tab(
        &mut self,
        session: Uuid,
        tab: Uuid,
        placement: Option<tearoff::Placement>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(source) = self
            .sessions
            .iter_mut()
            .find(|s| s.id == session && s.tabs.iter().any(|t| t.id == tab))
        else {
            return;
        };
        source.selected_tab = tab;
        self.active_session = session;
        if !matches!(self.overlay, ActiveOverlay::Find { .. }) {
            self.overlay = ActiveOverlay::None;
        }
        self.hovered_tab = None;
        if let Some(placement) = placement {
            let seed = self.seed();
            let source = cx.weak_entity();
            let opening = tearoff::Opening::Lift(placement);
            window.defer(cx, move |_, cx| {
                if let Err(error) = desktop::open_presentation(seed, opening, None, cx) {
                    tracing::warn!("Could not open mirror window: {error}");
                    let _ = source.update(cx, |v, cx| {
                        opening.cancel(v);
                        cx.notify();
                    });
                }
            });
            cx.notify();
        } else {
            self.open_replica(window, cx);
        }
    }

    pub(super) fn open_replica(&self, window: &mut Window, cx: &mut Context<Self>) {
        let seed = self.seed();
        let bounds = Self::next_window_bounds(window, cx);
        window.defer(cx, move |_, cx| {
            if let Err(error) = desktop::open_peer(seed, Some(bounds), cx) {
                tracing::warn!("Could not open mirror window: {error}");
            }
        });
        cx.notify();
    }

    pub(super) fn next_window_bounds(window: &Window, cx: &gpui::App) -> gpui::Bounds<Pixels> {
        let mut bounds = window.bounds();
        bounds.origin += gpui::point(px(26.), px(26.));
        if let Some(display) = window.display(cx) {
            let desktop = display.bounds();
            bounds.origin.x = bounds
                .origin
                .x
                .min(desktop.right() - bounds.size.width)
                .max(desktop.origin.x);
            bounds.origin.y = bounds
                .origin
                .y
                .min(desktop.bottom() - bounds.size.height)
                .max(desktop.origin.y);
        }
        bounds
    }

    pub(super) fn drop_tab(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.update_tab_drag(window.mouse_position(), cx);
        self.commit_tab_drag(window, cx);
    }
}

/// The drag view contains a read-only terminal preview. It cannot resize a
/// terminal or hold a PTY open after either workspace closes.
#[derive(Clone)]
pub(super) struct TabDrag {
    pub session: Uuid,
    pub tab: Uuid,
    title: String,
    owner: gpui::WeakEntity<FugueWorkspace>,
    start: Rc<std::cell::Cell<gpui::Point<Pixels>>>,
    grip: gpui::Point<Pixels>,
    width: f32,
    height: f32,
    lift: lift::Lift,
    release_expansion: Option<f32>,
    #[cfg(windows)]
    panel: panel::Bridge,
    snapshot: snapshot::Snapshot,
    // Like TabTearoffPreview, measure once in the source window. The
    // desktop popup and any mirror have their own, unrelated viewport.
    capture: Option<(Rect, bool)>,
}

pub(super) fn detaches(sidebar: bool, distance: f32) -> bool {
    distance.abs() > if sidebar { 66. } else { 38. }
}

fn card_size(canvas: Rect, compact: bool) -> (f32, f32) {
    (
        (canvas.w / 4.).floor().max(1.) + 12.,
        (canvas.h / 4.).floor().max(1.) + if compact { 34. } else { 42. },
    )
}

impl TabDrag {
    pub fn new(
        owner: &FugueWorkspace,
        cx: &Context<FugueWorkspace>,
        session: Uuid,
        tab: Uuid,
        title: String,
        width: f32,
    ) -> Self {
        Self {
            session,
            tab,
            title,
            width,
            height: 30.,
            owner: cx.weak_entity(),
            start: owner.tab_press.clone(),
            grip: Default::default(),
            lift: Default::default(),
            release_expansion: None,
            #[cfg(windows)]
            panel: Default::default(),
            snapshot: Default::default(),
            capture: None,
        }
    }

    #[cfg(all(windows,feature="visual-tests"))]
    pub(super) fn panel_handle(&self,cx:&gpui::App)->Option<isize> {self.panel.hwnd(cx)}

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn fail_capture(&mut self) {
        assert!(matches!(self.snapshot, snapshot::Snapshot::Empty));
        self.snapshot = snapshot::Snapshot::FailNext;
    }

    pub(super) fn progress(&self) -> f32 { self.lift.value }

    pub(super) fn placement(
        &self, owner: &FugueWorkspace, window: &Window, translated: gpui::Point<Pixels>,
    ) -> Option<tearoff::Placement> {
        let (region, compact) = self.capture?;
        // A press near one end of a tab is not the centre of its card.
        let center = translated + gpui::point(px(self.width * 0.5), px(self.height * 0.5));
        tearoff::Placement::at(owner, window, center, card_size(region, compact).1)
    }

    pub fn start(
        &self,
        _offset: gpui::Point<Pixels>,
        window: &mut Window,
        cx: &mut gpui::App,
    ) -> gpui::Entity<Self> {
        let mut preview = self.clone();
        let point = window.mouse_position();
        preview.grip = point - self.start.get();
        let _ = self
            .owner
            .update(cx, |v, cx| {
                if let Some(slot) = v.close_anchors.frame(self.tab) {
                    preview.height = f32::from(slot.size.height);
                    preview.width = f32::from(slot.size.width);
                }
                let compact = v.prefs.pane_style == PaneStyle::Compact;
                let size = window.viewport_size();
                let region = snapshot::bounds(
                    size.width.into(), size.height.into(), v.prefs.tab_style,
                    v.prefs.sidebar_width * v.sidebar_fraction.max(0.), compact,
                );
                preview.capture = Some((region, compact));
                v.start_tab_drag(self, point, cx)
            });
        let entity = cx.new(|cx| {
            cx.on_release(|drag: &mut Self, cx| {
                #[cfg(windows)]
                drag.panel.close(cx);
                if let Some(image) = drag.snapshot.image() {
                    cx.defer(move |cx| cx.drop_image(image, None));
                }
            }).detach();
            preview
        });
        // GPUI drops the global drag on mouse-up. Keep the same read-only
        // preview alive in the source window until its return has finished.
        let started = self.owner.update(cx, |v, _| {
            if !v.tab_drag.pressed() {
                return false;
            }
            v.tab_drag.preview = Some(entity.clone());
            true
        }).unwrap_or(false);
        if !started {
            // The source can disappear or lose capture between mouse-down
            // and this callback. GPUI installs its global drag immediately
            // after the constructor returns, so discard it on that same turn.
            window.defer(cx, |w, cx| {
                cx.stop_active_drag(w);
            });
        }
        entity
    }
}

impl Render for TabDrag {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let Some(view) = self.owner.upgrade() else {
            return div();
        };
        let owner = view.read(cx);
        let Some((region, compact)) = self.capture else { return div() };
        let (width, height) = card_size(region, compact);
        let retiring = owner.retiring_tab.as_ref()
            .filter(|card| card.preview.entity_id() == cx.entity_id());
        if retiring.is_none() && !owner.tab_drag.hidden(self.tab) {
            return div();
        }
        let source = window.window_handle().window_id() == owner.window_id;
        #[cfg(windows)]
        if !source && (self.panel.visible() || retiring.is_some()) {
            return div();
        }
        let expanded = owner.tab_drag.detached();
        let released = self.release_expansion.unwrap_or(self.lift.value);
        let landing = owner.tab_drag.landing_pose(self.tab, released);
        if landing.is_some() && self.release_expansion.is_none() {
            self.release_expansion = Some(released);
            // Retarget at release, including when the last detached frame
            // had reached equilibrium and stopped its timer.
            self.lift.begin_return();
        }
        let motion = if crate::config::reduce_motion() { Motion::Off } else { owner.prefs.motion };
        if retiring.is_none() && self.lift.follow(expanded, motion, std::time::Instant::now()) {
            window.request_animation_frame();
        }
        // The panel itself follows the overshoot. The chrome and opacity
        // inside the panel stay within their normal range.
        let expansion = self.lift.value;
        #[cfg(all(windows, feature = "visual-tests"))]
        let expansion = owner.tab_drag.lift_sample.unwrap_or(expansion);
        let t = expansion.clamp(0., 1.);
        let (shift, geometry) = if let Some(card) = retiring {
            (card.origin, expansion)
        } else if let Some(pose) = landing {
            pose
        } else {
            let Some(correction) = owner.tab_drag.preview_shift(owner.window_id, window, expansion) else {
                return div();
            };
            (self.grip + correction, expansion)
        };
        // Only the source owns the workspace we are dragging. Never read a
        // peer window or an unrelated tab when GPUI redraws the global drag.
        #[cfg(windows)]
        if expanded && source
            && owner.active_session == self.session
            && owner.active_session().is_some_and(|s| s.selected_tab == self.tab)
        {
            self.snapshot.request(region, window, cx);
        }
        if expanded && matches!(self.snapshot, snapshot::Snapshot::Pending) {
            // Keep our own overlay out of the frozen image.
            window.request_animation_frame();
            return div();
        }
        // If capture failed, keep the card surface clear until a new
        // detachment. Never reconstruct terminal content as plain text.
        if source && !expanded {
            self.snapshot.rearm();
        }
        let h = self.height;
        let w = (self.width + (width - self.width) * geometry).max(1.);
        let card_height = (h + (height - h) * geometry).max(1.);
        let pose = Card { compact, w, card_height, t, motion };
        #[cfg(windows)]
        if source {
            let origin = if retiring.is_some() || landing.is_some() {
                Some(shift)
            } else {
                owner.tab_drag.translated_origin().map(|p| p + owner.tab_drag.correction() * (1. - expansion))
            };
            if let Some(origin) = origin {
                let center = origin + gpui::point(px(self.width * 0.5), px(h * 0.5));
                let alpha = retiring.map_or(1., |r| r.alpha);
                if self.panel.follow(window, cx, center, pose, alpha) {
                    return div();
                }
            }
        }
        let owner=view.read(cx);
        let retiring=owner.retiring_tab.as_ref().filter(|r| r.preview.entity_id()==cx.entity_id());
        self.card(owner, pose, shift, retiring)
    }
}

#[derive(Clone, Copy)]
struct Card {
    compact: bool,
    w: f32,
    card_height: f32,
    t: f32,
    motion: Motion,
}

impl TabDrag {
    fn card(&self, owner: &FugueWorkspace, pose: Card,
        shift: gpui::Point<Pixels>, retiring: Option<&tearoff::Retiring>) -> gpui::Div {
        let Card {compact, w, card_height, t, motion} = pose;
        let theme = owner.selected_theme();
        let frozen = self.snapshot.image();
        let sidebar = owner.prefs.tab_style.is_sidebar();
        let h = self.height;
        let ((slot, badges), working, path, reveal_path) = if let Some(card) = retiring {
            (owner.retiring_badges(self.tab, card, sidebar, t), card.working,
                card.path.clone(), card.reveal_path)
        } else {
            let Some(session) = owner.sessions.iter().find(|s| s.id == self.session) else {
                return div();
            };
            let Some(tab) = session.tabs.iter().find(|a| a.id == self.tab) else {
                return div();
            };
            let path = session.panes.get(&tab.focused_pane)
                .map(|p| p.title_directory()).unwrap_or_default();
            let reveal = if sidebar { tab.label.is_some() } else { tab.pane_ids().len() > 1 };
            (owner.lift_badges(tab, sidebar, session, t), owner.tab_status(session, tab).working(), path, reveal)
        };
        let header = lift::Header::at(t, sidebar, compact, h, slot.spacing, working);
        let path_alpha = if reveal_path {
            t
        } else { 1. };
        // GPUI lays the drag view out as a root, ignoring its outer margins.
        // Keep the original grab point and expand around the capsule centre.
        div().relative().w(px(self.width)).h(px(h)).child(
            div()
                .absolute()
                .w(px(w))
                .h(px(card_height))
                .left(px((self.width - w) * 0.5) + shift.x)
                .top(px((h - card_height) * 0.5) + shift.y)
                .rounded(px(header.radius))
                .child(lift::surface(owner.theme(), sidebar, t, header.radius, owner.prefs.tint_with_theme
                    && !owner.prefs.glass && (owner.window_active || retiring.is_some())))
                .text_color(theme.foreground)
                .overflow_hidden()
                .shadow_lg()
                .flex()
                .flex_col()
                .child(
                    div()
                        .flex()
                        .items_center()
                        .relative()
                        .h(px(header.height))
                        .flex_shrink_0()
                        .pl(px(header.padding))
                        .pr(px(header.padding + header.reserved))
                        .gap(px(header.spacing))
                        .child(badges)
                        .child(div().flex_1().min_w_0().overflow_hidden().h(px(17.))
                            .child(tab_attention::lift_caption(
                                self.title.clone(), path, path_alpha, sidebar, t, theme.foreground,
                            )))
                        .when(working && t < 1., |d| d.child(
                            div().absolute().right(px(header.dots_right))
                                .top(px((header.height - 10.) / 2.))
                                .opacity(1. - t).child(crate::chrome::working_dots(
                                    theme.foreground, motion == Motion::Off,
                                ))
                        )),
                )
                .when_some(frozen, |d, image| {
                    // SwiftUI scales the image inside a changing inset.
                    // Only the status dots fade as the card expands.
                    d.child(div().flex_1().min_h_0().m(px(6. * t))
                        .overflow_hidden().child(snapshot::surface(image, 4. * t)))
                }),
        )
    }
}

#[test]
fn host_rename_reaches_mirrors_without_changing_local_selection() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    let mut session = SessionModel::local_with_pane("Build".into(), pane).unwrap();
    session.remote_host_id = Some(Uuid::new_v4());
    session.remote_host_name = Some("Studio".into());
    let mut source = [session];
    let mut previous = source.clone();
    previous[0].collapsed = true;
    assert!(same_sessions(&source, &previous));
    source[0].remote_host_name = Some("Office".into());
    assert!(!same_sessions(&source, &previous));
    let next = mirror_sessions(&source, &previous);
    assert!(same_sessions(&source, &next));
    assert!(next[0].collapsed);
    assert_eq!(next[0].selected_tab, previous[0].selected_tab);
}

#[test]
fn mirror_lift_matches_mac_thresholds_and_card_size() {
    for (sidebar, threshold) in [(true, 67.), (false, 39.)] {
        for sign in [1., -1.] {
            assert!(!detaches(sidebar, sign * (threshold - 1.)));
            assert!(detaches(sidebar, sign * threshold));
        }
    }
    let canvas = Rect::new(0., 0., 1264., 746.);
    assert_eq!(card_size(canvas, false), (328., 228.));
    assert_eq!(card_size(canvas, true), (328., 220.));
}
