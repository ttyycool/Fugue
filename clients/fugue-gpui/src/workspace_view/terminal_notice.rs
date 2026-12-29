//! Clicks carry an opaque notification ID, never terminal-controlled input.
//! Resolve the live workspace again because a tab may have moved meanwhile.
use super::*;
use crate::terminal::notices::Notice;
use gpui::{App, WindowId};
use std::{collections::VecDeque, time::Instant};

struct Destination {
    id: Uuid,
    owner: WindowId,
    pane: Uuid,
    #[cfg(windows)]
    _native: Option<native::Posted>,
    #[cfg(all(windows, feature = "visual-tests"))]
    notice: Notice,
}
struct Center {
    dev: bool,
    pending: VecDeque<Destination>,
    last_cleanup: Instant,
    tx: mpsc::Sender<(Uuid, bool)>,
    rx: mpsc::Receiver<(Uuid, bool)>,
}
impl gpui::Global for Center {}

pub(super) fn init(dev: bool, cx: &mut App) {
    let (tx, rx) = mpsc::channel();
    cx.set_global(Center {
        dev,
        pending: Default::default(),
        last_cleanup: Instant::now(),
        tx,
        rx,
    });
}

pub(super) fn submit(pane: &TerminalPane, mut notice: Notice, owner: WindowId, cx: &mut App) {
    if pane.exit.finished() {
        return;
    }
    if notice.title.is_empty() {
        notice.title = pane.display_title();
    }
    let id = Uuid::new_v4();
    let center = cx.global_mut::<Center>();
    if center.pending.len() >= 128 {
        center.pending.pop_front();
    }
    #[cfg(windows)]
    let posted = if center.dev {
        None
    } else {
        match native::show(&notice, id, center.tx.clone(), false) {
            Ok(Some(posted)) => Some(posted),
            Ok(None) => return, // The OS policy for this app disallows notifications.
            Err(error) => {
                tracing::warn!("Could not post Windows notification: {error}");
                if let Some(tray) = desktop::tray(cx) {
                    tray.notify(&format!("{} · {}", notice.title, notice.body));
                }
                return;
            }
        }
    };
    center.pending.push_back(Destination {
        id,
        owner,
        pane: pane.id,
        #[cfg(windows)]
        _native: posted,
        #[cfg(all(windows, feature = "visual-tests"))]
        notice,
    });
}

fn owns(v: &FugueWorkspace, pane: Uuid) -> bool {
    v.sessions.iter().any(|s| {
        s.panes
            .get(&pane)
            .is_some_and(|p| !p.exit.finished())
    })
}

fn activate(destination: Destination, cx: &mut App) {
    if quit_alert::bring_forward(cx) {
        return;
    }
    let pane = destination.pane;
    let Some(handle) = cx
        .windows()
        .into_iter()
        .filter_map(|w| w.downcast::<FugueWorkspace>())
        .filter_map(|h| {
            let v = h.read(cx).ok()?;
            let rank = (v.destination_blocked(), v.window_id != destination.owner);
            owns(v, pane).then_some((rank, h))
        })
        .min_by_key(|(rank, _)| *rank)
        .map(|(_, handle)| handle)
    else {
        return;
    };
    let _ = handle.update(cx, |v, w, cx| {
        if v.destination_blocked() {
            return;
        }
        for s in &mut v.sessions {
            let Some(tab) = s.tabs.iter().find(|t| t.pane_ids().contains(&pane)) else {
                continue;
            };
            v.active_session = s.id;
            s.select_tab_unzoomed(tab.id);
            s.collapsed = false;
            if let Some(target) = s.active_tab_mut() {
                target.focus(pane);
            }
            v.focus_destination(w);
            hotkey::show(w, cx);
            cx.notify();
            break;
        }
    });
}

pub(super) fn poll(cx: &mut App) {
    while let Ok((id, clicked)) = cx.global::<Center>().rx.try_recv() {
        let center = cx.global_mut::<Center>();
        if let Some(index) = center.pending.iter().position(|entry| entry.id == id) {
            let destination = center.pending.remove(index).unwrap();
            if clicked {
                activate(destination, cx);
            }
        }
    }
    let center = cx.global::<Center>();
    if center.pending.is_empty() || center.last_cleanup.elapsed() < Duration::from_millis(500) {
        return;
    }
    let live = cx
        .windows()
        .into_iter()
        .filter_map(|w| w.downcast::<FugueWorkspace>())
        .filter_map(|h| h.read(cx).ok())
        .flat_map(|v| v.sessions.iter())
        .flat_map(|s| s.panes.values())
        .filter(|p| !p.exit.finished())
        .map(|p| p.id)
        .collect::<std::collections::HashSet<_>>();
    let center = cx.global_mut::<Center>();
    center.last_cleanup = Instant::now();
    center.pending.retain(|entry| live.contains(&entry.pane));
}

