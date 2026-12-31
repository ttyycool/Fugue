//! Account metadata for the user OAuth hosted by Fugue Server. Settings
//! never requests credentials or handles a callback itself.
use super::*;
use fugue_feishu::bridge::user_oauth::{clamped_port, redirect_uri};
use std::time::Duration;

const HINT: &str = "Host your Feishu user token in Fugue so agents create docs and call user-scoped APIs as you, with automatic keepalive refresh.";
const ACCOUNT: &str = "%@ · %d scopes · Token expires %@ · Refresh expires %@";
const OPENED: &str = "Opened Feishu authorization in your browser. Complete consent to finish.";
const REFRESHED: &str = "Refreshed user OAuth for %@ (%d scopes).";
const REUSED: &str = "Reusing valid user OAuth for %@ (%d scopes).";
const REVOKED: &str = "Revoked your stored Feishu user OAuth token.";
const NOTHING: &str = "No stored Feishu user OAuth token was found.";
const FAILED: &str = "Feishu request failed";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Command {
    Status,
    Login,
    Refresh,
    Revoke,
    Copy,
}

impl Command {
    fn params(self, active: bool) -> Value {
        let mut args = json!({"auth_action":match self {
            Self::Status => "status",
            Self::Login => "login",
            Self::Refresh => "refresh",
            Self::Revoke => "revoke",
            Self::Copy => unreachable!("copy is local"),
        }});
        if self == Self::Login && active {
            args["force"] = true.into();
        }
        json!({"subcommand":"auth","args":args})
    }
}

fn expiry(value: &Value) -> String {
    let Some(date) = value.as_str().and_then(|s| {
        time::OffsetDateTime::parse(s, &time::format_description::well_known::Rfc3339).ok()
    }) else {
        return "—".into();
    };
    let date = date.to_offset(time::UtcOffset::UTC);
    #[cfg(windows)]
    {
        use std::ptr::null;
        use windows_sys::Win32::{
            Foundation::SYSTEMTIME,
            Globalization::{GetDateFormatEx, GetTimeFormatEx, DATE_SHORTDATE, TIME_NOSECONDS},
            System::Time::SystemTimeToTzSpecificLocalTime,
        };
        let utc = SYSTEMTIME {
            wYear: date.year() as u16,
            wMonth: date.month() as u16,
            wDay: date.day() as u16,
            wDayOfWeek: 0,
            wHour: date.hour() as u16,
            wMinute: date.minute() as u16,
            wSecond: date.second() as u16,
            wMilliseconds: 0,
        };
        let mut local = utc;
        let mut day = [0u16; 128];
        let mut clock = [0u16; 128];
        // Null locale and zone select the current Windows user defaults.
        unsafe {
            if SystemTimeToTzSpecificLocalTime(null(), &utc, &mut local) != 0 {
                let d = GetDateFormatEx(
                    null(),
                    DATE_SHORTDATE,
                    &local,
                    null(),
                    day.as_mut_ptr(),
                    day.len() as i32,
                    null(),
                );
                let t = GetTimeFormatEx(
                    null(),
                    TIME_NOSECONDS,
                    &local,
                    null(),
                    clock.as_mut_ptr(),
                    clock.len() as i32,
                );
                if d > 0 && t > 0 {
                    return format!(
                        "{} {}",
                        String::from_utf16_lossy(&day[..d as usize - 1]),
                        String::from_utf16_lossy(&clock[..t as usize - 1])
                    );
                }
            }
        }
    }
    format!(
        "{} {:02}:{:02} UTC",
        date.date(),
        date.hour(),
        date.minute()
    )
}

#[derive(Default)]
struct Status {
    active: bool,
    user: String,
    scopes: u64,
    expires: String,
    refresh: String,
    callback: Option<String>,
}

