//! The system permissions programs in this server's terminals get (`permissions.v1`).
//!
//! On macOS, Accessibility, Screen Recording and the other privacy permissions belong to a
//! process's *responsible process*. The apps start fugue-server as its own responsible process
//! (spawned with responsibility disclaimed, from `Fugue Server.app/Contents/MacOS`), so every
//! program in its terminals asks for "Fugue Server", whichever app started the server. The
//! server is also the one to ask whether those permissions are granted and to request them:
//! its own answer is the one its terminals get.
//!
//! | Method | Params | Result |
//! |---|---|---|
//! | `server.permissions` | `{}` | `{platform, supported, permissions: {kind: status}, identity, entries}` |
//! | `server.permissions.request` | `{kind, open_settings?}` | `{kind, status, prompted, opened_settings, settings_url?, entry?}` |
//!
//! Kinds: `accessibility`, `screen_recording`, `full_disk_access`, `automation`. Status:
//! `granted`, `denied` (not granted: macOS does not tell a refusal from a question not asked
//! yet), `unknown` (macOS cannot say without trying, as for Automation) or `not_applicable`
//! (Linux and Windows have no such permissions).
//!
//! `identity` (macOS): `executable`, the bundle the executable runs from (`bundle_path`,
//! `bundle_id`, `bundle_name`: the name System Settings lists) and `responsible_path` /
//! `responsible_is_self`, so a client can tell a server started the old way, whose terminals'
//! permissions still go to the app that started it.
//!
//! A request prompts where macOS has a prompt (Accessibility, Screen Recording; macOS shows it
//! once per app) and, unless `open_settings` is false, opens the matching System Settings pane
//! where the user switches "Fugue Server" on. Both happen on the server's Mac.
//!
//! `permissions.helper.v1` (`HELPER_FEATURE`) adds:
//! - The prompt comes from the menu bar helper, the main executable of the bundle the server runs
//!   from (`Fugue Server.app`, same bundle id and signature). macOS shows no prompt for, and adds
//!   no list entry from, a background process like fugue-server (seen 2026-12-12: `prompted` was
//!   true and nothing appeared). The server starts the helper with `open -n -g <bundle> --args
//!   --request-permission <kind> [--open-settings]`; a helper already running gets the request
//!   from that second copy, and the helper opens the pane once it has asked. Without a helper
//!   (a server outside such a bundle) the server prompts itself as before. The answer's `via` is
//!   `helper` or `server`.
//! - Accessibility and Screen Recording are read in a short-lived child of the server (the server
//!   binary with `--permissions-probe`), whose responsible process is the server, as for any
//!   program in its terminals. The server's own answers are kept by macOS for the life of the
//!   process: after the user switched "Fugue Server" on, the server kept reporting `denied` while
//!   programs in its terminals were granted.
//! - `restart_required`: the kinds granted for new processes that the server process itself does
//!   not have yet (Screen Recording takes effect for a process only once it restarts).
//! - `helper_path`: the helper bundle, when there is one.
//!
//! `entries` (`{kind: {name, path}}`, also `entry` in a request's answer): the app whose entry
//! in the kind's System Settings list is the one that counts for this server, to name it to the
//! user. macOS does not file every kind under the same app (tccd's log, 2026-12-12, for
//! fugue-server in `Fugue.app/Contents/Helpers/Fugue Server.app`):
//! - Accessibility goes by the signing identifier of the responsible program: "Fugue Server".
//! - Screen Recording and Full Disk Access go to the outermost app bundle the program sits in
//!   ("Identified provisional outer-most app bundle", subject `local.fugue.terminal`): "Fugue".
//!   Switching "Fugue Server" on in those two lists changes nothing.
//! - Automation is not listed here: it was not checked, and macOS asks when a program tries.
//! A kind is left out when the server runs from no app bundle.

use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

/// Advertised in `server.version` / `server.info` `features`.
pub const FEATURE: &str = "permissions.v1";
/// Requests through the menu bar helper, fresh statuses, `restart_required` (module docs).
pub const HELPER_FEATURE: &str = "permissions.helper.v1";
/// The argument that has the server binary print its permission statuses and exit.
pub const PROBE_ARGUMENT: &str = "--permissions-probe";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Accessibility,
    ScreenRecording,
    FullDiskAccess,
    Automation,
}

impl Kind {
    pub const ALL: [Kind; 4] = [
        Kind::Accessibility,
        Kind::ScreenRecording,
        Kind::FullDiskAccess,
        Kind::Automation,
    ];

    pub fn id(self) -> &'static str {
        match self {
            Kind::Accessibility => "accessibility",
            Kind::ScreenRecording => "screen_recording",
            Kind::FullDiskAccess => "full_disk_access",
            Kind::Automation => "automation",
        }
    }

    pub fn parse(raw: &str) -> Option<Kind> {
        Kind::ALL.into_iter().find(|k| k.id() == raw)
    }

    /// Whether macOS has a prompt for it; the others are only switched on in System Settings.
    pub fn has_prompt(self) -> bool {
        matches!(self, Kind::Accessibility | Kind::ScreenRecording)
    }

    /// The System Settings pane (Privacy & Security) where the permission is switched on.
    pub fn settings_url(self) -> &'static str {
        match self {
            Kind::Accessibility => {
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
            }
            Kind::ScreenRecording => {
                "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
            }
            Kind::FullDiskAccess => {
                "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
            }
            Kind::Automation => {
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
            }
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Status {
    Granted,
    Denied,
    Unknown,
    NotApplicable,
}

impl Status {
    pub fn id(self) -> &'static str {
        match self {
            Status::Granted => "granted",
            Status::Denied => "denied",
            Status::Unknown => "unknown",
            Status::NotApplicable => "not_applicable",
        }
    }

    #[cfg_attr(not(target_os = "macos"), allow(dead_code))]
    fn from_bool(granted: bool) -> Status {
        if granted {
            Status::Granted
        } else {
            Status::Denied
        }
    }
}