#[cfg(windows)]
mod native {
    use super::*;
    use windows::{
        core::{IInspectable, Result, HSTRING},
        Data::Xml::Dom::XmlDocument,
        Foundation::TypedEventHandler,
        UI::Notifications::{
            NotificationSetting, ToastFailedEventArgs, ToastNotification, ToastNotificationManager,
            ToastNotifier,
        },
    };
    pub(super) struct Posted {
        notifier: ToastNotifier,
        toast: ToastNotification,
    }
    impl Drop for Posted {
        fn drop(&mut self) {
            let _ = self.notifier.Hide(&self.toast);
        }
    }
    pub(super) fn show(
        notice: &Notice,
        id: Uuid,
        tx: mpsc::Sender<(Uuid, bool)>,
        dev: bool,
    ) -> Result<Option<Posted>> {
        // This is an unpackaged desktop app. Register only the per-user display
        // name so Windows can resolve the sender. Never change notification policy.
        let name = if dev { "Fugue.Dev" } else { "Fugue.Desktop" };
        let path = format!(r"Software\Classes\AppUserModelId\{name}");
        if windows_registry::CURRENT_USER.open(&path).is_err() {
            let key = windows_registry::CURRENT_USER.create(&path)?;
            key.set_string("DisplayName", if dev { "Fugue Dev" } else { "Fugue" })?;
        }
        let notifier = ToastNotificationManager::CreateToastNotifierWithId(&HSTRING::from(name))?;
        match notifier.Setting() {
            Ok(NotificationSetting::Enabled) => (),
            Ok(_) => return Ok(None),
            // The settings record may not exist until the first Show. Let
            // Windows apply its delivery policy for a newly registered app.
            Err(e) if e.code().0 as u32 == 0x80070490 => (),
            Err(e) => return Err(e),
        }
        // Set text nodes directly. A PTY can supply text, never markup, launch parameters or links.
        let xml = XmlDocument::new()?;
        xml.LoadXml(&HSTRING::from(r#"<toast><visual><binding template="ToastGeneric"><text/><text/></binding></visual><audio silent="true"/></toast>"#))?;
        let fields = xml.GetElementsByTagName(&HSTRING::from("text"))?;
        fields
            .Item(0)?
            .SetInnerText(&HSTRING::from(&notice.title))?;
        fields.Item(1)?.SetInnerText(&HSTRING::from(&notice.body))?;
        let toast = ToastNotification::CreateToastNotification(&xml)?;
        if dev {
            toast.SetSuppressPopup(true)?;
        }
        let clicked = tx.clone();
        toast.Activated(&TypedEventHandler::<ToastNotification, IInspectable>::new(
            move |_, _| {
                let _ = clicked.send((id, true));
                Ok(())
            },
        ))?;
        toast.Failed(
            &TypedEventHandler::<ToastNotification, ToastFailedEventArgs>::new(move |_, args| {
                if let Some(args) = args.as_ref() {
                    tracing::warn!("Notification failed: {:?}", args.ErrorCode());
                }
                let _ = tx.send((id, false));
                Ok(())
            }),
        )?;
        notifier.Show(&toast)?;
        Ok(Some(Posted { notifier, toast }))
    }
}

#[cfg(all(windows, feature = "visual-tests"))]
pub(super) fn fixture(cx: &App) -> Vec<(Uuid, Uuid, Notice)> {
    let c = cx.global::<Center>();
    assert!(c.dev);
    c.pending
        .iter()
        .map(|e| (e.id, e.pane, e.notice.clone()))
        .collect()
}
#[cfg(all(windows, feature = "visual-tests"))]
pub(super) fn click(id: Uuid, cx: &App) {
    let c = cx.global::<Center>();
    assert!(c.dev);
    c.tx.send((id, true)).unwrap();
}
#[cfg(all(windows, feature = "visual-tests"))]
pub(super) async fn verify_native(cx: &mut gpui::AsyncWindowContext) {
    assert!(std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some());
    let n = Notice::new(b"Fugue Dev", b"Notification test <&>").unwrap();
    let (tx, rx) = mpsc::channel();
    let path = r"Software\Classes\AppUserModelId\Fugue.Dev";
    let existing = windows_registry::CURRENT_USER.open(path).is_ok();
    match native::show(&n, Uuid::new_v4(), tx, true) {
        Ok(Some(item)) => {
            cx.background_executor()
                .timer(Duration::from_millis(850))
                .await;
            assert!(
                rx.try_recv().is_err(),
                "Windows failed the silent notification"
            );
            eprintln!("Native silent toast accepted, no failure callback");
            drop(item);
        }
        Ok(None) => eprintln!("Native notification disabled by Windows"),
        Err(e) => eprintln!("Native notification unavailable: {e}"),
    }
    if !existing {
        let _ = windows_registry::CURRENT_USER.remove_tree(path);
    }
}