impl Status {
    fn read(reply: &Value) -> Self {
        let a = &reply["account"];
        Self {
            active: reply["authorized"]
                .as_bool()
                .unwrap_or_else(|| a["access_valid"] == true || a["refreshable"] == true),
            user: a["user_name"]
                .as_str()
                .or_else(|| a["open_id"].as_str())
                .unwrap_or_default()
                .into(),
            scopes: a["granted_scopes_count"]
                .as_u64()
                .or_else(|| a["granted_scopes"].as_array().map(|s| s.len() as u64))
                .unwrap_or(0),
            expires: expiry(&a["expires_at"]),
            refresh: expiry(&a["refresh_expires_at"]),
            callback: reply["redirect_uri"]
                .as_str()
                .filter(|s| !s.is_empty())
                .map(str::to_owned),
        }
    }
    fn describe(&self, key: &'static str, language: Language) -> String {
        let mut args = [&self.user, &self.expires, &self.refresh].into_iter();
        let mut pieces = language.text(key).split("%@");
        let mut text = pieces.next().unwrap().to_owned();
        for part in pieces {
            if let Some(value) = args.next() {
                text.push_str(value);
            }
            text.push_str(&part.replace("%d", &self.scopes.to_string()));
        }
        text
    }
}

fn consent_url(reply: &Value, domain: &str) -> Option<String> {
    let url = url::Url::parse(reply["auth_url"].as_str()?).ok()?;
    let host = if domain == "lark" {
        "accounts.larksuite.com"
    } else {
        "accounts.feishu.cn"
    };
    (url.scheme() == "https"
        && url.host_str() == Some(host)
        && url.port().is_none()
        && url.username().is_empty()
        && url.password().is_none()
        && url.path() == "/open-apis/authen/v1/authorize"
        && url.query().is_some())
    .then(|| url.to_string())
}

#[derive(PartialEq, Eq)]
struct BotKey {
    app: String,
    domain: String,
    owner: String,
    port: u16,
}
impl BotKey {
    fn new(bot: &Bot) -> Self {
        Self {
            app: bot.app_id.clone(),
            domain: bot.domain.clone(),
            owner: if bot.owner.is_empty() && bot.direct {
                bot.target.clone()
            } else {
                bot.owner.clone()
            },
            port: clamped_port(bot.bridge["user_oauth_callback_port"].as_i64().unwrap_or(0)),
        }
    }
}

#[derive(Default)]
pub(super) struct Panel {
    bot: Option<BotKey>,
    status: Status,
    pending: Option<(Command, Instant)>,
    loaded: Option<Instant>,
    waiting: Option<Instant>,
    copied: Option<Instant>,
    feedback: Option<(String, bool)>,
    selected: Option<(usize, String)>,
    lines: [settings_line::Line; 2],
    #[cfg(feature = "visual-tests")]
    demo: bool,
    #[cfg(feature = "visual-tests")]
    test_copy: Option<String>,
    #[cfg(feature = "visual-tests")]
    centers: [std::rc::Rc<std::cell::Cell<(f32, f32)>>; 5],
}