/// How the server asks the system. The platform's own, or a stand-in a test installs.
pub trait Probe: Send + Sync {
    fn platform(&self) -> &'static str;
    /// False where the permissions do not exist (every status is `not_applicable`).
    fn supported(&self) -> bool;
    fn status(&self, kind: Kind) -> Status;
    /// Shows the system's prompt for `kind` when it has one; true when it was asked to.
    fn prompt(&self, kind: Kind) -> bool;
    /// Opens `url` (a System Settings pane) on this machine; true when it was opened.
    fn open(&self, url: &str) -> bool;
    fn identity(&self) -> Value;
    /// The status as the server process itself has it, where macOS keeps an answer for the life
    /// of a process (Screen Recording); None when it is `status`'s.
    fn status_in_process(&self, _kind: Kind) -> Option<Status> {
        None
    }
    /// The menu bar helper app that shows macOS' prompts for the server's identity; None when
    /// the server does not run from its bundle.
    fn helper(&self) -> Option<PathBuf> {
        None
    }
    /// Has `helper` prompt for `kind` (then open the pane when `open_settings`); true when it was
    /// started.
    fn ask_helper(&self, _helper: &Path, _kind: Kind, _open_settings: bool) -> bool {
        false
    }
    /// The app whose entry in `kind`'s System Settings list counts for this server (module
    /// docs): `{name, path}`. None when it is not known.
    fn entry(&self, _kind: Kind) -> Option<Value> {
        None
    }
}

fn override_slot() -> &'static Mutex<Option<Arc<dyn Probe>>> {
    static SLOT: OnceLock<Mutex<Option<Arc<dyn Probe>>>> = OnceLock::new();
    SLOT.get_or_init(|| Mutex::new(None))
}

/// Tests: answer with `probe` instead of asking the system (None: the system again).
#[doc(hidden)]
pub fn set_probe_for_tests(probe: Option<Arc<dyn Probe>>) {
    *override_slot().lock().unwrap_or_else(|e| e.into_inner()) = probe;
}

fn probe() -> Arc<dyn Probe> {
    if let Some(p) = override_slot()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone()
    {
        return p;
    }
    Arc::new(SystemProbe)
}

pub fn handles(method: &str) -> bool {
    matches!(method, "server.permissions" | "server.permissions.request")
}

pub fn dispatch(method: &str, params: &Value) -> anyhow::Result<Value> {
    let probe = probe();
    match method {
        "server.permissions" => Ok(report(probe.as_ref())),
        "server.permissions.request" => request(probe.as_ref(), params),
        other => Err(anyhow::anyhow!("method_not_found: {other}")),
    }
}

pub fn report(probe: &dyn Probe) -> Value {
    let supported = probe.supported();
    let mut permissions = serde_json::Map::new();
    for kind in Kind::ALL {
        let status = if supported {
            probe.status(kind)
        } else {
            Status::NotApplicable
        };
        permissions.insert(kind.id().to_string(), json!(status.id()));
    }
    let restart_required: Vec<&str> = if supported {
        Kind::ALL
            .into_iter()
            .filter(|k| {
                permissions.get(k.id()) == Some(&json!(Status::Granted.id()))
                    && probe.status_in_process(*k) == Some(Status::Denied)
            })
            .map(Kind::id)
            .collect()
    } else {
        Vec::new()
    };
    let helper = if supported { probe.helper() } else { None };
    let mut entries = serde_json::Map::new();
    if supported {
        for kind in Kind::ALL {
            if let Some(entry) = probe.entry(kind) {
                entries.insert(kind.id().to_string(), entry);
            }
        }
    }
    json!({
        "platform": probe.platform(),
        "supported": supported,
        "permissions": permissions,
        "restart_required": restart_required,
        "helper_path": helper.map(|p| p.to_string_lossy().into_owned()),
        "identity": if supported { probe.identity() } else { Value::Null },
        "entries": entries,
    })
}

pub fn request(probe: &dyn Probe, params: &Value) -> anyhow::Result<Value> {
    let raw = params
        .get("kind")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow::anyhow!("kind required"))?;
    let kind = Kind::parse(raw).ok_or_else(|| {
        anyhow::anyhow!(
            "unknown permission kind: {raw} (one of {})",
            Kind::ALL.map(Kind::id).join(", ")
        )
    })?;
    if !probe.supported() {
        return Ok(json!({
            "kind": kind.id(),
            "status": Status::NotApplicable.id(),
            "prompted": false,
            "opened_settings": false,
        }));
    }
    let before = probe.status(kind);
    let mut prompted = false;
    let mut opened = false;
    let mut via = Value::Null;
    if before != Status::Granted {
        let open_settings = params
            .get("open_settings")
            .and_then(Value::as_bool)
            .unwrap_or(true);
        // macOS prompts for, and lists, an app with a user interface: the helper of the server's
        // bundle. It opens the pane itself after asking, so the pane shows its new entry.
        let helper = kind.has_prompt().then(|| probe.helper()).flatten();
        if helper.is_some_and(|h| probe.ask_helper(&h, kind, open_settings)) {
            prompted = true;
            opened = open_settings;
            via = json!("helper");
        } else {
            prompted = probe.prompt(kind);
            if open_settings {
                opened = probe.open(kind.settings_url());
            }
            via = json!("server");
        }
    }
    Ok(json!({
        "kind": kind.id(),
        "status": probe.status(kind).id(),
        "prompted": prompted,
        "opened_settings": opened,
        "via": via,
        "settings_url": kind.settings_url(),
        "entry": probe.entry(kind).unwrap_or(Value::Null),
    }))
}

/// The app bundle macOS files `kind` under for the program at `exe` (module docs, `entries`):
/// the bundle it runs from for Accessibility, the outermost app bundle around it for Screen
/// Recording and Full Disk Access. None for Automation and outside an app bundle.
pub fn entry_bundle(exe: &Path, kind: Kind) -> Option<PathBuf> {
    match kind {
        Kind::Accessibility => enclosing_bundle(exe),
        Kind::ScreenRecording | Kind::FullDiskAccess => {
            enclosing_bundle(exe)?;
            exe.ancestors()
                .filter(|dir| dir.extension().is_some_and(|ext| ext == "app"))
                .last()
                .map(Path::to_path_buf)
        }
        Kind::Automation => None,
    }
}

