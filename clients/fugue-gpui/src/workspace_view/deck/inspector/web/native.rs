//! Each page and its WebView2 controller stay on GPUI's OLE UI thread.
//! Callbacks only update local state. The normal Agents tick picks it up
//! without recursively pumping messages or borrowing an App in a COM call.
use super::{web_url, Action, Failure, Load, Status};
use std::{
    cell::{Cell, OnceCell, RefCell},
    rc::Rc,
};
use webview2_com::{Microsoft::Web::WebView2::Win32::*, *};
use windows::{
    core::{Interface, BOOL, HSTRING, PCWSTR, PWSTR},
    Win32::Foundation::{HWND, RECT},
};
type Result<T> = windows::core::Result<T>;

fn page_error(code: COREWEBVIEW2_WEB_ERROR_STATUS) -> Failure {
    use Failure::Page;
    match code {
        COREWEBVIEW2_WEB_ERROR_STATUS_TIMEOUT => Page("连接超时。", "The connection timed out."),
        COREWEBVIEW2_WEB_ERROR_STATUS_HOST_NAME_NOT_RESOLVED => Page(
            "找不到服务器，请检查网址。",
            "Server not found. Check the address.",
        ),
        COREWEBVIEW2_WEB_ERROR_STATUS_SERVER_UNREACHABLE
        | COREWEBVIEW2_WEB_ERROR_STATUS_CANNOT_CONNECT => {
            Page("无法连接到服务器。", "Cannot connect to the server.")
        }
        COREWEBVIEW2_WEB_ERROR_STATUS_CONNECTION_RESET
        | COREWEBVIEW2_WEB_ERROR_STATUS_CONNECTION_ABORTED
        | COREWEBVIEW2_WEB_ERROR_STATUS_DISCONNECTED => {
            Page("连接已中断。", "The connection was interrupted.")
        }
        COREWEBVIEW2_WEB_ERROR_STATUS_REDIRECT_FAILED => {
            Page("页面重定向失败。", "The page could not redirect.")
        }
        COREWEBVIEW2_WEB_ERROR_STATUS_ERROR_HTTP_INVALID_SERVER_RESPONSE => Page(
            "服务器响应无效。",
            "The server returned an invalid response.",
        ),
        COREWEBVIEW2_WEB_ERROR_STATUS_CERTIFICATE_EXPIRED => {
            Page("服务器证书已过期。", "The server certificate has expired.")
        }
        COREWEBVIEW2_WEB_ERROR_STATUS_CERTIFICATE_COMMON_NAME_IS_INCORRECT
        | COREWEBVIEW2_WEB_ERROR_STATUS_CERTIFICATE_IS_INVALID
        | COREWEBVIEW2_WEB_ERROR_STATUS_CERTIFICATE_REVOKED
        | COREWEBVIEW2_WEB_ERROR_STATUS_CLIENT_CERTIFICATE_CONTAINS_ERRORS => Page(
            "无法验证网站证书。",
            "The certificate could not be verified.",
        ),
        COREWEBVIEW2_WEB_ERROR_STATUS_VALID_AUTHENTICATION_CREDENTIALS_REQUIRED
        | COREWEBVIEW2_WEB_ERROR_STATUS_VALID_PROXY_AUTHENTICATION_REQUIRED => {
            Page("需要身份验证。", "Authentication is required.")
        }
        _ => Page(
            "页面加载失败，请重试。",
            "The page failed to load. Try again.",
        ),
    }
}
struct View {
    controller: ICoreWebView2Controller,
    web: ICoreWebView2,
}
impl Drop for View {
    fn drop(&mut self) {
        unsafe {
            let _ = self.controller.Close();
        }
    }
}
#[derive(Default)]
pub(super) struct Native {
    pub private_profile: Option<String>,
    pub remote: Option<super::remote::Remote>,
    pub external: Cell<Option<String>>,
    view: OnceCell<View>,
    started: Cell<bool>,
    visible: Cell<bool>,
    rect: Cell<RECT>,
    pub focused: Cell<bool>,
    pub dirty: Cell<bool>,
    pub status: RefCell<Status>,
    pub shortcut: Cell<Option<(&'static str, bool)>>,
}

impl Native {
    pub fn for_file(remote: super::remote::Remote) -> Rc<Self> {
        Rc::new(Self {
            remote: Some(remote),
            private_profile: Some(format!("Fugue-{}", uuid::Uuid::new_v4().simple())),
            ..Default::default()
        })
    }