impl Panel {
    pub(super) fn invalidate(&mut self) {
        self.loaded = None;
    }
    fn sync(&mut self, key: Option<BotKey>) {
        if self.bot != key {
            *self = Self {
                bot: key,
                ..Default::default()
            };
        }
    }
    fn redirect(&self) -> String {
        self.status
            .callback
            .clone()
            .unwrap_or_else(|| redirect_uri(self.bot.as_ref().map_or(14580, |b| b.port)))
    }
    pub(super) fn allows(&self, command: Command) -> bool {
        self.bot.is_some()
            && (command == Command::Copy
                || (self.pending.is_none()
                    && (self.status.active || matches!(command, Command::Status | Command::Login))))
    }
    fn due(&self) -> bool {
        self.allows(Command::Status)
            && self.loaded.is_none_or(|t| {
                t.elapsed() >= Duration::from_secs(if self.waiting.is_some() { 3 } else { 60 })
            })
    }
    fn begin(&mut self, command: Command) -> (Command, Instant) {
        let key = (command, Instant::now());
        self.pending = Some(key);
        if command != Command::Status {
            self.feedback = None;
            self.waiting = None;
        }
        key
    }
    fn finish(
        &mut self,
        key: (Command, Instant),
        result: Option<Value>,
        lang: Language,
    ) -> Option<String> {
        if self.pending != Some(key) {
            return None;
        }
        self.pending = None;
        let command = key.0;
        let mut open = None;
        let reply = result
            .as_ref()
            .filter(|r| r["failure"].is_null())
            .and_then(|r| r.get("reply"))
            .filter(|r| r.is_object());
        if command == Command::Status {
            self.loaded = Some(Instant::now());
            if let Some(reply) = reply {
                let prior = self.redirect();
                let next = Status::read(reply);
                let fresh = !self.status.active
                    || self.status.user != next.user
                    || self.status.expires != next.expires
                    || self.status.refresh != next.refresh
                    || self.status.scopes != next.scopes;
                self.status = next;
                if self.redirect() != prior {
                    self.copied = None;
                    self.deselect();
                }
                if fresh && self.status.active && self.waiting.is_some() {
                    self.waiting = None;
                    self.feedback = None;
                    self.deselect();
                }
            }
            if self
                .waiting
                .is_some_and(|start| start.elapsed() >= Duration::from_secs(600))
            {
                self.waiting = None;
            }
            return None;
        }
        self.invalidate();
        let message = reply.and_then(|r| match command {
            Command::Revoke => Some(
                lang.text(if r["revoked"] == true {
                    REVOKED
                } else {
                    NOTHING
                })
                .to_owned(),
            ),
            Command::Login if r["status"] == "authorization_required" => {
                open = Some(consent_url(r, &self.bot.as_ref()?.domain)?);
                self.waiting = Some(Instant::now());
                Some(lang.text(OPENED).to_owned())
            }
            Command::Login | Command::Refresh
                if r["authorized"] == true || r["account"].is_object() =>
            {
                let label = if command == Command::Refresh || r["status"] == "refreshed" {
                    REFRESHED
                } else {
                    REUSED
                };
                Some(Status::read(r).describe(label, lang))
            }
            _ => None,
        });
        // Do not display raw errors that might contain a callback or a request URL.
        self.feedback = Some(match message {
            Some(text) => (text, false),
            None => (lang.text(FAILED).to_owned(), true),
        });
        open
    }

    pub(super) fn deselect(&mut self) {
        if let Some((i, _)) = self.selected.take() {
            self.lines[i].focus("", false);
        }
    }
}

impl State {
    pub(in crate::workspace_view) fn drag_oauth_text(&mut self, e: &MouseMoveEvent) -> bool {
        let panel = &mut self.oauth;
        panel
            .selected
            .as_ref()
            .is_some_and(|(i, text)| panel.lines[*i].drag(text, e))
    }
    pub(in crate::workspace_view) fn release_oauth_text(&mut self) {
        if let Some((i, _)) = &self.oauth.selected {
            self.oauth.lines[*i].release();
        }
    }
}

