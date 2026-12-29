//! A wake or a routing change can make a waiting server reachable again.
//! Windows calls us on system threads. Each shared registry consumes the
//! latest change on the UI thread, using its normal retry and ping limits.
use std::ffi::c_void;
use std::ptr::{null, null_mut};
use std::sync::atomic::{AtomicUsize, Ordering};
use windows_sys::Win32::{
    Foundation::HANDLE, NetworkManagement::IpHelper::*, Networking::WinSock::AF_UNSPEC,
    System::Power::*, UI::WindowsAndMessaging::*,
};

static CHANGES: AtomicUsize = AtomicUsize::new(0);

#[derive(Default)]
pub(super) struct Epoch(usize);
impl Epoch {
    pub(super) fn changed(&mut self) -> bool {
        let current = CHANGES.load(Ordering::Relaxed);
        std::mem::replace(&mut self.0, current) != current
    }
}

unsafe extern "system" fn route(
    _: *const c_void,
    _: *const MIB_IPFORWARD_ROW2,
    _: MIB_NOTIFICATION_TYPE,
) {
    CHANGES.fetch_add(1, Ordering::Relaxed);
}

unsafe extern "system" fn power(_: *const c_void, event: u32, _: *const c_void) -> u32 {
    if matches!(
        event,
        PBT_APMRESUMEAUTOMATIC | PBT_APMRESUMESUSPEND | PBT_APMRESUMECRITICAL
    ) {
        CHANGES.fetch_add(1, Ordering::Relaxed);
    }
    0
}

pub(super) struct Subscriptions {
    network: HANDLE,
    wake: HANDLE,
}

impl Subscriptions {
    pub(super) fn listen() -> Self {
        let mut network = null_mut();
        let mut wake = null_mut();
        let mut params = DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS {
            Callback: Some(power),
            Context: null_mut(),
        };
        // Both callbacks are static and capture no state from the desktop.
        // The periodic heartbeat still runs if a notification is unavailable.
        unsafe {
            let rc = NotifyRouteChange2(
                AF_UNSPEC,
                Some(route),
                null(),
                cfg!(test) as u8,
                &mut network,
            );
            if rc != 0 {
                tracing::warn!("Route change notifications unavailable: {rc}");
                network = null_mut();
            }
            let rc = PowerRegisterSuspendResumeNotification(
                DEVICE_NOTIFY_CALLBACK,
                std::ptr::from_mut(&mut params).cast(),
                &mut wake,
            );
            if rc != 0 {
                tracing::warn!("Wake notifications unavailable: {rc}");
                wake = null_mut();
            }
        }
        Self { network, wake }
    }
}

impl Drop for Subscriptions {
    fn drop(&mut self) {
        unsafe {
            if !self.network.is_null() {
                CancelMibChangeNotify2(self.network);
            }
            if !self.wake.is_null() {
                PowerUnregisterSuspendResumeNotification(self.wake as HPOWERNOTIFY);
            }
        }
    }
}

#[test]
fn route_and_resume_reach_each_registry() {
    let mut first = Epoch::default();
    let mut second = Epoch::default();
    let events = Subscriptions::listen();
    assert!(!events.network.is_null() && !events.wake.is_null());
    // Request the initial route callback in tests. No real route changes or
    // power state changes are needed.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(4);
    while !first.changed() {
        assert!(std::time::Instant::now() < deadline);
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    assert!(second.changed());
    drop(events);
    first.changed();
    second.changed();
    unsafe {
        power(null(), PBT_APMSUSPEND, null());
        assert!(!first.changed());
        power(null(), PBT_APMRESUMEAUTOMATIC, null());
        power(null(), PBT_APMRESUMESUSPEND, null());
    }
    assert!(first.changed() && second.changed());
    assert!(!first.changed() && !second.changed());
}