    pub fn start(self: &Rc<Self>, hwnd: isize) {
        if !self.started.replace(true) {
            if let Err(e) = self.begin(HWND(hwnd as _)) {
                self.failure(e);
            }
        }
    }
    pub fn show(self: &Rc<Self>, hwnd: isize, rect: [i32; 4]) {
        self.start(hwnd);
        let Some(view) = self.view.get() else {
            return;
        };
        let [left, top, right, bottom] = rect;
        let bounds = RECT {
            left,
            top,
            right,
            bottom,
        };
        if right <= left || bottom <= top {
            self.hide();
            return;
        }
        unsafe {
            if self.rect.get() != bounds {
                if view.controller.SetBounds(bounds).is_ok() {
                    self.rect.set(bounds);
                }
            }
            if !self.visible.get() && view.controller.SetIsVisible(true).is_ok() {
                self.visible.set(true);
            }
        }
    }
    pub fn hide(&self) {
        // Do not deliver an accelerator or focus event from an old view
        // after a file, modal, or different conversation took its place.
        self.focused.set(false);
        self.shortcut.set(None);
        if self.visible.replace(false) {
            if let Some(v) = self.view.get() {
                unsafe {
                    let _ = v.controller.SetIsVisible(false);
                }
            }
        }
    }
    fn failure(&self, error: windows::core::Error) {
        let mut s = self.status.borrow_mut();
        s.failure = Some(Failure::Engine(error.code().0 as u32));
        s.load = Load::Idle;
        self.dirty.set(true);
    }
    fn begin(self: &Rc<Self>, hwnd: HWND) -> Result<()> {
        let weak = Rc::downgrade(self);
        let root = crate::config::FuguePreferences::config_path().with_file_name("AgentsWebView");
        let folder = HSTRING::from(root.as_os_str());
        let handler =
            CreateCoreWebView2EnvironmentCompletedHandler::create(Box::new(move |result, env| {
                let Some(page) = weak.upgrade() else {
                    return Ok(());
                };
                let result = result
                    .and_then(|_| env.ok_or_else(windows::core::Error::empty))
                    .and_then(|env| page.create_view(hwnd, env));
                if let Err(e) = result {
                    page.failure(e);
                }
                Ok(())
            }));
        unsafe { CreateCoreWebView2EnvironmentWithOptions(PCWSTR::null(), &folder, None, &handler) }
    }
    fn create_view(self: &Rc<Self>, hwnd: HWND, env: ICoreWebView2Environment) -> Result<()> {
        let weak = Rc::downgrade(self);
        let handler = CreateCoreWebView2ControllerCompletedHandler::create(Box::new(
            move |result, controller| {
                let Some(page) = weak.upgrade() else {
                    if let Some(c) = controller {
                        unsafe {
                            let _ = c.Close();
                        }
                    }
                    return Ok(());
                };
                let result = result
                    .and_then(|_| controller.ok_or_else(windows::core::Error::empty))
                    .and_then(|c| page.install(c));
                if let Err(e) = result {
                    page.failure(e);
                }
                Ok(())
            },
        ));
        unsafe {
            if let Some(profile) = &self.private_profile {
                let env = env.cast::<ICoreWebView2Environment10>()?;
                let options = env.CreateCoreWebView2ControllerOptions()?;
                options.SetProfileName(&HSTRING::from(profile.as_str()))?;
                options.SetIsInPrivateModeEnabled(true)?;
                env.CreateCoreWebView2ControllerWithOptions(hwnd, &options, &handler)
            } else {
                env.CreateCoreWebView2Controller(hwnd, &handler)
            }
        }
    }
    fn install(self: &Rc<Self>, controller: ICoreWebView2Controller) -> Result<()> {
        unsafe {
            controller.SetIsVisible(false)?;
            let web = controller.CoreWebView2()?;
            // Never navigate an ephemeral page until the actual profile is confirmed.
            if self.private_profile.is_some() {
                let mut private = BOOL::default();
                web.cast::<ICoreWebView2_13>()?
                    .Profile()?
                    .IsInPrivateModeEnabled(&mut private)?;
                if !private.as_bool() {
                    let _ = controller.Close();
                    return Err(windows::core::Error::from(
                        windows::Win32::Foundation::E_FAIL,
                    ));
                }
            }
            if let Some(remote) = &self.remote {
                remote.install(self, &web)?;
            }
            let settings = web.Settings()?;
            settings.SetAreHostObjectsAllowed(false)?;
            settings.SetIsWebMessageEnabled(false)?;
            settings.SetIsStatusBarEnabled(false)?;
            // Let the inspector own failures and retry. Chromium's error page
            // can initiate a new request by itself while our banner is visible.
            settings.SetIsBuiltInErrorPageEnabled(false)?;
            let mut token = 0;
            let weak = Rc::downgrade(self);
            web.add_NavigationStarting(
                &NavigationStartingEventHandler::create(Box::new(move |_, args| {
                    if let Some(args) = args {
                        let mut uri = PWSTR::null();
                        args.Uri(&mut uri)?;
                        let Some(url) = web_url(&take_pwstr(uri)) else {
                            return args.SetCancel(true);
                        };
                        if let Some(page) = weak.upgrade() {
                            if let Some(remote) = &page.remote {
                                if remote.display(&url).is_none() {
                                    args.SetCancel(true)?;
                                    let mut user = BOOL::default();
                                    args.IsUserInitiated(&mut user)?;
                                    if user.as_bool() {
                                        page.external.set(Some(url));
                                        page.dirty.set(true);
                                    }
                                    return Ok(());
                                }
                            }
                            let mut id = 0;
                            args.NavigationId(&mut id)?;
                            page.status.borrow_mut().start(id, url);
                            page.dirty.set(true);
                        }
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            let weak = Rc::downgrade(self);
            web.add_ContentLoading(
                &ContentLoadingEventHandler::create(Box::new(move |_, args| {
                    if let (Some(page), Some(args)) = (weak.upgrade(), args) {
                        let mut id = 0;
                        args.NavigationId(&mut id)?;
                        let mut error_page = BOOL::default();
                        args.IsErrorPage(&mut error_page)?;
                        if !error_page.as_bool() {
                            page.status.borrow_mut().content(id);
                        }
                        page.dirty.set(true);
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            if let Ok(web2) = web.cast::<ICoreWebView2_2>() {
                let weak = Rc::downgrade(self);
                web2.add_DOMContentLoaded(
                    &DOMContentLoadedEventHandler::create(Box::new(move |_, args| {
                        if let (Some(page), Some(args)) = (weak.upgrade(), args) {
                            let mut id = 0;
                            args.NavigationId(&mut id)?;
                            page.status.borrow_mut().ready(id);
                            page.dirty.set(true);
                        }
                        Ok(())
                    })),
                    &mut token,
                )?;
            }
            let weak = Rc::downgrade(self);
            web.add_NavigationCompleted(
                &NavigationCompletedEventHandler::create(Box::new(move |_, args| {
                    if let (Some(page), Some(args)) = (weak.upgrade(), args) {
                        let mut id = 0;
                        args.NavigationId(&mut id)?;
                        let mut success = BOOL::default();
                        args.IsSuccess(&mut success)?;
                        let mut status = COREWEBVIEW2_WEB_ERROR_STATUS::default();
                        args.WebErrorStatus(&mut status)?;
                        let failure = (!success.as_bool()
                            && status != COREWEBVIEW2_WEB_ERROR_STATUS_OPERATION_CANCELED)
                            .then(|| page_error(status));
                        page.status.borrow_mut().finish(id, failure);
                        page.dirty.set(true);
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            let weak = Rc::downgrade(self);
            web.add_SourceChanged(
                &SourceChangedEventHandler::create(Box::new(move |web, args| {
                    if let Some(page) = weak.upgrade() {
                        // Fragment-only changes need not fire NavigationCompleted.
                        if let (Some(web), Some(args)) = (web, args) {
                            let mut new_doc = BOOL::default();
                            args.IsNewDocument(&mut new_doc)?;
                            if !new_doc.as_bool() {
                                let mut uri = PWSTR::null();
                                web.Source(&mut uri)?;
                                let current = web_url(&take_pwstr(uri));
                                let mut status = page.status.borrow_mut();
                                if status.load == Load::Queued
                                    && current.as_ref() == Some(&status.url)
                                {
                                    status.load = Load::Idle;
                                }
                            }
                        }
                        page.dirty.set(true);
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            let weak = Rc::downgrade(self);
            web.add_HistoryChanged(
                &HistoryChangedEventHandler::create(Box::new(move |_, _| {
                    if let Some(page) = weak.upgrade() {
                        page.dirty.set(true);
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            let weak = Rc::downgrade(self);
            web.add_DocumentTitleChanged(
                &DocumentTitleChangedEventHandler::create(Box::new(move |_, _| {
                    if let Some(page) = weak.upgrade() {
                        page.dirty.set(true);
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            web.add_NewWindowRequested(
                &NewWindowRequestedEventHandler::create(Box::new(move |web, args| {
                    if let Some(args) = args {
                        args.SetHandled(true)?;
                        let mut uri = PWSTR::null();
                        args.Uri(&mut uri)?;
                        if let (Some(web), Some(url)) = (web, web_url(&take_pwstr(uri))) {
                            web.Navigate(&HSTRING::from(url))?;
                        }
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            let weak = Rc::downgrade(self);
            controller.add_GotFocus(
                &FocusChangedEventHandler::create(Box::new(move |_, _| {
                    if let Some(page) = weak.upgrade().filter(|page| page.visible.get()) {
                        page.focused.set(true);
                        page.dirty.set(true);
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            let weak = Rc::downgrade(self);
            controller.add_AcceleratorKeyPressed(
                &AcceleratorKeyPressedEventHandler::create(Box::new(move |_, args| {
                    if let (Some(page), Some(args)) =
                        (weak.upgrade().filter(|page| page.visible.get()), args)
                    {
                        let mut key = 0;
                        args.VirtualKey(&mut key)?;
                        let mut kind = COREWEBVIEW2_KEY_EVENT_KIND::default();
                        args.KeyEventKind(&mut kind)?;
                        use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
                            GetKeyState, VK_CONTROL, VK_MENU, VK_SHIFT,
                        };
                        if kind == COREWEBVIEW2_KEY_EVENT_KIND_KEY_DOWN
                            && GetKeyState(VK_CONTROL as i32) < 0
                            && GetKeyState(VK_MENU as i32) >= 0
                        {
                            let shift = GetKeyState(VK_SHIFT as i32) < 0;
                            if let Some(name) = super::accelerator(key, shift) {
                                args.SetHandled(true)?;
                                let mut flags = 0;
                                args.KeyEventLParam(&mut flags)?;
                                if flags & (1 << 30) == 0 {
                                    page.shortcut.set(Some((name, shift)));
                                    page.dirty.set(true);
                                }
                            }
                        }
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            let _ = self.view.set(View { controller, web });
            let pending = {
                let s = self.status.borrow();
                (s.load == Load::Queued).then(|| s.url.clone())
            };
            self.dirty.set(true);
            if let Some(url) = pending {
                self.command(Action::Go(url));
            }
            Ok(())
        }
    }
    pub fn refresh(&self) {
        let Some(view) = self.view.get() else {
            return;
        };
        let mut url = PWSTR::null();
        let mut title = PWSTR::null();
        let mut back = BOOL::default();
        let mut next = BOOL::default();
        unsafe {
            let _ = view.web.Source(&mut url);
            let _ = view.web.DocumentTitle(&mut title);
            let _ = view.web.CanGoBack(&mut back);
            let _ = view.web.CanGoForward(&mut next);
        }
        let mut s = self.status.borrow_mut();
        s.sync_document(web_url(&take_pwstr(url)), take_pwstr(title));
        s.back = back.as_bool();
        s.forward = next.as_bool();
    }
    pub fn command(&self, action: Action) {
        self.dirty.set(true);
        let failed = self.status.borrow().failure.is_some();
        let action = if matches!(action, Action::Reload) && (failed || self.view.get().is_none()) {
            Action::Go(self.status.borrow().url.clone())
        } else {
            action
        };
        {
            let mut s = self.status.borrow_mut();
            match &action {
                Action::Go(url) => s.queue(url.clone()),
                Action::Reload | Action::Back | Action::Next => s.load = Load::Queued,
                Action::Stop => s.load = Load::Idle,
            }
        }
        let Some(v) = self.view.get() else {
            if failed && matches!(action, Action::Go(_)) {
                self.started.set(false);
            }
            return;
        };
        let result = unsafe {
            match action {
                Action::Go(url) => v.web.Navigate(&HSTRING::from(url)),
                Action::Back => v.web.GoBack(),
                Action::Next => v.web.GoForward(),
                Action::Stop => v.web.Stop(),
                Action::Reload => v.web.Reload(),
            }
        };
        if let Err(e) = result {
            self.failure(e);
        }
    }
    // PrintWindow on GPUI captures only the parent. Capture the actual
    // page through WebView2 as well, without sampling other apps.
    #[cfg(all(debug_assertions, feature = "visual-tests"))]
    pub fn capture(&self, parent: isize, path: std::path::PathBuf) -> Result<()> {
        use windows::Win32::{
            System::Com::{STREAM_SEEK_END, STREAM_SEEK_SET},
            UI::Shell::SHCreateMemStream,
        };
        use windows_sys::Win32::{Foundation::POINT, UI::WindowsAndMessaging::*};
        let r = self.rect.get();
        let center = POINT {
            x: (r.left + r.right) / 2,
            y: (r.top + r.bottom) / 2,
        };
        unsafe {
            let child = ChildWindowFromPointEx(
                parent as _,
                center,
                CWP_SKIPINVISIBLE | CWP_SKIPTRANSPARENT,
            );
            assert_ne!(
                IsChild(parent as _, child),
                0,
                "browser not visible in the preview"
            );
            let stream = SHCreateMemStream(None).ok_or_else(windows::core::Error::empty)?;
            let read = stream.clone();
            let handler = CapturePreviewCompletedHandler::create(Box::new(move |result| {
                result?;
                let mut size = 0;
                read.Seek(0, STREAM_SEEK_END, Some(&mut size))?;
                read.Seek(0, STREAM_SEEK_SET, None)?;
                let mut bytes = vec![0u8; size as usize];
                let mut count = 0;
                read.Read(bytes.as_mut_ptr().cast(), size as u32, Some(&mut count))
                    .ok()?;
                if count as u64 != size {
                    return Err(windows::core::Error::empty());
                }
                std::fs::write(&path, bytes).map_err(|_| windows::core::Error::empty())?;
                Ok(())
            }));
            self.view.get().unwrap().web.CapturePreview(
                COREWEBVIEW2_CAPTURE_PREVIEW_IMAGE_FORMAT_PNG,
                &stream,
                &handler,
            )
        }
    }
    #[cfg(all(debug_assertions, feature = "visual-tests"))]
    pub fn geometry(&self) -> (bool, i32, i32) {
        let r = self.rect.get();
        (self.visible.get(), r.right - r.left, r.bottom - r.top)
    }
}