impl FugueWorkspace {
    pub(super) fn supports_bot_permissions(&self) -> bool {
        self.services.report.as_ref().is_some_and(|r| r.features.permissions)
    }
    pub(super) fn supports_oauth(&self) -> bool {
        self.services.report.as_ref().is_some_and(|r| r.features.oauth)
    }
    fn oauth_bot(&self) -> Option<BotKey> {
        if self.settings_page != SettingsTab::Integrations || !self.supports_oauth() {
            return None;
        }
        self.services.enabled_bot().map(BotKey::new)
    }
    pub(super) fn load_oauth(&mut self, cx: &mut Context<Self>) {
        let bot = self.oauth_bot();
        self.services.oauth.sync(bot);
        #[cfg(feature = "visual-tests")]
        if std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() {
            return;
        }
        if self.services.oauth.due()
            && self
                .local_server
                .as_ref()
                .is_some_and(|client| client.is_connected())
        {
            self.oauth_action(Command::Status, cx);
        }
    }
    pub(super) fn oauth_action(&mut self, command: Command, cx: &mut Context<Self>) {
        let Some(bot) = self.oauth_bot() else { return };
        let panel = &mut self.services.oauth;
        if panel.bot.as_ref() != Some(&bot) || !panel.allows(command) {
            return;
        }
        if command == Command::Copy {
            let text = panel.redirect();
            #[cfg(feature = "visual-tests")]
            if panel.demo {
                panel.test_copy = Some(text.clone());
            }
            if !cfg!(feature = "visual-tests") || std::env::var_os("FUGUE_GPUI_DEV_DIR").is_none() {
                cx.write_to_clipboard(ClipboardItem::new_string(text));
            }
            let copied = Instant::now();
            panel.copied = Some(copied);
            cx.spawn(async move |weak, cx| {
                cx.background_executor()
                    .timer(Duration::from_millis(1500))
                    .await;
                let _ = weak.update(cx, |v, cx| {
                    if v.services.oauth.copied == Some(copied) {
                        v.services.oauth.copied = None;
                        cx.notify();
                    }
                });
            })
            .detach();
            cx.notify();
            return;
        }
        let args = command.params(panel.status.active);
        #[cfg(feature = "visual-tests")]
        if std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() {
            assert!(panel.demo);
            panel.begin(command);
            cx.notify();
            return;
        }
        let Some(client) = self
            .local_server
            .clone()
            .filter(|client| client.is_connected())
        else {
            return;
        };
        let key = panel.begin(command);
        cx.notify();
        cx.spawn(async move |weak, cx| {
            let result = crate::remote::runtime()
                .spawn(async move { client.call_rpc_async("feishu.cli", args).await.ok() })
                .await
                .ok()
                .flatten();
            let _ = weak.update(cx, |v, cx| {
                if v.oauth_bot().as_ref() != Some(&bot) || v.services.oauth.pending != Some(key) {
                    return;
                }
                let panel = &mut v.services.oauth;
                if let Some(url) = panel.finish(key, result, v.prefs.language) {
                    cx.open_url(&url);
                }
                if let (Some(waiting), Some(loaded)) = (panel.waiting, panel.loaded) {
                    // Browser consent completes out of process. Wake this page
                    // even when no keypress or server settings event arrives.
                    cx.spawn(async move |weak, cx| {
                        cx.background_executor().timer(Duration::from_secs(3)).await;
                        let _ = weak.update(cx, |v, cx| {
                            if v.services.oauth.waiting == Some(waiting)
                                && v.services.oauth.loaded == Some(loaded)
                            {
                                v.services.oauth.invalidate();
                                cx.notify();
                            }
                        });
                    })
                    .detach();
                }
                cx.notify();
            });
        })
        .detach();
    }