/// `{name, path}` for the app bundle at `bundle`, named as System Settings lists it: its
/// `CFBundleDisplayName` or `CFBundleName` (`info_plist`: its Info.plist, when it could be
/// read), else its file name without ".app".
pub fn entry_value(bundle: &Path, info_plist: Option<&str>) -> Value {
    let name = info_plist
        .and_then(|p| {
            plist_string(p, "CFBundleDisplayName").or_else(|| plist_string(p, "CFBundleName"))
        })
        .filter(|name| !name.is_empty())
        .or_else(|| bundle.file_stem().map(|s| s.to_string_lossy().into_owned()));
    json!({ "name": name, "path": bundle.to_string_lossy() })
}

/// The menu that owns permission requests. Current installs load the menu
/// in the server. Older installs run it as a sibling executable.
pub fn helper_bundle(exe: &Path) -> Option<PathBuf> {
    let bundle = enclosing_bundle(exe)?;
    let plist = std::fs::read_to_string(bundle.join("Contents/Info.plist")).ok()?;
    let main = plist_string(&plist, "CFBundleExecutable")?;
    if main == "Fugue Server" && bundle.join("Contents/Frameworks/libFugueServerMenu.dylib").is_file() {
        return Some(bundle);
    }
    if main.is_empty() || exe.file_name()? == std::ffi::OsStr::new(&main) {
        return None;
    }
    bundle
        .join("Contents/MacOS")
        .join(&main)
        .is_file()
        .then_some(bundle)
}

/// The arguments `open` starts the helper with for a request: a new copy (`-n`) in the
/// background (`-g`), which hands the request to a helper already running.
pub fn helper_open_arguments(helper: &Path, kind: Kind, open_settings: bool) -> Vec<String> {
    let mut args = vec![
        "-n".to_string(),
        "-g".to_string(),
        helper.to_string_lossy().into_owned(),
        "--args".to_string(),
        "--request-permission".to_string(),
        kind.id().to_string(),
    ];
    if open_settings {
        args.push("--open-settings".to_string());
    }
    args
}

/// `fugue-server --permissions-probe`: prints `<kind>=granted|denied` for the kinds a fresh
/// process can read (Accessibility, Screen Recording) and exits. The server runs it as a child,
/// whose answers are current (module docs). Some(exit code) when `args` ask for it.
pub fn run_probe_if_asked(args: &[String]) -> Option<i32> {
    if args.first().map(String::as_str) != Some(PROBE_ARGUMENT) {
        return None;
    }
    #[cfg(target_os = "macos")]
    {
        let pairs = [
            (Kind::Accessibility, mac::accessibility_trusted(false)),
            (Kind::ScreenRecording, mac::screen_capture_preflight()),
        ];
        for (kind, granted) in pairs {
            if let Some(granted) = granted {
                println!("{}={}", kind.id(), Status::from_bool(granted).id());
            }
        }
    }
    Some(0)
}

/// What `--permissions-probe` printed; kinds it did not name are left out.
pub fn parse_probe_output(output: &str) -> Vec<(Kind, Status)> {
    output
        .lines()
        .filter_map(|line| {
            let (kind, status) = line.trim().split_once('=')?;
            let kind = Kind::parse(kind)?;
            let status = match status {
                "granted" => Status::Granted,
                "denied" => Status::Denied,
                _ => return None,
            };
            Some((kind, status))
        })
        .collect()
}

/// The machine's own answers.
pub struct SystemProbe;

#[cfg(not(target_os = "macos"))]
impl Probe for SystemProbe {
    fn platform(&self) -> &'static str {
        if cfg!(windows) {
            "windows"
        } else if cfg!(target_os = "linux") {
            "linux"
        } else {
            "other"
        }
    }
    fn supported(&self) -> bool {
        false
    }
    fn status(&self, _kind: Kind) -> Status {
        Status::NotApplicable
    }
    fn prompt(&self, _kind: Kind) -> bool {
        false
    }
    fn open(&self, _url: &str) -> bool {
        false
    }
    fn identity(&self) -> Value {
        Value::Null
    }
}

#[cfg(target_os = "macos")]
impl Probe for SystemProbe {
    fn platform(&self) -> &'static str {
        "macos"
    }
    fn supported(&self) -> bool {
        true
    }
    fn status(&self, kind: Kind) -> Status {
        match kind {
            // As a program started in a terminal now gets it: asked in a fresh child.
            Kind::Accessibility | Kind::ScreenRecording => mac::fresh_statuses()
                .and_then(|all| all.into_iter().find(|(k, _)| *k == kind).map(|(_, s)| s))
                .unwrap_or_else(|| mac::in_process_status(kind)),
            Kind::FullDiskAccess => mac::full_disk_access(),
            // Only trying to send an app an Apple Event tells, and that prompts.
            Kind::Automation => Status::Unknown,
        }
    }
    fn status_in_process(&self, kind: Kind) -> Option<Status> {
        // Accessibility follows a grant in a running process; Screen Recording does not.
        (kind == Kind::ScreenRecording).then(|| mac::in_process_status(kind))
    }
    fn helper(&self) -> Option<PathBuf> {
        let exe = std::env::current_exe().ok()?;
        helper_bundle(&std::fs::canonicalize(&exe).unwrap_or(exe))
    }
    fn ask_helper(&self, helper: &Path, kind: Kind, open_settings: bool) -> bool {
        mac::spawn_and_reap(
            "/usr/bin/open",
            &helper_open_arguments(helper, kind, open_settings),
        )
    }
    fn prompt(&self, kind: Kind) -> bool {
        match kind {
            Kind::Accessibility => mac::accessibility_trusted(true).is_some(),
            Kind::ScreenRecording => mac::screen_capture_request(),
            Kind::FullDiskAccess | Kind::Automation => false,
        }
    }
    fn open(&self, url: &str) -> bool {
        mac::spawn_and_reap("/usr/bin/open", &[url.to_string()])
    }
    fn identity(&self) -> Value {
        mac::identity()
    }
    fn entry(&self, kind: Kind) -> Option<Value> {
        let exe = std::env::current_exe().ok()?;
        let bundle = entry_bundle(&std::fs::canonicalize(&exe).unwrap_or(exe), kind)?;
        let plist = std::fs::read_to_string(bundle.join("Contents/Info.plist")).ok();
        Some(entry_value(&bundle, plist.as_deref()))
    }
}