    pub(super) fn oauth_key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        let p = &mut self.services.oauth;
        let Some((i, text)) = p.selected.as_mut() else {
            return false;
        };
        match key.key.as_str() {
            "escape" => p.deselect(),
            #[cfg(feature = "visual-tests")]
            "c" if key.modifiers.control && p.demo => {
                p.test_copy = Some(text[p.lines[*i].selected(text)].to_owned());
            }
            "a" | "c" if key.modifiers.control => {
                p.lines[*i].key(text, key, false, cx);
            }
            "left" | "right" | "home" | "end" if !key.modifiers.alt => {
                p.lines[*i].key(text, key, false, cx);
            }
            _ => return false,
        }
        cx.notify();
        true
    }

    fn oauth_label(
        &self,
        i: usize,
        text: String,
        error: bool,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let t = self.theme();
        let color = if error {
            rgb(0xe45646).into()
        } else {
            t.secondary
        };
        div()
            .id(("oauth-label", i))
            .min_w_0()
            .overflow_hidden()
            .cursor_text()
            .when(i == 0, |d| {
                d.flex_1().font_family("Consolas").h(px(16.)).child(
                    self.services.oauth.lines[i].readonly_label(
                        &text,
                        11.,
                        color,
                        t.accent_solid.opacity(0.3),
                        gpui::TextAlign::Left,
                    ),
                )
            })
            .when(i == 1, |d| {
                d.text_size(px(11.))
                    .line_height(px(14.))
                    .text_color(color)
                    .child(
                        self.services.oauth.lines[i]
                            .wrapped_label(&text, t.accent_solid.opacity(0.3)),
                    )
            })
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |v, e: &MouseDownEvent, _, cx| {
                    v.search.blur();
                    v.services.blur_line();
                    v.services.focus = None;
                    let p = &mut v.services.oauth;
                    p.selected = Some((i, text.clone()));
                    p.lines[i].down(&text, e);
                    cx.notify();
                }),
            )
            .on_mouse_down_out(cx.listener(move |v, _, _, cx| {
                if v.services
                    .oauth
                    .selected
                    .as_ref()
                    .is_some_and(|(key, _)| *key == i)
                {
                    v.services.oauth.deselect();
                    cx.notify();
                }
            }))
    }

    fn oauth_button(
        &self,
        id: &'static str,
        label: &'static str,
        command: Command,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let button = self.button(id, label, Action::OAuth(command), false, cx);
        #[cfg(feature = "visual-tests")]
        let button = {
            let center = self.services.oauth.centers[command as usize].clone();
            button.relative().child(
                gpui::canvas(
                    move |b, _, _| center.set((b.center().x.into(), b.center().y.into())),
                    |_, _, _, _| (),
                )
                .absolute()
                .inset_0(),
            )
        };
        button
    }

    pub(super) fn oauth_panel(&self, cx: &mut Context<Self>) -> gpui::Div {
        use Command::*;
        let panel = &self.services.oauth;
        let active = panel.status.active;
        let t = self.theme();
        let mark = if active {
            rgb(0x40ba63).into()
        } else {
            t.secondary.opacity(0.45)
        };
        let heading = div()
            .flex()
            .items_center()
            .gap(px(20.))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .child(self.settings_row_title("User OAuth for Agents"))
                    .child(self.detail(self.tr(HINT)).mt(px(2.))),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(5.))
                    .flex_shrink_0()
                    .child(div().size(px(7.)).rounded_full().bg(mark))
                    .child(
                        self.detail(self.tr(if active {
                            "Authorized"
                        } else {
                            "Not Authorized"
                        }))
                        .font_weight(FontWeight::MEDIUM),
                    ),
            );
        let redirect = div()
            .flex()
            .items_center()
            .gap(px(6.))
            .child(self.detail(self.tr("Redirect URI")))
            .child(self.oauth_label(0, panel.redirect(), false, cx))
            .child(self.oauth_button(
                "oauth-copy",
                if panel.copied.is_some() {
                    "Copied"
                } else {
                    "Copy"
                },
                Copy,
                cx,
            ));
        let actions = div()
            .flex()
            .items_center()
            .gap(px(8.))
            .flex_wrap()
            .child(self.oauth_button(
                "oauth-login",
                if active { "Re-authorize" } else { "Authorize" },
                Login,
                cx,
            ))
            .when(active, |row| {
                row.child(self.oauth_button(
                    "oauth-refresh",
                    if matches!(panel.pending, Some((Refresh, _))) {
                        "Refreshing…"
                    } else {
                        "Refresh"
                    },
                    Refresh,
                    cx,
                ))
                .child(self.oauth_button("oauth-revoke", "Revoke", Revoke, cx))
            });
        div()
            .py(px(10.))
            .flex()
            .flex_col()
            .gap(px(8.))
            .child(heading)
            .when(active, |d| {
                d.child(self.detail(panel.status.describe(ACCOUNT, self.prefs.language)))
            })
            .child(redirect)
            .child(actions)
            .when_some(panel.feedback.as_ref(), |d, (text, failed)| {
                d.child(self.oauth_label(1, text.clone(), *failed, cx))
            })
    }
}

#[cfg(any(test, feature = "visual-tests"))]
fn example(active: bool) -> Value {
    let mut reply =
        json!({"authorized":active,"redirect_uri":"http://127.0.0.1:14580/oauth/feishu/callback"});
    if active {
        reply["account"] = json!({"user_name":"Alex Chen", "open_id":"ou_demo", "granted_scopes_count":12,
            "expires_at":"2028-04-02T07:20:00Z","refresh_expires_at":"2028-04-09T07:20:00Z"});
    }
    json!({"reply":reply})
}

#[cfg(all(windows, feature = "visual-tests"))]
impl State {
    pub(super) fn fixture_oauth(&mut self) {
        self.report.as_mut().unwrap().features.oauth = true;
        let bot = BotKey::new(self.enabled_bot().unwrap());
        self.oauth.sync(Some(bot));
        self.oauth.demo = true;
        self.oauth.status = Status::read(&example(false)["reply"]);
        self.scroll.scroll_to_bottom();
    }
    pub(in crate::workspace_view) fn oauth_center(&self, action: &str) -> (f32, f32) {
        let command = match action {
            "copy" => Command::Copy,
            "login" => Command::Login,
            "refresh" => Command::Refresh,
            "revoke" => Command::Revoke,
            _ => unreachable!(),
        };
        assert!(self.oauth.allows(command), "disabled OAuth action {action}");
        let center = self.oauth.centers[command as usize].get();
        assert!(
            center.1 > 60. && center.1 < 559.,
            "missing {action} button at {center:?}"
        );
        center
    }
}

#[cfg(all(windows, feature = "visual-tests"))]
impl FugueWorkspace {
    pub(in crate::workspace_view) fn finish_fixture_oauth(
        &mut self,
        state: &str,
        cx: &mut Context<Self>,
    ) {
        use Command::*;
        let p = &mut self.services.oauth;
        let lang = self.prefs.language;
        assert!(p.demo);
        match state {
            "copied" => assert_eq!(p.test_copy, Some(p.redirect())),
            "login" => {
                let key = p.pending.unwrap();
                assert_eq!(key.0, Login);
                assert!(p.finish(key,Some(json!({"reply":{"status":"authorization_required",
                    "auth_url":"https://accounts.feishu.cn/open-apis/authen/v1/authorize?fixture"}})),lang).is_some());
                assert!(p.waiting.is_some());
            }
            "active" => {
                let key = p.begin(Status);
                p.finish(key, Some(example(true)), lang);
                assert!(p.status.active && p.feedback.is_none());
                p.copied = None;
            }
            "refreshing" => {
                assert_eq!(p.pending.unwrap().0, Refresh);
                assert!(
                    !p.allows(Login) && !p.allows(Refresh) && !p.allows(Revoke) && p.allows(Copy)
                );
            }
            "error" => {
                let key = p.pending.unwrap();
                assert_eq!(key.0, Refresh);
                p.finish(
                    key,
                    Some(json!({"failure":{"message":"fixture error"}})),
                    lang,
                );
                assert!(p.feedback.as_ref().unwrap().1 && p.status.active);
            }
            "success" => {
                let key = p.pending.unwrap();
                assert_eq!(key.0, Refresh);
                p.finish(key, Some(example(true)), lang);
                assert!(!p.feedback.as_ref().unwrap().1);
            }
            "zh" => {
                self.prefs.language = Language::SimplifiedChinese;
                self.prefs.dark_mode = true;
                p.feedback = None;
            }
            "revoked" => {
                let key = p.pending.unwrap();
                assert_eq!(key.0, Revoke);
                p.finish(key, Some(json!({"reply":{"revoked":true}})), lang);
                let key = p.begin(Status);
                p.finish(key, Some(example(false)), lang);
                assert!(
                    !p.status.active && !p.allows(Refresh) && !p.allows(Revoke) && p.allows(Login)
                );
            }
            _ => unreachable!(),
        }
        self.services.scroll.scroll_to_bottom();
        cx.notify();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Language::{English, SimplifiedChinese};
    fn account(app: &str) -> BotKey {
        BotKey {
            app: app.into(),
            domain: "feishu".into(),
            owner: "ou_demo".into(),
            port: 16543,
        }
    }

    #[test]
    fn status_uses_authority_and_account_fallbacks_from_the_shared_model() {
        let mut data = json!({"account":{"refreshable":true,"open_id":"ou_example","granted_scopes":["a","b"]}});
        let status = Status::read(&data);
        assert!(status.active);
        assert_eq!(
            status.describe(ACCOUNT, English),
            "ou_example · 2 scopes · Token expires — · Refresh expires —"
        );
        data["authorized"] = false.into();
        data["account"]["granted_scopes_count"] = 8.into();
        data["account"]["user_name"] = "用户%@".into();
        let inactive = Status::read(&data);
        assert!(!inactive.active);
        assert_eq!(
            inactive.describe(ACCOUNT, SimplifiedChinese),
            "用户%@ · 8 项权限 · 访问令牌过期：— · 刷新令牌过期：—"
        );
        let active = Status::read(&example(true)["reply"]);
        assert_ne!(active.expires, "—");
        assert_ne!(active.expires, active.refresh);
        assert_eq!(expiry(&json!("invalid")), "—");
    }

    #[test]
    fn auth_calls_request_only_the_needed_action_and_force_only_reauthorization() {
        for (cmd, name) in [
            (Command::Status, "status"),
            (Command::Login, "login"),
            (Command::Refresh, "refresh"),
            (Command::Revoke, "revoke"),
        ] {
            assert_eq!(
                cmd.params(false),
                json!({"subcommand":"auth","args":{"auth_action":name}})
            );
            assert_eq!(
                cmd.params(true)["args"].get("force").is_some(),
                cmd == Command::Login
            );
        }
        let mut p = Panel::default();
        p.sync(Some(account("a")));
        assert_eq!(p.redirect(), "http://127.0.0.1:16543/oauth/feishu/callback");
        let query = p.begin(Command::Status);
        p.finish(query, Some(example(true)), English);
        assert_eq!(p.redirect(), "http://127.0.0.1:14580/oauth/feishu/callback");
        assert!(p.allows(Command::Revoke));
        p.begin(Command::Refresh);
        assert!(!p.allows(Command::Login) && !p.allows(Command::Revoke) && p.allows(Command::Copy));
    }

    #[test]
    fn consent_is_scoped_to_the_current_bot_and_its_official_domain() {
        let auth = json!({"reply":{"status":"authorization_required","auth_url":"https://accounts.feishu.cn/open-apis/authen/v1/authorize?fixture"}});
        let mut p = Panel::default();
        p.sync(Some(account("a")));
        let key = p.begin(Command::Login);
        p.sync(Some(account("b")));
        assert!(p.finish(key, Some(auth.clone()), English).is_none());
        assert!(p.feedback.is_none() && p.waiting.is_none());
        let next = p.begin(Command::Login);
        assert!(p.finish(next, Some(auth.clone()), English).is_some());
        assert!(!p.status.active && p.waiting.is_some() && p.due());
        let query = p.begin(Command::Status);
        p.finish(query, Some(example(true)), English);
        assert!(p.status.active && p.feedback.is_none() && p.waiting.is_none());
        assert!(consent_url(&auth["reply"], "lark").is_none());
        let lark = json!({"auth_url":"https://accounts.larksuite.com/open-apis/authen/v1/authorize?fixture"});
        assert!(consent_url(&lark, "lark").is_some());
        for invalid in [
            "https://example.invalid/",
            "file:///tmp/data",
            "http://accounts.feishu.cn/open-apis/authen/v1/authorize?fixture",
        ] {
            assert!(consent_url(&json!({"auth_url":invalid}), "feishu").is_none());
        }
    }

    #[test]
    fn failures_keep_the_account_hide_raw_errors_and_recheck_after_changes() {
        let mut p = Panel::default();
        p.sync(Some(account("app")));
        let query = p.begin(Command::Status);
        p.finish(query, Some(example(true)), English);
        let refresh = p.begin(Command::Refresh);
        p.finish(
            refresh,
            Some(json!({"failure":{"message":"private callback details"}})),
            SimplifiedChinese,
        );
        assert_eq!(p.feedback, Some(("飞书请求失败".into(), true)));
        assert!(p.due() && p.allows(Command::Refresh));
        let revoke = p.begin(Command::Revoke);
        p.finish(revoke, Some(json!({"reply":{"revoked":true}})), English);
        assert_eq!(p.feedback, Some((REVOKED.into(), false)));
        let query = p.begin(Command::Status);
        p.finish(query, Some(example(false)), English);
        assert!(!p.allows(Command::Revoke));
        p.sync(None);
        assert!(!p.allows(Command::Copy) && p.feedback.is_none());
    }
}