/// Where the executable at `exe` is a bundle's (`X.app/Contents/MacOS/<exe>`): that bundle.
pub fn enclosing_bundle(exe: &std::path::Path) -> Option<std::path::PathBuf> {
    let macos = exe.parent()?;
    if macos.file_name()? != "MacOS" {
        return None;
    }
    let contents = macos.parent()?;
    if contents.file_name()? != "Contents" {
        return None;
    }
    let bundle = contents.parent()?;
    (bundle.extension()? == "app").then(|| bundle.to_path_buf())
}

/// `CFBundleIdentifier` / `CFBundleName` from an XML `Info.plist` (as `scripts/build.sh` writes
/// it); None for a key it does not hold.
pub fn plist_string(xml: &str, key: &str) -> Option<String> {
    let at = xml.find(&format!("<key>{key}</key>"))?;
    let rest = &xml[at..];
    let start = rest.find("<string>")? + "<string>".len();
    let end = rest[start..].find("</string>")? + start;
    // Only the value right after the key.
    let between = &rest[format!("<key>{key}</key>").len()..start - "<string>".len()];
    if !between.trim().is_empty() {
        return None;
    }
    Some(rest[start..end].trim().to_string())
}

#[cfg(target_os = "macos")]
mod mac {
    use super::{enclosing_bundle, parse_probe_output, plist_string, Kind, Status, PROBE_ARGUMENT};
    use serde_json::{json, Value};
    use std::ffi::{c_void, CStr, CString};
    use std::os::raw::{c_char, c_int};
    use std::sync::{Mutex, OnceLock};
    use std::time::{Duration, Instant};

    /// Starts `program`, reaped off the RPC thread; true when it started.
    pub fn spawn_and_reap(program: &str, args: &[String]) -> bool {
        std::process::Command::new(program)
            .args(args)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .map(|mut child| {
                std::thread::spawn(move || {
                    let _ = child.wait();
                });
            })
            .is_ok()
    }

    /// The server process's own answer (kept by macOS for Screen Recording until it restarts).
    pub fn in_process_status(kind: Kind) -> Status {
        let granted = match kind {
            Kind::Accessibility => accessibility_trusted(false),
            Kind::ScreenRecording => screen_capture_preflight(),
            Kind::FullDiskAccess | Kind::Automation => None,
        };
        granted.map(Status::from_bool).unwrap_or(Status::Unknown)
    }

    /// Accessibility and Screen Recording as a process started now gets them: this binary run
    /// with `--permissions-probe` (a child, so the server is its responsible process). Kept for a
    /// second (the settings read every 3 s, several clients may); None when the child gave no
    /// answer in time.
    pub fn fresh_statuses() -> Option<Vec<(Kind, Status)>> {
        static CACHE: OnceLock<Mutex<Option<(Instant, Vec<(Kind, Status)>)>>> = OnceLock::new();
        let cache = CACHE.get_or_init(|| Mutex::new(None));
        if let Some((at, answer)) = cache.lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
            if at.elapsed() < Duration::from_secs(1) {
                return Some(answer.clone());
            }
        }
        let exe = std::env::current_exe().ok()?;
        let mut child = std::process::Command::new(exe)
            .arg(PROBE_ARGUMENT)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .spawn()
            .ok()?;
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            match child.try_wait() {
                Ok(Some(_)) => break,
                Ok(None) if Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(10))
                }
                _ => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return None;
                }
            }
        }
        let mut out = String::new();
        use std::io::Read;
        child.stdout.take()?.read_to_string(&mut out).ok()?;
        let answer = parse_probe_output(&out);
        if answer.is_empty() {
            return None;
        }
        *cache.lock().unwrap_or_else(|e| e.into_inner()) = Some((Instant::now(), answer.clone()));
        Some(answer)
    }

    fn symbol(library: &str, name: &str) -> Option<*mut c_void> {
        let lib = CString::new(library).ok()?;
        let name = CString::new(name).ok()?;
        // SAFETY: dlopen/dlsym with valid C strings; system frameworks stay loaded.
        unsafe {
            let handle = libc::dlopen(lib.as_ptr(), libc::RTLD_LAZY | libc::RTLD_LOCAL);
            if handle.is_null() {
                return None;
            }
            let sym = libc::dlsym(handle, name.as_ptr());
            (!sym.is_null()).then_some(sym)
        }
    }

    const APP_SERVICES: &str =
        "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices";
    const CORE_GRAPHICS: &str = "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics";
    const CORE_FOUNDATION: &str =
        "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation";

    /// `AXIsProcessTrustedWithOptions`, with the prompt when `prompt` (macOS shows it once).
    pub fn accessibility_trusted(prompt: bool) -> Option<bool> {
        type Trusted = unsafe extern "C" fn(*const c_void) -> u8;
        type Create = unsafe extern "C" fn(
            *const c_void,
            *const *const c_void,
            *const *const c_void,
            isize,
            *const c_void,
            *const c_void,
        ) -> *const c_void;
        type Release = unsafe extern "C" fn(*const c_void);
        let trusted: Trusted =
            unsafe { std::mem::transmute(symbol(APP_SERVICES, "AXIsProcessTrustedWithOptions")?) };
        if !prompt {
            // SAFETY: a null options dictionary asks without prompting.
            return Some(unsafe { trusted(std::ptr::null()) } != 0);
        }
        // SAFETY: the data symbols are CFStringRef / CFBooleanRef / callback structs exported by
        // the frameworks; the dictionary is released after the call.
        unsafe {
            let key =
                *(symbol(APP_SERVICES, "kAXTrustedCheckOptionPrompt")? as *const *const c_void);
            let yes = *(symbol(CORE_FOUNDATION, "kCFBooleanTrue")? as *const *const c_void);
            let key_callbacks = symbol(CORE_FOUNDATION, "kCFTypeDictionaryKeyCallBacks")?;
            let value_callbacks = symbol(CORE_FOUNDATION, "kCFTypeDictionaryValueCallBacks")?;
            let create: Create =
                std::mem::transmute(symbol(CORE_FOUNDATION, "CFDictionaryCreate")?);
            let release: Release = std::mem::transmute(symbol(CORE_FOUNDATION, "CFRelease")?);
            let keys = [key];
            let values = [yes];
            let options = create(
                std::ptr::null(),
                keys.as_ptr(),
                values.as_ptr(),
                1,
                key_callbacks,
                value_callbacks,
            );
            if options.is_null() {
                return None;
            }
            let answer = trusted(options) != 0;
            release(options);
            Some(answer)
        }
    }

    pub fn screen_capture_preflight() -> Option<bool> {
        type Preflight = unsafe extern "C" fn() -> u8;
        let f: Preflight = unsafe {
            std::mem::transmute(symbol(CORE_GRAPHICS, "CGPreflightScreenCaptureAccess")?)
        };
        // SAFETY: no arguments; answers from TCC without prompting.
        Some(unsafe { f() } != 0)
    }

    /// `CGRequestScreenCaptureAccess` on its own thread: it may wait for the dialog.
    pub fn screen_capture_request() -> bool {
        type Request = unsafe extern "C" fn() -> u8;
        let Some(sym) = symbol(CORE_GRAPHICS, "CGRequestScreenCaptureAccess") else {
            return false;
        };
        let addr = sym as usize;
        std::thread::spawn(move || {
            // SAFETY: the address came from dlsym for this exact signature.
            let f: Request = unsafe { std::mem::transmute(addr as *mut c_void) };
            unsafe { f() };
        });
        true
    }

    /// Full Disk Access shows in whether the user's TCC database can be opened: only a process
    /// with the permission may read it.
    pub fn full_disk_access() -> Status {
        let Some(home) = std::env::var_os("HOME") else {
            return Status::Unknown;
        };
        let db =
            std::path::Path::new(&home).join("Library/Application Support/com.apple.TCC/TCC.db");
        // While macOS asks the user about another protected folder, it lets this wait as well, for
        // as long as nobody answers; the settings ask every 3 s.
        let opened = fugue_conversations::folder_wait::within(&db, Duration::from_secs(1), {
            let db = db.clone();
            move || std::fs::File::open(db).map(|_| ())
        });
        match opened {
            Ok(Ok(())) => Status::Granted,
            Ok(Err(e)) if e.kind() == std::io::ErrorKind::PermissionDenied => Status::Denied,
            _ => Status::Unknown,
        }
    }

    /// The binary macOS holds responsible for this process (private libquarantine call, read
    /// only, looked up at run time; None when it is missing).
    fn responsible_path() -> Option<String> {
        type Responsible =
            unsafe extern "C" fn(c_int, *mut c_int, *mut u64, *mut usize, *mut c_char) -> c_int;
        // SAFETY: RTLD_DEFAULT lookup of a libSystem export.
        let sym = unsafe {
            libc::dlsym(
                libc::RTLD_DEFAULT,
                c"responsibility_get_responsible_for_pid".as_ptr(),
            )
        };
        if sym.is_null() {
            return None;
        }
        let f: Responsible = unsafe { std::mem::transmute(sym) };
        let mut pid: c_int = 0;
        let mut unique: u64 = 0;
        let mut buf = vec![0 as c_char; libc::PATH_MAX as usize + 1];
        let mut len: usize = buf.len();
        // SAFETY: every out pointer is valid for its size.
        let rc = unsafe {
            f(
                std::process::id() as c_int,
                &mut pid,
                &mut unique,
                &mut len,
                buf.as_mut_ptr(),
            )
        };
        if rc != 0 || buf[0] == 0 {
            return None;
        }
        let path = unsafe { CStr::from_ptr(buf.as_ptr()) };
        Some(path.to_string_lossy().into_owned())
    }

    fn canonical(path: &str) -> String {
        std::fs::canonicalize(path)
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_else(|_| path.to_string())
    }

    pub fn identity() -> Value {
        let exe = std::env::current_exe()
            .ok()
            .map(|p| std::fs::canonicalize(&p).unwrap_or(p));
        let bundle = exe.as_deref().and_then(enclosing_bundle);
        let plist = bundle
            .as_ref()
            .and_then(|b| std::fs::read_to_string(b.join("Contents/Info.plist")).ok());
        let responsible = responsible_path();
        let exe_str = exe.as_ref().map(|p| p.to_string_lossy().into_owned());
        let is_self = match (&responsible, &exe_str) {
            (Some(r), Some(e)) => canonical(r) == *e,
            _ => false,
        };
        json!({
            "executable": exe_str,
            "bundle_path": bundle.as_ref().map(|b| b.to_string_lossy().into_owned()),
            "bundle_id": plist.as_deref().and_then(|p| plist_string(p, "CFBundleIdentifier")),
            "bundle_name": plist.as_deref().and_then(|p| plist_string(p, "CFBundleDisplayName")
                .or_else(|| plist_string(p, "CFBundleName"))),
            "responsible_path": responsible,
            "responsible_is_self": is_self,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::{Path, PathBuf};
    use std::sync::Mutex as StdMutex;

    /// A machine whose answers the test sets, recording what was asked of it.
    pub struct FakeProbe {
        pub supported: bool,
        pub statuses: StdMutex<Vec<(Kind, Status)>>,
        pub prompts: StdMutex<Vec<Kind>>,
        pub opened: StdMutex<Vec<String>>,
        pub grant_on_prompt: bool,
        pub helper: Option<PathBuf>,
        pub helper_starts: bool,
        pub helper_asked: StdMutex<Vec<(Kind, bool)>>,
        pub in_process: Vec<(Kind, Status)>,
    }

    impl FakeProbe {
        fn new(supported: bool) -> FakeProbe {
            FakeProbe {
                supported,
                statuses: StdMutex::new(vec![
                    (Kind::Accessibility, Status::Granted),
                    (Kind::ScreenRecording, Status::Denied),
                    (Kind::FullDiskAccess, Status::Denied),
                    (Kind::Automation, Status::Unknown),
                ]),
                prompts: StdMutex::new(vec![]),
                opened: StdMutex::new(vec![]),
                grant_on_prompt: false,
                helper: None,
                helper_starts: true,
                helper_asked: StdMutex::new(vec![]),
                in_process: vec![],
            }
        }

        fn with_helper() -> FakeProbe {
            FakeProbe {
                helper: Some(PathBuf::from(
                    "/Applications/Fugue.app/Contents/Helpers/Fugue Server.app",
                )),
                ..FakeProbe::new(true)
            }
        }
    }

    impl Probe for FakeProbe {
        fn platform(&self) -> &'static str {
            if self.supported {
                "macos"
            } else {
                "linux"
            }
        }
        fn supported(&self) -> bool {
            self.supported
        }
        fn status(&self, kind: Kind) -> Status {
            self.statuses
                .lock()
                .unwrap()
                .iter()
                .find(|(k, _)| *k == kind)
                .map(|(_, s)| *s)
                .unwrap()
        }
        fn prompt(&self, kind: Kind) -> bool {
            self.prompts.lock().unwrap().push(kind);
            if self.grant_on_prompt {
                for entry in self.statuses.lock().unwrap().iter_mut() {
                    if entry.0 == kind {
                        entry.1 = Status::Granted;
                    }
                }
            }
            matches!(kind, Kind::Accessibility | Kind::ScreenRecording)
        }
        fn open(&self, url: &str) -> bool {
            self.opened.lock().unwrap().push(url.to_string());
            true
        }
        fn identity(&self) -> Value {
            json!({ "bundle_name": "Fugue Server", "responsible_is_self": true })
        }
        fn status_in_process(&self, kind: Kind) -> Option<Status> {
            self.in_process
                .iter()
                .find(|(k, _)| *k == kind)
                .map(|(_, s)| *s)
        }
        fn helper(&self) -> Option<PathBuf> {
            self.helper.clone()
        }
        fn ask_helper(&self, helper: &Path, kind: Kind, open_settings: bool) -> bool {
            assert_eq!(Some(helper), self.helper.as_deref());
            self.helper_asked
                .lock()
                .unwrap()
                .push((kind, open_settings));
            self.helper_starts
        }
        fn entry(&self, kind: Kind) -> Option<Value> {
            // As the system probe does, for a server in the helper's bundle (no Info.plist read).
            let exe = self.helper.as_ref()?.join("Contents/MacOS/fugue-server");
            Some(entry_value(&entry_bundle(&exe, kind)?, None))
        }
    }

    /// macOS files Screen Recording and Full Disk Access under the outermost app around the
    /// server, Accessibility under the bundle it runs from (tccd's log, module docs).
    #[test]
    fn the_app_to_switch_on_is_the_outer_app_for_screen_recording_and_disk_access() {
        let nested = Path::new(
            "/Applications/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/fugue-server",
        );
        let helper = Path::new("/Applications/Fugue.app/Contents/Helpers/Fugue Server.app");
        let outer = Path::new("/Applications/Fugue.app");
        assert_eq!(
            entry_bundle(nested, Kind::Accessibility).as_deref(),
            Some(helper)
        );
        assert_eq!(
            entry_bundle(nested, Kind::ScreenRecording).as_deref(),
            Some(outer)
        );
        assert_eq!(
            entry_bundle(nested, Kind::FullDiskAccess).as_deref(),
            Some(outer)
        );
        assert_eq!(entry_bundle(nested, Kind::Automation), None);

        // A server bundle on its own is the outermost one.
        let alone = Path::new("/Applications/Fugue Server.app/Contents/MacOS/fugue-server");
        for kind in [
            Kind::Accessibility,
            Kind::ScreenRecording,
            Kind::FullDiskAccess,
        ] {
            assert_eq!(
                entry_bundle(alone, kind).as_deref(),
                Some(Path::new("/Applications/Fugue Server.app")),
                "{kind:?}"
            );
        }
        // A development build, and a tool that merely lies somewhere inside an app: no bundle of
        // its own, nothing to name.
        for exe in [
            "/repo/server/target/debug/fugue-server",
            "/Applications/Fugue.app/Contents/Resources/bin/fugue-server",
        ] {
            for kind in Kind::ALL {
                assert_eq!(entry_bundle(Path::new(exe), kind), None, "{exe} {kind:?}");
            }
        }
    }

    #[test]
    fn an_entry_is_named_as_system_settings_lists_the_app() {
        let bundle = Path::new("/Applications/Fugue.app");
        let plist = "<dict><key>CFBundleName</key><string>FugueBin</string>\
                     <key>CFBundleDisplayName</key><string>Fugue Dev</string></dict>";
        assert_eq!(
            entry_value(bundle, Some(plist)),
            json!({ "name": "Fugue Dev", "path": "/Applications/Fugue.app" })
        );
        let name_only = "<dict><key>CFBundleName</key><string>FugueBin</string></dict>";
        assert_eq!(entry_value(bundle, Some(name_only))["name"], "FugueBin");
        // No readable Info.plist: the file name.
        assert_eq!(entry_value(bundle, None)["name"], "Fugue");
        assert_eq!(entry_value(bundle, Some("<dict/>"))["name"], "Fugue");
    }

    #[test]
    fn the_report_and_a_request_name_the_entry_of_each_kind() {
        let probe = FakeProbe::with_helper();
        let reply = report(&probe);
        assert_eq!(
            reply["entries"],
            json!({
                "accessibility": {
                    "name": "Fugue Server",
                    "path": "/Applications/Fugue.app/Contents/Helpers/Fugue Server.app",
                },
                "screen_recording": { "name": "Fugue", "path": "/Applications/Fugue.app" },
                "full_disk_access": { "name": "Fugue", "path": "/Applications/Fugue.app" },
            })
        );
        let asked = request(&probe, &json!({ "kind": "screen_recording" })).unwrap();
        assert_eq!(asked["entry"]["name"], "Fugue");
        let disk = request(
            &probe,
            &json!({ "kind": "full_disk_access", "open_settings": false }),
        )
        .unwrap();
        assert_eq!(disk["entry"]["path"], "/Applications/Fugue.app");
        let automation = request(
            &probe,
            &json!({ "kind": "automation", "open_settings": false }),
        )
        .unwrap();
        assert_eq!(automation["entry"], Value::Null);

        // Outside an app bundle, and where there are no such permissions: nothing to name.
        assert_eq!(report(&FakeProbe::new(true))["entries"], json!({}));
        assert_eq!(report(&FakeProbe::new(false))["entries"], json!({}));
    }

    #[test]
    fn a_request_goes_through_the_helper_which_opens_the_pane() {
        let probe = FakeProbe::with_helper();
        let asked = request(&probe, &json!({ "kind": "screen_recording" })).unwrap();
        assert_eq!(asked["via"], "helper");
        assert_eq!(asked["prompted"], true);
        assert_eq!(asked["opened_settings"], true);
        assert_eq!(
            probe.helper_asked.lock().unwrap().as_slice(),
            [(Kind::ScreenRecording, true)]
        );
        assert!(
            probe.prompts.lock().unwrap().is_empty(),
            "the server does not prompt itself"
        );
        assert!(
            probe.opened.lock().unwrap().is_empty(),
            "the helper opens the pane"
        );

        // No pane wanted: the helper is told so.
        let mut accessibility = FakeProbe::with_helper();
        accessibility.statuses.lock().unwrap()[0].1 = Status::Denied;
        accessibility.grant_on_prompt = false;
        let quiet = request(
            &accessibility,
            &json!({ "kind": "accessibility", "open_settings": false }),
        )
        .unwrap();
        assert_eq!(quiet["via"], "helper");
        assert_eq!(quiet["opened_settings"], false);
        assert_eq!(
            accessibility.helper_asked.lock().unwrap().as_slice(),
            [(Kind::Accessibility, false)]
        );
    }

    #[test]
    fn kinds_without_a_prompt_and_a_helper_that_does_not_start_fall_back_to_the_server() {
        let probe = FakeProbe::with_helper();
        let disk = request(&probe, &json!({ "kind": "full_disk_access" })).unwrap();
        assert_eq!(disk["via"], "server");
        assert_eq!(disk["prompted"], false);
        assert_eq!(disk["opened_settings"], true);
        assert!(probe.helper_asked.lock().unwrap().is_empty());
        assert_eq!(probe.opened.lock().unwrap().len(), 1);

        let broken = FakeProbe {
            helper_starts: false,
            ..FakeProbe::with_helper()
        };
        let asked = request(&broken, &json!({ "kind": "screen_recording" })).unwrap();
        assert_eq!(asked["via"], "server");
        assert_eq!(
            broken.prompts.lock().unwrap().as_slice(),
            [Kind::ScreenRecording]
        );
        assert_eq!(broken.opened.lock().unwrap().len(), 1);

        // Already granted: nobody is asked.
        let granted = request(&probe, &json!({ "kind": "accessibility" })).unwrap();
        assert!(granted["via"].is_null());
        assert_eq!(probe.helper_asked.lock().unwrap().len(), 0);
    }

    #[test]
    fn a_grant_the_server_process_does_not_have_yet_asks_for_a_restart() {
        let mut probe = FakeProbe::with_helper();
        probe.statuses.lock().unwrap()[1].1 = Status::Granted;
        probe.in_process = vec![(Kind::ScreenRecording, Status::Denied)];
        let reply = report(&probe);
        assert_eq!(reply["permissions"]["screen_recording"], "granted");
        assert_eq!(reply["restart_required"], json!(["screen_recording"]));
        assert_eq!(
            reply["helper_path"],
            "/Applications/Fugue.app/Contents/Helpers/Fugue Server.app"
        );

        probe.in_process = vec![(Kind::ScreenRecording, Status::Granted)];
        assert_eq!(report(&probe)["restart_required"], json!([]));
        // Not granted for new processes either: nothing a restart would change.
        probe.statuses.lock().unwrap()[1].1 = Status::Denied;
        probe.in_process = vec![(Kind::ScreenRecording, Status::Denied)];
        assert_eq!(report(&probe)["restart_required"], json!([]));

        let plain = report(&FakeProbe::new(true));
        assert!(plain["helper_path"].is_null());
        let linux = report(&FakeProbe::new(false));
        assert_eq!(linux["restart_required"], json!([]));
        assert!(linux["helper_path"].is_null());
    }

    #[test]
    fn the_helper_is_the_main_executable_of_the_servers_bundle() {
        let root = std::env::temp_dir().join(format!("fg-helper-{}", std::process::id()));
        let bundle = root.join("Fugue.app/Contents/Helpers/Fugue Server.app");
        let macos = bundle.join("Contents/MacOS");
        std::fs::create_dir_all(&macos).unwrap();
        std::fs::write(macos.join("fugue-server"), "").unwrap();
        let plist = |exe: &str| {
            format!("<dict>\n\t<key>CFBundleExecutable</key>\n\t<string>{exe}</string>\n</dict>")
        };
        std::fs::write(
            bundle.join("Contents/Info.plist"),
            plist("FugueServerHelper"),
        )
        .unwrap();
        let server = macos.join("fugue-server");
        assert_eq!(
            helper_bundle(&server),
            None,
            "no helper executable in the bundle"
        );
        std::fs::write(macos.join("FugueServerHelper"), "").unwrap();
        assert_eq!(helper_bundle(&server), Some(bundle.clone()));
        // The bundle's own main executable has no other helper; nor has a server in no bundle.
        assert_eq!(helper_bundle(&macos.join("FugueServerHelper")), None);
        assert_eq!(
            helper_bundle(Path::new("/usr/local/bin/fugue-server")),
            None
        );
        std::fs::write(bundle.join("Contents/Info.plist"), plist("fugue-server")).unwrap();
        assert_eq!(helper_bundle(&server), None);
        let integrated = macos.join("Fugue Server");
        std::fs::write(&integrated, "").unwrap();
        std::fs::write(bundle.join("Contents/Info.plist"), plist("Fugue Server")).unwrap();
        assert_eq!(helper_bundle(&integrated), None);
        std::fs::create_dir_all(bundle.join("Contents/Frameworks")).unwrap();
        std::fs::write(bundle.join("Contents/Frameworks/libFugueServerMenu.dylib"), "").unwrap();
        assert_eq!(helper_bundle(&integrated), Some(bundle.clone()));

        assert_eq!(
            helper_open_arguments(&bundle, Kind::Accessibility, true),
            [
                "-n",
                "-g",
                bundle.to_str().unwrap(),
                "--args",
                "--request-permission",
                "accessibility",
                "--open-settings"
            ]
        );
        assert!(
            !helper_open_arguments(&bundle, Kind::ScreenRecording, false)
                .contains(&"--open-settings".to_string())
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn the_probe_child_s_output_and_arguments() {
        assert_eq!(
            parse_probe_output("accessibility=granted\nscreen_recording=denied\n"),
            [
                (Kind::Accessibility, Status::Granted),
                (Kind::ScreenRecording, Status::Denied)
            ]
        );
        assert!(parse_probe_output("running 3 tests\nerror: Unrecognized option").is_empty());
        assert_eq!(parse_probe_output("camera=granted\nautomation=maybe"), []);
        assert_eq!(
            run_probe_if_asked(&["--state-dir".into(), "/tmp/x".into()]),
            None
        );
        assert_eq!(run_probe_if_asked(&[]), None);
    }

    #[test]
    fn the_report_lists_every_kind_with_its_status() {
        let probe = FakeProbe::new(true);
        let reply = report(&probe);
        assert_eq!(reply["platform"], "macos");
        assert_eq!(reply["supported"], true);
        assert_eq!(reply["permissions"]["accessibility"], "granted");
        assert_eq!(reply["permissions"]["screen_recording"], "denied");
        assert_eq!(reply["permissions"]["full_disk_access"], "denied");
        assert_eq!(reply["permissions"]["automation"], "unknown");
        assert_eq!(reply["identity"]["bundle_name"], "Fugue Server");
    }

    #[test]
    fn linux_and_windows_report_not_applicable_and_request_nothing() {
        let probe = FakeProbe::new(false);
        let reply = report(&probe);
        assert_eq!(reply["supported"], false);
        for kind in Kind::ALL {
            assert_eq!(reply["permissions"][kind.id()], "not_applicable");
        }
        assert!(reply["identity"].is_null());
        let asked = request(&probe, &json!({ "kind": "screen_recording" })).unwrap();
        assert_eq!(asked["status"], "not_applicable");
        assert_eq!(asked["prompted"], false);
        assert_eq!(asked["opened_settings"], false);
        assert!(probe.prompts.lock().unwrap().is_empty());
        assert!(probe.opened.lock().unwrap().is_empty());
    }

    #[test]
    fn a_request_prompts_and_opens_the_pane_unless_granted() {
        let probe = FakeProbe::new(true);
        let asked = request(&probe, &json!({ "kind": "screen_recording" })).unwrap();
        assert_eq!(asked["kind"], "screen_recording");
        assert_eq!(asked["prompted"], true);
        assert_eq!(asked["opened_settings"], true);
        assert_eq!(
            probe.opened.lock().unwrap().as_slice(),
            ["x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"]
        );

        // Already granted: nothing to ask.
        let granted = request(&probe, &json!({ "kind": "accessibility" })).unwrap();
        assert_eq!(granted["status"], "granted");
        assert_eq!(granted["prompted"], false);
        assert_eq!(granted["opened_settings"], false);
        assert_eq!(
            probe.prompts.lock().unwrap().as_slice(),
            [Kind::ScreenRecording]
        );

        // No pane when told not to; Full Disk Access has no prompt.
        let quiet = request(
            &probe,
            &json!({ "kind": "full_disk_access", "open_settings": false }),
        )
        .unwrap();
        assert_eq!(quiet["prompted"], false);
        assert_eq!(quiet["opened_settings"], false);
        assert_eq!(probe.opened.lock().unwrap().len(), 1);
    }

    #[test]
    fn a_request_reports_the_status_after_the_prompt() {
        let mut probe = FakeProbe::new(true);
        probe.grant_on_prompt = true;
        let asked = request(&probe, &json!({ "kind": "screen_recording" })).unwrap();
        assert_eq!(asked["status"], "granted");
    }

    #[test]
    fn unknown_or_missing_kinds_are_refused() {
        let probe = FakeProbe::new(true);
        let err = request(&probe, &json!({ "kind": "camera" }))
            .unwrap_err()
            .to_string();
        assert!(err.contains("unknown permission kind: camera"), "{err}");
        assert!(err.contains("screen_recording"), "{err}");
        assert!(request(&probe, &json!({})).is_err());
    }

    #[test]
    fn the_bundle_around_an_executable_and_its_plist_strings() {
        let exe = Path::new(
            "/Applications/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/fugue-server",
        );
        assert_eq!(
            enclosing_bundle(exe),
            Some(PathBuf::from(
                "/Applications/Fugue.app/Contents/Helpers/Fugue Server.app"
            ))
        );
        assert_eq!(
            enclosing_bundle(Path::new(
                "/Applications/Fugue.app/Contents/Helpers/fugue-server"
            )),
            None
        );
        assert_eq!(
            enclosing_bundle(Path::new("/usr/local/bin/fugue-server")),
            None
        );

        let xml = "<dict>\n\t<key>CFBundleDisplayName</key>\n\t<string>Fugue Server</string>\n\t<key>CFBundleIdentifier</key>\n\t<string>local.fugue.terminal.server-helper</string>\n\t<key>LSUIElement</key>\n\t<true/>\n</dict>";
        assert_eq!(
            plist_string(xml, "CFBundleIdentifier").as_deref(),
            Some("local.fugue.terminal.server-helper")
        );
        assert_eq!(
            plist_string(xml, "CFBundleDisplayName").as_deref(),
            Some("Fugue Server")
        );
        assert_eq!(plist_string(xml, "LSUIElement"), None);
        assert_eq!(plist_string(xml, "CFBundleName"), None);
    }

    #[test]
    fn every_kind_has_a_settings_pane() {
        for kind in Kind::ALL {
            assert!(kind
                .settings_url()
                .starts_with("x-apple.systempreferences:com.apple.preference.security?Privacy_"));
            assert_eq!(Kind::parse(kind.id()), Some(kind));
        }
    }

    /// The identity is read without asking TCC anything (no permission is checked or prompted).
    #[cfg(target_os = "macos")]
    #[test]
    fn the_identity_names_this_executable_and_its_responsible_process() {
        let identity = SystemProbe.identity();
        let exe = identity["executable"].as_str().expect("executable");
        assert!(Path::new(exe).is_absolute(), "{exe}");
        // A test binary is in no bundle.
        assert!(identity["bundle_path"].is_null());
        assert!(identity["responsible_is_self"].is_boolean());
        assert!(identity["responsible_path"].is_string(), "{identity}");
    }
}
