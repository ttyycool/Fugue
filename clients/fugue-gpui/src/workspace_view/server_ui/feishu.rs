//! Connected bot settings. Read the server's configuration, but send only
//! changed keys so that concurrent desktop/schedule edits survive.
use super::*;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum EditBot {
    Expand,
    Menu,
    Select(usize),
    RefreshChats,
    Audit,
    Grant,
    ApplyTarget,
    ApplyFooter,
    Test,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum BotWrite {
    Connect,
    Disable,
    Settings,
}

impl State {
    pub(super) fn begin_bot_write(&mut self, patch: &Value) -> BotWrite {
        let write = if patch["enabled"] == false {
            BotWrite::Disable
        } else if patch.get("app_secret").is_some() {
            BotWrite::Connect
        } else {
            BotWrite::Settings
        };
        self.bot_error = None;
        if write != BotWrite::Settings {
            self.options.note = None;
        }
        self.bot_write = Some((write, Instant::now()));
        write
    }

    pub(super) fn reject_bot_write(&mut self, write: BotWrite, error: anyhow::Error, lang: Language) {
        self.options.pending = None;
        self.bot_error = Some(if write == BotWrite::Connect {
            // A transport error may echo part of the credential patch.
            self.reveal_draft = false;
            self.reveal_bot_end.set(true);
            lang.text("Could not connect the bot. Check App ID and App Secret.").to_owned()
        } else {
            error.to_string()
        });
    }

    pub(super) fn finish_bot_update(&mut self, write: Option<BotWrite>, registered: bool) {
        // Registration is also used to grant scopes to the existing bot.
        let new_bot = registered && !self.options.grant;
        if registered {
            self.options.audit = None;
        }
        if new_bot || matches!(write, Some(BotWrite::Connect | BotWrite::Disable)) {
            self.bot_error = None;
            self.oauth = Default::default();
            self.options.grant_result = None;
            self.options.note = if write == Some(BotWrite::Connect) {
                self.bot().map(|bot| if bot.target.trim().is_empty() {
                    "Bot connected! Send a direct message to it in Feishu, then confirm the pairing request on this PC.".into()
                } else {
                    "Bot connected and ready.".into()
                })
            } else {
                None
            };
            self.clear_bot_secret();
            self.manual = false;
            self.reconfigure = false;
            self.transition = None;
            self.change_started = None;
            self.focus = None;
            self.cancel_scan();
        } else if registered {
            self.options.grant_result = Some(GrantResult::Checking);
            self.cancel_scan();
        }
    }
}

pub(super) struct Chat {
    pub(super) id: String,
    pub(super) name: String,
}
pub(in crate::workspace_view) fn tab_chats(client:&FugueClient)->Vec<(String,String)> {
    client.call_rpc("feishu.cli",chats_params()).ok().map(|v|chats(&v).into_iter()
        .map(|c|(c.id,c.name)).collect()).unwrap_or_default()
}
pub(super) fn chats_params() -> Value {
    json!({"subcommand":"chats","args":{}})
}
pub(super) fn chats(v: &Value) -> Vec<Chat> {
    let response = v.get("reply").unwrap_or(v);
    response["chats"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|entry| {
            let id = string(entry, "chat_id").trim();
            (!id.is_empty()).then(|| Chat {
                id: id.into(),
                name: string(entry, "name").trim().into(),
            })
        })
        .collect()
}
pub(super) struct Audit {
    status: String,
    granted: u64,
    missing: Vec<String>,
    detail: String,
}
impl Audit {
    pub(super) fn read(v: &Value) -> Self {
        Self {
            status: v["status"].as_str().unwrap_or("unavailable").into(),
            granted: v["granted_count"].as_u64().unwrap_or(0),
            missing: v["missing"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|s| s.as_str().map(str::to_owned))
                .collect(),
            detail: string(v, "detail").trim().into(),
        }
    }
    pub(super) fn unavailable(detail: String) -> Self {
        Self::read(&json!({"status":"unavailable","detail":detail}))
    }
    fn needs_attention(&self) -> bool {
        matches!(self.status.as_str(), "missing" | "needs_self_manage")
    }

    fn grant(&self, b: &Bot) -> Value {
        let mut request = json!({"domain":b.domain,"existing_app_id":b.app_id});
        if self.status == "missing" && !self.missing.is_empty() {
            request["scopes"] = json!(self.missing);
        }
        request
    }
    fn summary(&self, language: Language) -> String {
        let t = |s: &'static str| language.text(s);
        match self.status.as_str(){
            "complete"=>t("All %d required permissions enabled (including @-free group thread replies and images)").replace("%d",&self.granted.to_string()),
            "missing"=>t("%d permission(s) missing. Scan to grant them or open in Feishu Console.").replace("%d",&self.missing.len().to_string()),
            "needs_self_manage"=>t("Cannot read granted permissions automatically yet. Scan once to add missing permissions (including @-free group replies).").into(),
            "unconfigured"=>t("Check granted permissions or add missing ones in one scan").into(),
            _ if !self.detail.is_empty()=>self.detail.clone(),
            _=>t("Could not verify bot permissions.").into()
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum GrantResult {
    Checking,
    Verified,
    Incomplete,
    Failed,
}

impl Options {
    pub(super) fn accept_audit(&mut self, audit: Audit) {
        if self.grant_result == Some(GrantResult::Checking) {
            self.grant_result = Some(match audit.status.as_str() {
                "complete" => GrantResult::Verified,
                "missing" | "needs_self_manage" => GrantResult::Incomplete,
                _ => GrantResult::Failed,
            });
        }
        self.audit = Some(audit);
    }

    pub(super) fn grant_failed(&mut self) {
        self.grant_result = Some(GrantResult::Failed);
    }
}

fn scope_description(scope: &str, language: Language) -> &str {
    language.text(match scope {
        "application:application:self_manage" => "Read app granted permissions automatically",
        "im:message.group_msg" => "Read all group messages (@-free replies in bound threads)",
        "im:resource" => "Download images and media from messages",
        "im:message" => "Send and receive messages",
        "im:message:send_as_bot" => "Send cards and replies as bot",
        "im:message:readonly" => "Read quoted and forwarded messages",
        "im:message.p2p_msg:readonly" => "Receive direct messages",
        "im:message.group_at_msg:readonly" => "Receive @bot mentions in group chats",
        "im:message.reactions:write_only" => "Add typing and completion emoji reactions",
        "im:message.urgent" => "Send urgent turn notifications",
        "im:chat:read" => "Discover joined group chats",
        _ => scope,
    })
}

fn scope_url(bot: &Bot, scope: &str) -> String {
    let mut url = url::Url::parse(&integrations::console_url(&bot.domain, &bot.app_id)).unwrap();
    if !bot.app_id.trim().is_empty() {
        url.query_pairs_mut().append_pair("q", scope)
            .append_pair("op_from", "openapi").append_pair("token_type", "tenant");
    }
    url.into()
}

pub(super) fn preview(response: &Value) -> Result<String, String> {
    if response["ok"] != true {
        let msg = string(response, "message");
        return Err(if msg.is_empty() {
            "Script failed or timed out."
        } else {
            msg
        }
        .into());
    }
    let parts = response["segments"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect::<Vec<_>>();
    Ok(if parts.is_empty() {
        "Script returned no segments.".into()
    } else {
        parts.join(" · ")
    })
}

const INVALID_TARGET: &str =
    "Enter a valid Feishu Chat ID (oc_…) or Open ID (ou_…), or leave empty to pair via DM.";
fn target_patch(text: &str) -> Option<Value> {
    let id = text.trim();
    if !id.is_empty()
        && (!(4..=128).contains(&id.len())
            || !(id.starts_with("oc_") || id.starts_with("ou_"))
            || !id.bytes().all(|c| c.is_ascii_graphic()))
    {
        return None;
    }
    Some(
        json!({"receive_id":id,"receive_id_type":if id.starts_with("oc_"){"chat_id"}else{"open_id"}}),
    )
}
fn seconds(text: &str) -> i64 {
    text.trim().parse::<i64>().unwrap_or(60).clamp(10, 3600)
}
fn saved_refresh(b: &Bot) -> i64 {
    b.bridge["card_footer_extension_refresh_seconds"]
        .as_i64()
        .unwrap_or(60)
}

#[derive(Default)]
pub(super) struct Options {
    pub(super) app_id: String,
    pub(super) audit: Option<Audit>,
    pub(super) chats_loaded: bool,
    pub(super) chats_loading: bool,
    pub(super) audit_loading: bool,
    pub(super) chats: Vec<Chat>,
    pub(super) menu: Option<usize>,
    menu_y: f32,
    chat_scroll: gpui::ScrollHandle,
    pub(super) grant: bool,
    grant_result: Option<GrantResult>,
    pub(super) note: Option<String>,
    pub(super) target: String,
    pub(super) footer: String,
    pub(super) refresh: String,
    pub(super) preview: Option<Result<String, String>>,
    pub(super) pending: Option<EditBot>,
    target_dirty: bool,
    footer_dirty: bool,
    refresh_dirty: bool,
    invalid: bool,
    pub(super) expanded: bool,
    height: integrations::DisclosureHeight,
    progress: f32,
    transition: Option<(Instant, f32)>,
}

impl Options {
    pub(super) fn edited(&mut self, key: Field) {
        match key {
            Field::ChatId => {
                self.invalid = false;
                self.target_dirty = true;
                self.note = None;
            }
            Field::Footer => {
                self.footer_dirty = true;
                self.preview = None;
            }
            Field::Refresh => {
                self.refresh_dirty = true;
                self.preview = None;
            }
            _ => {}
        }
    }
    pub(super) fn animate(&mut self, window: &Window, motion: Motion, reveal: &std::cell::Cell<bool>) {
        if integrations::disclosure(
            &mut self.transition, &mut self.progress, self.expanded, 160, Instant::now(),
            motion != Motion::Off && !crate::config::reduce_motion(),
        ) {
            if self.expanded {
                reveal.set(true);
            }
            window.request_animation_frame();
        }
    }
    fn sync(&mut self, b: &Bot) -> bool {
        if b.app_id != self.app_id {
            *self = Self {
                app_id: b.app_id.clone(),
                expanded: self.expanded,
                progress: self.progress,
                ..Default::default()
            };
        }
        let pending = self.pending.take();
        let test_saved = pending == Some(EditBot::Test)
            && self.footer.trim() == string(&b.bridge, "card_footer_extension_command")
            && seconds(&self.refresh) == saved_refresh(b);
        if pending == Some(EditBot::ApplyTarget) {
            self.note=Some(if b.target.is_empty(){"Cleared target conversation. Send a direct message to the bot in Feishu to pair automatically."}else if b.direct{"Switched target to Direct Message."}else{"Switched target Chat ID to %@."}.into());
            self.target_dirty = false;
            self.invalid = false;
        }
        if matches!(pending, Some(EditBot::ApplyFooter | EditBot::Test)) {
            self.footer_dirty = false;
            self.refresh_dirty = false;
        }
        if !self.target_dirty {
            self.target = b.target.clone();
        }
        if !self.footer_dirty {
            self.footer = string(&b.bridge, "card_footer_extension_command").into();
        }
        if !self.refresh_dirty {
            self.refresh = saved_refresh(b).to_string();
        }
        test_saved
    }
    // Focus and expansion are transient. A tray request must not discard
    // edited fields even after the window has been deactivated or disconnected.
    pub(super) fn has_draft(&self, bot: Option<&Bot>) -> bool {
        if self.pending.is_some() {
            return true;
        }
        if !(self.target_dirty || self.footer_dirty || self.refresh_dirty) {
            return false;
        }
        let Some(b) = bot else { return true };
        (self.target_dirty && self.target != b.target)
            || (self.footer_dirty && self.footer != string(&b.bridge, "card_footer_extension_command"))
            || (self.refresh_dirty && self.refresh != saved_refresh(b).to_string())
    }
    fn footer_patch(&self, b: &Bot) -> Option<Value> {
        let mut fields = json!({});
        if self.footer_dirty && self.footer != string(&b.bridge, "card_footer_extension_command") {
            fields["card_footer_extension_command"] = json!(self.footer.trim());
        }
        if self.refresh_dirty && seconds(&self.refresh) != saved_refresh(b) {
            fields["card_footer_extension_refresh_seconds"] = json!(seconds(&self.refresh));
        }
        (fields != json!({})).then(|| json!({"bridge":fields}))
    }
    fn description(&self, b: &Bot, lang: Language) -> String {
        if b.availability == Availability::Paused {
            return lang.text("Sync paused").into();
        }
        if !b.paired {
            return lang
                .text("Send any message to the bot in Feishu to pair automatically")
                .into();
        }
        if b.direct {
            return lang.text("Direct Message").into();
        }
        if let Some(chat) = self
            .chats
            .iter()
            .find(|c| c.id == b.target && !c.name.is_empty())
        {
            return lang.text("Group · %@").replace("%@", &chat.name);
        }
        lang.text("Paired conversation").into()
    }
}
impl State {
    pub(in super::super) fn open_advanced(&mut self) {
        self.options.expanded = true;
        self.options.progress = 1.;
        self.options.transition = None;
    }
    pub(super) fn sync_options(&mut self) -> bool {
        self.sync_owner_label();
        let Some(bot) = self.report.as_ref().and_then(|r| r.bot.as_ref().ok()) else {
            self.options.pending = None;
            return false;
        };
        if self.options.app_id != bot.app_id {
            for key in [Field::ChatId, Field::Footer, Field::Refresh] {
                self.form_lines[key as usize] = Default::default();
            }
        }
        self.options.sync(bot)
    }
}

impl FugueWorkspace {
    pub(super) fn bot_key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        let s = &mut self.services;
        if let Some(index) = s.options.menu {
            let n = s.options.chats.len() + 2;
            match key.key.as_str() {
                "up" => s.options.menu = Some((index + n - 1) % n),
                "down" => s.options.menu = Some((index + 1) % n),
                "home" => s.options.menu = Some(0),
                "end" => s.options.menu = Some(n - 1),
                "enter" => self.bot_action(EditBot::Select(index), cx),
                _ => s.options.menu = None,
            }
            let o = &self.services.options;
            if let Some(i) = o.menu {
                o.chat_scroll.scroll_to_item(i);
            }
        } else if key.key == "enter" {
            let action = match s.focus {
                Some(Field::ChatId) => EditBot::ApplyTarget,
                Some(Field::Footer | Field::Refresh) => EditBot::ApplyFooter,
                _ => return false,
            };
            self.service_action(Action::Bot(action), cx);
        } else {
            return false;
        }
        cx.notify();
        true
    }
    pub(super) fn bot_action(&mut self, action: EditBot, cx: &mut Context<Self>) {
        use EditBot::*;
        cx.notify();
        let s = &mut self.services;
        let Some(b) = s
            .report
            .as_ref()
            .and_then(|r| r.bot.as_ref().ok())
            .filter(|b| b.availability == Availability::Enabled)
        else {
            return;
        };
        let o = &mut s.options;
        let (method, params) = match action {
            Expand => {
                o.transition = Some((Instant::now(), o.progress));
                o.expanded = !o.expanded;
                if !o.expanded {
                    self.search.cancel_advanced_target();
                }
                o.menu = None;
                return;
            }
            Menu => {
                o.menu = Some(
                    o.chats
                        .iter()
                        .position(|c| c.id == b.target)
                        .map_or(0, |i| i + 1),
                );
                o.chat_scroll.scroll_to_item(o.menu.unwrap_or(0));
                return;
            }
            Select(index) => {
                o.menu = None;
                if index == o.chats.len() + 1 {
                    self.bot_action(RefreshChats, cx);
                    return;
                }
                o.target = if index == 0 {
                    b.owner.clone()
                } else if let Some(c) = o.chats.get(index - 1) {
                    c.id.clone()
                } else {
                    return;
                };
                o.edited(Field::ChatId);
                self.bot_action(ApplyTarget, cx);
                return;
            }
            ApplyTarget => {
                let Some(patch) = target_patch(&o.target) else {
                    o.invalid = true;
                    s.focus = Some(Field::ChatId);
                    s.form_lines[Field::ChatId as usize].focus(&o.target, true);
                    return;
                };
                o.invalid = false;
                o.pending = Some(action);
                ("feishu.update_config", json!({"patch":patch}))
            }
            Test | ApplyFooter => {
                if action == Test && o.footer.trim().is_empty() {
                    return;
                }
                o.preview = None;
                if let Some(patch) = o.footer_patch(b) {
                    o.pending = Some(action);
                    ("feishu.update_config", json!({"patch":patch}))
                } else if action == Test && !s.report.as_ref().is_some_and(|r| r.features.footer_test) {
                    o.preview = Some(Err("This Fugue Server cannot test the script. Update it to test here.".into()));
                    return;
                } else if action == Test {
                    (
                        "feishu.card_footer.test",
                        json!({"command":o.footer.trim(),"refresh_seconds":seconds(&o.refresh)}),
                    )
                } else {
                    o.footer_dirty = false;
                    o.refresh_dirty = false;
                    o.sync(b);
                    return;
                }
            }
            RefreshChats => ("feishu.cli", chats_params()),
            Audit => {
                o.grant_result = None;
                ("feishu.permissions.audit", json!({}))
            }
            Grant => {
                let Some(a) = &o.audit else {
                    return;
                };
                if s.scan.active() {
                    return;
                }
                o.grant_result = None;
                o.grant = true;
                ("feishu.registration.begin", a.grant(b))
            }
        };
        self.server_request(method, params, cx);
    }
    pub(in super::super) fn bot_menu(&self, cx: &Context<Self>) -> Option<gpui::AnyElement> {
        let o = &self.services.options;
        let sel = o.menu?;
        let t = self.theme();
        let mut labels = vec![self.tr("Direct Message").to_owned()];
        labels.extend(o.chats.iter().map(|c| {
            if c.name.is_empty() {
                c.id.clone()
            } else {
                format!("{} ({})", c.name, c.id)
            }
        }));
        labels.push(self.tr("Refresh Groups").to_owned());
        let current = self.services.bot()?.target.as_str();
        let active = o
            .chats
            .iter()
            .position(|c| c.id == current)
            .map_or(0, |i| i + 1);
        let h = (labels.len() as f32 * 28. + 12.).min(295.);
        let popup = div()
            .id("chat-menu")
            .absolute()
            .right(px(28.))
            .top(px(
                (o.menu_y - 17. - 28. * active as f32).clamp(10., 555. - h)
            ))
            .w(px(283.))
            .h(px(h))
            .overflow_y_scroll()
            .track_scroll(&o.chat_scroll)
            .rounded(px(12.))
            .bg(t.raised_surface)
            .shadow_lg()
            .p(px(5.))
            .text_size(px(13.))
            .children(labels.into_iter().enumerate().map(|(i, label)| {
                div()
                    .id(("chat-option", i))
                    .flex()
                    .items_center()
                    .h(px(28.))
                    .rounded(px(7.))
                    .cursor_pointer()
                    .px(px(7.))
                    .when(i == sel, |d| {
                        d.bg(t.accent_solid).text_color(t.accent_on_solid)
                    })
                    .child(div().w(px(18.)).child(if active == i { "✓" } else { "" }))
                    .child(div().flex_1().truncate().child(label))
                    .on_hover(cx.listener(move |this, over: &bool, _, cx| {
                        if *over && this.services.options.menu.is_some() {
                            this.services.options.menu = Some(i);
                            cx.notify();
                        }
                    }))
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(move |this, _, _, cx| {
                            cx.stop_propagation();
                            this.service_action(Action::Bot(EditBot::Select(i)), cx);
                        }),
                    )
            }));
        Some(
            div()
                .absolute()
                .inset_0()
                .occlude()
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(|this, _, _, cx| {
                        this.services.options.menu = None;
                        cx.notify();
                    }),
                )
                .child(popup)
                .into_any_element(),
        )
    }
}

impl FugueWorkspace {
    pub(super) fn bot_rule(&self) -> gpui::Div {
        div().h(px(1.)).w_full().bg(self.theme().fg_alpha(0.10))
    }
    fn bot_permissions(&self, bot: &Bot, cx: &mut Context<Self>) -> gpui::Div {
        use GrantResult::*;
        let s = &self.services;
        let o = &s.options;
        let t = self.theme();
        let a = o.audit.as_ref();
        let kind = a.map_or("unconfigured", |a| a.status.as_str());
        let attention = a.is_some_and(Audit::needs_attention);
        let dot = match kind {
            "complete" => rgb(0x3eba63).into(),
            "missing" | "needs_self_manage" => rgb(0xe79829).into(),
            "unavailable" => t.secondary.opacity(0.6),
            _ => t.secondary.opacity(0.45),
        };
        let summary = if o.audit_loading {
            self.tr("Checking granted bot permissions…").to_owned()
        } else if let Some(a) = a {
            a.summary(self.prefs.language)
        } else {
            self.tr("Check granted permissions or add missing ones in one scan").to_owned()
        };
        let animate = self.prefs.motion != Motion::Off && !crate::config::reduce_motion();
        let mut row = div().flex().items_center().gap(px(10.)).child(
            div().flex_1().min_w_0()
                .child(div().flex().gap(px(6.)).items_center()
                    .child(div().size(px(7.)).rounded_full().bg(dot))
                    .child(self.tr("Bot Permissions")))
                .child(self.detail(summary).mt(px(2.))),
        );
        if o.audit_loading {
            static START: std::sync::LazyLock<Instant> = std::sync::LazyLock::new(Instant::now);
            row = row.child(hosts::applying_indicator(*START, t.secondary, animate));
        } else {
            let tip = self.tr("Recheck Permissions");
            row = row.child(div().id("check-permissions").size(px(22.))
                .rounded(px(5.)).flex().items_center().justify_center()
                .cursor_pointer().hover(move |d| d.bg(t.hover_fill()))
                .active(|d| d.opacity(0.6))
                .tooltip(move |_, cx| update_notice::detail(tip, t, cx))
                .child(hosts::symbol("M17 8A7 7 0 1 0 17 12 M17 3V8H12", t.secondary, 14.))
                .on_click(cx.listener(|v,_,_,cx| v.service_action(Action::Bot(EditBot::Audit),cx))));
        }
        if !o.grant {
            if attention || kind == "unavailable" {
                let grant = self.button("grant-permissions", "One-Click Grant", Action::Bot(EditBot::Grant), attention, cx);
                row = row.child(if attention {
                    grant.flex_row_reverse().gap(px(6.)).child(web_shell::qr_symbol(t.accent_on_solid))
                } else { grant });
            } else if kind == "unconfigured" {
                row = row.child(self.button("audit-permissions", "Check Permissions", Action::Bot(EditBot::Audit), false, cx));
            }
        }
        let mut card = div().flex().flex_col().gap(px(8.)).py(px(10.)).child(row);
        if let Some(a) = a.filter(|a| attention && !a.missing.is_empty()) {
            let mut scopes = div().flex().flex_col().gap(px(5.)).px(px(9.)).py(px(7.))
                .rounded(px(8.)).bg(t.fg_alpha(0.03)).border_1().border_color(t.fg_alpha(0.07));
            for (i, scope) in a.missing.iter().enumerate() {
                scopes = scopes.child(div().flex().items_center().gap(px(8.))
                    .child(div().flex_1().min_w_0().text_size(px(10.5)).line_height(px(14.))
                        .child(div().font_family("Consolas").font_weight(FontWeight::MEDIUM).child(scope.clone()))
                        .child(div().mt(px(1.)).text_color(t.secondary)
                            .child(scope_description(scope, self.prefs.language).to_owned())))
                    .child(self.button(("permission-scope", i), "Open", Action::Open(scope_url(bot,scope)), false, cx)
                        .h(px(20.)).px(px(8.)).text_size(px(11.))));
            }
            card = card.child(scopes);
        }
        let box_row = || div().flex().items_center().gap(px(10.)).rounded(px(8.)).p(px(8.)).bg(t.fg_alpha(0.03));
        if o.grant {
            match &s.scan {
                Scan::Starting(start) => card = card.child(box_row()
                    .child(hosts::applying_indicator(*start, t.secondary, animate))
                    .child(self.detail(self.tr("Generating Feishu permission QR code…")).flex_1())
                    .child(self.button("grant-cancel","Cancel",Action::CancelScan,false,cx))),
                Scan::Showing(reg) => card = card.child(box_row().p(px(10.)).gap(px(12.)).rounded(px(10.))
                    .child(div().size(px(148.)).flex_shrink_0().flex().items_center().justify_center()
                        .rounded(px(10.)).bg(rgb(0xffffff)).border_1().border_color(t.fg_alpha(0.14))
                        .child(sized_qr(&reg.url,136.)))
                    .child(div().flex_1().min_w_0().flex().flex_col().gap(px(6.))
                        .child(div().text_size(px(12.)).font_weight(FontWeight::SEMIBOLD)
                            .child(self.tr("Scan to grant missing permissions")))
                        .child(self.detail(self.tr("Scan with Feishu or open in browser to confirm the additional permissions for this bot.")))
                        .when(s.scan_lark == Some(true), |d| d.child(self.detail(self.tr("Switched to Lark international domain…")).text_color(t.accent_solid)))
                        .child(div().flex().flex_wrap().gap(px(8.))
                            .child(self.button("grant-open","Open in Browser",Action::Open(reg.url.clone()),true,cx))
                            .child(self.button("grant-cancel","Cancel",Action::CancelScan,false,cx))))),
                _ => {}
            }
        } else if let Some(outcome) = o.grant_result {
            match outcome {
                Failed => card = card.child(box_row()
                    .child(hosts::symbol("M10 2L19 18H1Z M10 8V12 M10 15V15.1", rgb(0xe79829).into(), 16.))
                    .child(self.detail(self.tr("Registration failed.")).flex_1())
                    .child(self.button("grant-retry","Try Again",Action::Bot(EditBot::Grant),false,cx))),
                Verified | Incomplete => card = card.child(self.detail(self.tr(if outcome == Verified {
                    "Bot permissions updated and verified."
                } else {
                    "Permissions updated; some scopes still need confirmation or admin approval in Feishu Console."
                }))),
                Checking => {}
            }
        }
        self.anchor("bot-permissions", card)
    }
    fn moved_settings(&self, schedules: bool, b: &Bot, cx: &mut Context<Self>) -> gpui::Div {
        let (label, hint, button, page) = if schedules {
            (
                "Scheduled Tasks",
                "Scheduled task settings have moved to the Scheduled Tasks page.",
                "Go to Scheduled Tasks",
                ServiceLink::Schedules,
            )
        } else {
            (
                "Relay Server",
                if b.relay {
                    "Relay enabled"
                } else {
                    "Not connected to a relay"
                },
                "Set Up in Remote Hosts",
                ServiceLink::FeishuRelay,
            )
        };
        div()
            .flex()
            .items_center()
            .gap(px(16.))
            .py(px(10.))
            .child(
                div().flex_1().min_w_0().child(self.tr(label)).child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(5.))
                        .mt(px(2.))
                        .when(!schedules, |d| {
                            d.child(div().size(px(7.)).rounded_full().bg(if b.relay {
                                rgb(0x3eba63).into()
                            } else {
                                self.theme().tertiary
                            }))
                        })
                        .child(
                            self.detail(self.tr(hint))
                                .when(schedules, |d| d.w(px(275.))),
                        ),
                ),
            )
            .child(self.button(button, button, Action::Go(page), false, cx))
    }
    pub(super) fn connected_bot(&self, b: &Bot, cx: &mut Context<Self>) -> gpui::Div {
        let s = &self.services;
        let o = &s.options;
        let enabled = b.availability == Availability::Enabled;
        let mut card = self.panel().child(
            div()
                .flex()
                .items_center()
                .gap(px(10.))
                .py(px(10.))
                .child(feishu_icon(32.))
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .child(div().font_weight(FontWeight::MEDIUM).truncate().child(
                            if b.name.is_empty() {
                                self.tr("Feishu Bot").to_string()
                            } else {
                                b.name.clone()
                            },
                        ))
                        .child(
                            self.detail(o.description(b, self.prefs.language))
                                .mt(px(2.))
                                .line_clamp(2),
                        ),
                )
                .when_some(s.bot_write, |d, (_, start)| {
                    d.child(hosts::applying_indicator(start, self.theme().secondary,
                        self.prefs.motion != Motion::Off && !crate::config::reduce_motion()))
                })
                .when(enabled, |d| {
                    d.child(self.button(
                        "change-bot",
                        if s.reconfigure {
                            "Done"
                        } else {
                            "Change Bot…"
                        },
                        Action::Reconfigure,
                        false,
                        cx,
                    ))
                })
                .child(
                    self.settings_switch("Enable Feishu", enabled, !s.loading, cx.listener(move |this, _, _, cx| {
                        this.service_action(Action::Patch(json!({"enabled":!enabled})), cx)
                    })),
                ),
        );
        if !enabled {
            return card;
        }
        if self.supports_bot_permissions() {
            card = card.child(self.bot_rule()).child(self.bot_permissions(b, cx));
        }
        for (key,title,detail,default) in [
            ("auto_bind_agent_panes","Auto-sync desktop agent sessions","Publish each agent window to Feishu and stream its terminal output in segments",true),
            ("group_session_layout","Flat chat in groups","Bind each group to one terminal tab: messages to the bot go to that tab and its output posts as ordinary messages. Use /bind and /unbind in the group, or the tab's menu. Direct messages keep topics.",false),
            ("group_mention_free","Mention-free group messages","Replies inside a session's topic and messages in a bound flat group reach the agent without @mentioning the bot. Only you and granted collaborators count; starting a session still needs an @mention.",true),
            ("show_tools","Include tool calls","Show collapsible tool call panels (shell commands, file reads, and edits) in Feishu cards",true),
            ("show_thinking","Include thinking process","Show agent reasoning and thinking summaries in Feishu cards",true),
            ("repost_finished_turn_cards","Repost finished replies","When a turn ends, its final card is sent again as a new message and the card that showed the turn's progress is recalled. Feishu shows no unread badge or @mention alert for a card that is only updated; the chat shows that the bot recalled a message.",false),
        ]{
            let (on,patch)=switch_patch(b,key,default);
            card=card.child(self.bot_rule()).child(self.toggle(title,detail,on,Action::Patch(patch),48.,cx).py(px(10.)));
            if key=="group_mention_free"&&on&&o.audit.as_ref().is_some_and(|a|a.missing.iter().any(|m|m=="im:message.group_msg")){
                card=card.child(self.detail(self.tr("Feishu only delivers these messages once the app has the im:message.group_msg scope.")).text_color(rgb(0xd7801d)).pb(px(8.)));
            }
        }
        card =
            card.child(self.bot_rule())
                .child(self.moved_settings(true, b, cx))
                .when(self.supports_oauth(), |d| {
                    d.child(self.bot_rule()).child(self.oauth_panel(cx))
                })
                .child(self.bot_rule())
                .child(self.moved_settings(false, b, cx))
                .child(self.bot_rule())
                .child(
                    div()
                        .id("feishu-advanced")
                        .flex()
                        .items_center()
                        .justify_between()
                        .h(px(38.))
                        .cursor_pointer()
                        .child(self.tr("Advanced"))
                        .child(div().text_color(self.theme().tertiary).child(
                            integrations::disclosure_chevron(o.progress),
                        ))
                        .on_click(cx.listener(|this, _, _, cx| {
                            this.service_action(Action::Bot(EditBot::Expand), cx)
                        })),
                );
        if o.progress > 0. {
            let content = div()
                .child(self.bot_rule())
                .child(self.anchor("feishu-target-chat-id", self.target_row(b, cx)))
                .child(self.bot_rule())
                .child(self.anchor("feishu-card-footer-extension", self.footer_row(b, cx)));
            card = card.child(o.height.reveal(content, o.progress));
        }
        card
    }
}

pub(super) fn switch_patch(b: &Bot, key: &str, default: bool) -> (bool, Value) {
    match key {
        "show_tools" => (b.show_tools, json!({"show_tools":!b.show_tools})),
        "show_thinking" => (b.show_thinking, json!({"show_thinking":!b.show_thinking})),
        "group_session_layout" => {
            let flat = b.bridge[key] == "flat";
            (flat, json!({"bridge":{(key):if flat{"topic"}else{"flat"}}}))
        }
        _ => {
            let on = b.bridge[key].as_bool().unwrap_or(default);
            (on, json!({"bridge":{(key):!on}}))
        }
    }
}

impl FugueWorkspace {
    fn bot_field(
        &self,
        key: Field,
        value: &str,
        hint: &'static str,
        cx: &Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let t = self.theme();
        let active = self.services.focus == Some(key);
        div()
            .id(("bot-field", key as usize))
            .h(px(24.))
            .min_w_0()
            .border_1()
            .rounded(px(6.))
            .border_color(if active { t.accent_solid } else { t.border })
            .bg(t.surface)
            .cursor_text()
            .px(px(7.))
            .flex()
            .items_center()
            .font_family(crate::typography::default_family())
            .overflow_hidden()
            .child(self.services.form_lines[key as usize].field(
                value, self.tr(hint), active, false, key != Field::Footer, 12., t,
            ))
            .on_mouse_down(MouseButton::Left, cx.listener(move |this, e, _, cx| {
                this.service_field_down(key, e, cx);
            }))
    }
    fn target_row(&self, b: &Bot, cx: &mut Context<Self>) -> gpui::Div {
        let o = &self.services.options;
        let dirty = o.target.trim() != b.target;
        div().py(px(10.)).flex().flex_col().gap(px(6.))
            .child(div().flex().gap(px(14.)).items_center()
                .child(div().flex_1().min_w_0().child(self.tr("Target Chat ID"))
                    .child(self.detail(self.tr("Defaults to Direct Message. Enter a group Chat ID (oc_…) or Open ID (ou_…) to override.")).mt(px(2.))))
                .child(div().flex().items_center().w(px(220.))
                    .child(self.bot_field(Field::ChatId,&o.target,"ou_… / oc_…",cx).flex_1())
                    .child(div().id("chat-chooser").w(px(22.)).h(px(24.)).flex().flex_col().items_center().justify_center()
                        .cursor_pointer().child(crate::chrome::chevron("up",6.)).child(crate::chrome::chevron("down",6.))
                        .on_mouse_down(MouseButton::Left,cx.listener(|this,e:&MouseDownEvent,_,cx|{
                            this.services.options.menu_y=e.position.y.into();
                            this.service_action(Action::Bot(EditBot::Menu),cx);
                        })))))
            .when(dirty||o.invalid,|d|d.child(div().flex().items_center().gap(px(8.))
                .child(div().flex_1().min_w_0().when(o.invalid,|err|err.child(self.detail(self.tr(INVALID_TARGET)).w(px(380.)).text_color(rgb(0xe45646)))))
                .when(dirty,|d|d.child(self.button("apply-target","Apply",Action::Bot(EditBot::ApplyTarget),true,cx)))))
    }
    fn footer_row(&self, b: &Bot, cx: &mut Context<Self>) -> gpui::Div {
        let o = &self.services.options;
        let dirty = o.footer_patch(b).is_some();
        let hint = r#"Run a local script in the background and append its output (1–4 lines or {"segments":[…]}) to Feishu card footers. Receives FUGUE_FEISHU_AGENT, SESSION_ID, CWD, MODEL, CTX_PCT, and ELAPSED_SEC."#;
        div()
            .py(px(10.))
            .flex()
            .flex_col()
            .gap(px(8.))
            .child(
                div()
                    .child(self.tr("Custom card footer script"))
                    .child(self.detail(self.tr(hint)).mt(px(2.))),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .child(
                        self.bot_field(
                            Field::Footer,
                            &o.footer,
                            "~/.fugue/scripts/card-footer.sh",
                            cx,
                        )
                        .flex_1(),
                    )
                    .child(self.detail(self.tr("Refresh (s)")))
                    .child(
                        self.bot_field(Field::Refresh, &o.refresh, "60", cx)
                            .w(px(52.)),
                    ),
            )
            .child(
                div()
                    .flex()
                    .gap(px(8.))
                    .items_center()
                    .when(dirty, |d| {
                        d.child(self.button(
                            "apply-footer",
                            "Apply",
                            Action::Bot(EditBot::ApplyFooter),
                            false,
                            cx,
                        ))
                    })
                    .child(
                        self.button(
                            "test-footer",
                            "Test Script",
                            Action::Bot(EditBot::Test),
                            false,
                            cx,
                        )
                        .when(o.footer.trim().is_empty(), |d| d.opacity(0.45)),
                    )
                    .when_some(o.preview.as_ref(), |d, r| {
                        let text = match r {
                            Ok(v) | Err(v) => v,
                        };
                        d.child(
                            self.detail(self.prefs.language.text(text).to_owned())
                                .flex_1()
                                .min_w_0()
                                .font_family(crate::typography::default_family())
                                .line_clamp(2)
                                .when(r.is_err(), |d| d.text_color(rgb(0xe45646))),
                        )
                    }),
            )
    }
}

#[cfg(all(windows, feature = "visual-tests"))]
impl FugueWorkspace {
    pub(in crate::workspace_view) fn fixture_bot_heights(&self) -> [Option<f32>; 3] {
        let s = &self.services;
        [s.options.height.measured(), s.change_height.measured(), s.manual_height.measured()]
    }

    pub(super) fn fixture_bot(&mut self, state: &str, cx: &mut Context<Self>) {
        let mut r = Report::empty();
        if state == "unsupported" {
            r.features = Default::default();
        }
        let waiting = state == "waiting";
        self.prefs.language = if state == "zh" {
            Language::SimplifiedChinese
        } else {
            Language::English
        };
        self.prefs.dark_mode = state == "dark";
        r.bot = Bot::new(
            json!({"enabled":state!="paused","app_id":"demo","app_secret":"fixture",
            "owner_open_id":"ou_example","receive_id":if waiting{""}else{"oc_studio"},
            "receive_id_type":"chat_id","show_thinking":false,
            "bridge":{"group_session_layout":"flat"}}),
            json!({"bot_name":"Fugue","connection_state":"connected"}),
        );
        let s = &mut self.services;
        s.report = Some(r);
        s.sync_options();
        s.options.chats_loaded = true;
        s.options.chats = chats(
            &json!({"reply":{"chats":[{"chat_id":"oc_studio","name":"Design Studio"},{"chat_id":"oc_release","name":"Release Notes"}]}}),
        );
        s.options.audit = Some(Audit::read(
            &if matches!(state, "missing" | "grant" | "zh") {
                json!({"status":"missing","missing":["im:message.group_msg","im:resource"]})
            } else {
                json!({"status":"complete","granted_count":12})
            },
        ));
        match state {
            "checking" => s.options.audit_loading = true,
            "unavailable" => s.options.audit = Some(Audit::unavailable(String::new())),
            "unchecked" => s.options.audit = Some(Audit::read(&json!({"status":"unconfigured"}))),
            "grant-start" | "grant-failed" => {
                s.options.audit = Some(Audit::read(&json!({"status":"needs_self_manage"})));
                if state == "grant-start" {
                    s.options.grant = true;
                    s.begin_scan();
                    s.scan_request = true;
                    s.loading = true;
                } else {
                    s.options.grant_failed();
                }
            }
            "grant-verified" => s.options.grant_result = Some(GrantResult::Verified),
            _ => {}
        }
        if state == "oauth" {
            self.services.fixture_oauth();
            return;
        }
        if state == "collaborators" {
            self.fixture_grants();
            return;
        }
        if matches!(state, "change" | "change-editor") {
            self.service_action(Action::Reconfigure, cx);
            assert_eq!(self.services.app_id, "demo");
            assert!(self.services.secret.is_empty());
            if state == "change-editor" {
                self.service_action(Action::Manual, cx);
                assert!(self.services.manual);
                assert_eq!(self.services.app_id, "demo");
                assert_eq!(self.services.focus, Some(Field::AppId));
            }
            return;
        }
        if state == "grant" {
            s.options.grant = true;
            s.scan_lark = Some(true);
            s.scan = Scan::Showing(Registration {
                id: String::new(),
                url: "https://example.invalid/fixture-approval".into(),
                seconds: 60,
            });
        }
        if matches!(
            state,
            "advanced" | "groups" | "invalid" | "draft" | "preview" | "failed" | "unsupported" | "dark"
        ) {
            self.service_action(Action::Bot(EditBot::Expand), cx);
            self.services.reveal_bot_end.set(true);
            match state {
                "groups" => {
                    self.services.options.menu_y = 356.;
                    self.service_action(Action::Bot(EditBot::Menu), cx);
                    assert!(self.bot_key(&gpui::Keystroke::parse("down").unwrap(), cx));
                    assert_eq!(self.services.options.menu, Some(2));
                }
                "invalid" => {
                    self.service_action(Action::Focus(Field::ChatId), cx);
                    self.server_key(&gpui::Keystroke::parse("ctrl-a").unwrap(), cx);
                    self.services.insert("invalid target");
                    self.server_key(&gpui::Keystroke::parse("enter").unwrap(), cx);
                    assert!(self.services.options.invalid);
                }
                "unsupported" => {
                    self.services.options.footer = "example-footer".into();
                    self.service_action(Action::Bot(EditBot::Test), cx);
                    assert!(matches!(&self.services.options.preview, Some(Err(message))
                        if message.starts_with("This Fugue Server cannot test")));
                    assert!(!self.services.loading);
                }
                "draft" | "preview" | "failed" => {
                    self.service_action(Action::Focus(Field::Footer), cx);
                    self.services.insert("example-footer");
                    self.server_key(&gpui::Keystroke::parse("tab").unwrap(), cx);
                    self.server_key(&gpui::Keystroke::parse("ctrl-a").unwrap(), cx);
                    self.services.insert("45");
                    let s = &mut self.services;
                    assert!(s.focus == Some(Field::Refresh));
                    assert_eq!(s.options.refresh, "45");
                    if state != "draft" {
                        s.blur();
                        s.options.footer_dirty = false;
                        s.options.refresh_dirty = false;
                        s.options.preview = Some(preview(&if state == "preview" {
                            json!({"ok":true,"segments":["Project A","1m 24s"]})
                        } else {
                            json!({"ok":false,"message":"Script failed or timed out."})
                        }));
                    }
                }
                _ => {}
            }
        } else {
            self.search.target.set(Some("feishu-bridge"));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bot() -> Bot {
        Bot::new(json!({"enabled":true,"app_id":"demo","app_secret":"fixture","receive_id":"oc_first",
            "receive_id_type":"chat_id","bridge":{"group_session_layout":"flat","group_mention_free":false}}),
            json!({"connection_state":"connected"})).unwrap()
    }

    #[test]
    fn grant_links_and_scopes_follow_the_current_bot() {
        let mut b = bot();
        b.domain = "lark".into();
        b.app_id = "cli/a?".into();
        let url = url::Url::parse(&scope_url(&b, "im:message.group_msg")).unwrap();
        assert_eq!(url.host_str(), Some("open.larksuite.com"));
        assert_eq!(url.path(), "/app/cli%2Fa%3F/auth");
        assert_eq!(url.query_pairs().next().unwrap().1, "im:message.group_msg");
        let audit=Audit::read(&json!({"status":"missing","missing":["im:resource"]}));
        assert!(audit.needs_attention());
        assert_eq!(audit.grant(&b), json!({"existing_app_id":"cli/a?","domain":"lark","scopes":["im:resource"]}));
        assert_eq!(scope_description("im:resource",Language::SimplifiedChinese),"下载消息中的图片等媒体资源");
        assert_eq!(scope_description("unknown",Language::English),"unknown");
        assert!(Audit::read(&json!({"status":"needs_self_manage"})).grant(&b).get("scopes").is_none());
        assert_eq!(Audit::read(&json!({"detail":"  "})).summary(Language::English),"Could not verify bot permissions.");
    }

    #[test]
    fn grant_rechecks_permissions_before_showing_verified() {
        for (kind, expected) in [
            ("complete",GrantResult::Verified),
            ("missing",GrantResult::Incomplete),
            ("needs_self_manage",GrantResult::Incomplete),
            ("unavailable",GrantResult::Failed),
        ] {
            let mut page = State::default();
            page.options.grant = true;
            page.begin_scan();
            page.finish_bot_update(None,true);
            assert_eq!(page.options.grant_result,Some(GrantResult::Checking));
            assert!(!page.scan.active() && !page.options.grant);
            page.options.accept_audit(Audit::read(&json!({"status":kind})));
            assert_eq!(page.options.grant_result,Some(expected));
        }
    }

    #[test]
    fn settings_and_grants_leave_the_bot_editor_intact() {
        let mut s = State { manual: true, reconfigure: true, secret: "draft".into(),
            app_id: "edited".into(), ..Default::default() };
        s.begin_scan();
        for patch in [json!({"receive_id":"oc_next"}), json!({"bridge":{"group_mention_free":true}})] {
            let kind = s.begin_bot_write(&patch);
            assert_eq!(kind, BotWrite::Settings);
            s.finish_bot_update(Some(kind), false);
        }
        s.finish_bot_update(None, false);
        assert!(s.scan.active());
        s.options.grant = true;
        s.finish_bot_update(None, true);
        assert!(!s.scan.active() && !s.options.grant);
        assert!(s.manual && s.reconfigure && s.can_connect());
        assert_eq!(s.secret, "draft");
        assert_eq!(s.app_id, "edited");
    }

    #[test]
    fn connecting_disabling_disconnecting_and_registering_clear_sensitive_fields() {
        for (patch, kind) in [
            (json!({"app_secret":"new","enabled":true}), Some(BotWrite::Connect)),
            (json!({"enabled":false}), Some(BotWrite::Disable)),
            (json!({"app_secret":"","enabled":false}), Some(BotWrite::Disable)),
            (Value::Null, None),
        ] {
            let mut s = State { manual: true, reconfigure: true, reveal_draft: true,
                focus: Some(Field::Secret), ..Default::default() };
            s.insert("draft");
            let write = patch.is_object().then(|| s.begin_bot_write(&patch));
            assert_eq!(write, kind);
            s.finish_bot_update(write, write.is_none());
            assert!(!s.manual && !s.reconfigure && s.secret.is_empty() && !s.reveal_draft);
            assert!(s.focus.is_none() && !s.form_lines[Field::Secret as usize].can_undo());
        }
    }

    #[test]
    fn manual_success_uses_the_confirmed_target_instead_of_the_draft() {
        let mut s = State::default();
        let mut report = Report::empty();
        report.bot = Ok(bot());
        s.report = Some(report);
        s.finish_bot_update(Some(BotWrite::Connect), false);
        assert_eq!(s.options.note.as_deref(), Some("Bot connected and ready."));
        s.report.as_mut().unwrap().bot.as_mut().unwrap().target.clear();
        s.finish_bot_update(Some(BotWrite::Connect), false);
        assert!(s.options.note.as_ref().unwrap().contains("pairing request on this PC"));
        s.finish_bot_update(Some(BotWrite::Disable), false);
        assert!(s.options.note.is_none());
    }

    #[test]
    fn failed_connection_can_retry_without_echoing_the_secret() {
        let mut s = State { manual: true, reconfigure: true, reveal_draft: true,
            app_id: "draft".into(), secret: "sensitive".into(), ..Default::default() };
        s.reject_bot_write(BotWrite::Connect, anyhow::anyhow!("sensitive"), Language::SimplifiedChinese);
        assert!(s.can_connect() && !s.reveal_draft && s.error.is_none());
        assert_eq!(s.bot_error.as_deref(), Some("无法连接机器人，请检查 App ID 和 App Secret。"));
        s.begin_bot_write(&json!({"app_secret":"sensitive"}));
        assert!(s.bot_error.is_none());
        s.leave();
        assert!(s.bot_write.is_none() && s.secret.is_empty());
    }

    #[test]
    fn closing_disclosures_do_not_accept_hidden_input() {
        let mut s = State { progress: 0.5, ..Default::default() };
        s.options.progress = 0.5;
        for field in [Field::AppId, Field::Secret, Field::ChatId, Field::Footer, Field::Refresh] {
            assert!(!s.allows_action(&Action::Focus(field)));
        }
        s.manual = true;
        s.options.expanded = true;
        for field in [Field::AppId, Field::Secret, Field::ChatId, Field::Footer, Field::Refresh] {
            assert!(s.allows_action(&Action::Focus(field)));
        }
    }

    #[test]
    fn targets_are_validated_before_any_request() {
        assert_eq!(
            target_patch(" "),
            Some(json!({"receive_id":"","receive_id_type":"open_id"}))
        );
        assert_eq!(
            target_patch(" oc_abc "),
            Some(json!({"receive_id":"oc_abc","receive_id_type":"chat_id"}))
        );
        assert_eq!(
            target_patch("ou_abc").unwrap()["receive_id_type"],
            "open_id"
        );
        for v in [
            "oc_",
            "oc_ a",
            "ou_表单",
            "oc_has\nline",
            "test-id",
            &format!("oc_{}", "x".repeat(126)),
        ] {
            assert!(target_patch(v).is_none(), "{v}");
        }
        let mut o = Options::default();
        let b = bot();
        o.sync(&b);
        o.chats = chats(
            &json!({"reply":{"chats":[{"chat_id":"oc_first","name":"Design"},{"name":"invalid"}]}}),
        );
        assert_eq!(o.chats.len(), 1);
        assert_eq!(o.description(&b, Language::English), "Group · Design");
        assert_eq!(chats(&json!({"chats":[{"chat_id":"oc_last"}]})).len(), 1);
    }

    #[test]
    fn switches_send_only_the_selected_option() {
        let b = bot();
        assert_eq!(
            switch_patch(&b, "group_session_layout", false),
            (true, json!({"bridge":{"group_session_layout":"topic"}}))
        );
        assert_eq!(
            switch_patch(&b, "group_mention_free", true),
            (false, json!({"bridge":{"group_mention_free":true}}))
        );
        assert_eq!(
            switch_patch(&b, "show_tools", true),
            (true, json!({"show_tools":false}))
        );
        assert_eq!(
            switch_patch(&b, "repost_finished_turn_cards", false),
            (false, json!({"bridge":{"repost_finished_turn_cards":true}}))
        );
        let audit = Audit::read(&json!({"status":"missing","missing":["im:resource"]}));
        assert_eq!(
            audit.grant(&b),
            json!({"existing_app_id":"demo","scopes":["im:resource"],"domain":"feishu"})
        );
        assert!(Audit::unavailable("offline".into())
            .grant(&b)
            .get("scopes")
            .is_none());
    }

    #[test]
    fn replacing_part_of_a_field_invalidates_only_its_own_preview() {
        let mut state = State { focus: Some(Field::ChatId), ..State::default() };
        state.options.invalid = true;
        state.options.target = "oc_old".into();
        state.options.preview = Some(preview(&json!({"ok":true})));
        assert!(state.commit_line(Some(3..6), "new"));
        assert_eq!(state.options.target, "oc_new");
        assert!(!state.options.invalid && state.options.target_dirty);
        assert!(state.options.preview.is_some());
        state.next_field(false);
        state.insert("footer");
        assert!(state.options.preview.is_none() && state.options.footer_dirty);
        assert!(!state.options.refresh_dirty);
        state.next_field(false);
        state.insert("45");
        assert!(state.options.refresh_dirty);
    }

    #[test]
    fn external_navigation_preserves_advanced_drafts_until_reverted_or_saved() {
        let mut s = State::default();
        let mut report = Report::empty();
        report.bot = Ok(bot());
        s.report = Some(report);
        s.sync_options();
        let lang = Language::English;
        for (field, text, restored) in [
            (Field::ChatId, "oc_other", "oc_first"),
            (Field::Footer, "draft", ""),
            (Field::Refresh, "45", "60"),
            (Field::Refresh, "invalid", "60"),
        ] {
            s.focus = Some(field);
            let len = s.active_line().unwrap().1.len();
            assert!(s.commit_line(Some(0..len), text));
            s.deactivate();
            assert!(!s.can_navigate_externally(lang));
            assert!(s.options.has_draft(None));
            s.sync_options();
            s.focus = Some(field);
            assert_eq!(s.active_line().unwrap().1.as_str(), text);
            assert!(s.commit_line(Some(0..text.len()), restored));
            s.blur();
            assert!(s.can_navigate_externally(lang));
        }
        s.options.pending = Some(EditBot::ApplyTarget);
        assert!(!s.can_navigate_externally(lang));
        s.sync_options();
        assert!(s.can_navigate_externally(lang));
    }

    #[test]
    fn drafts_and_preview_are_scoped_to_one_bot() {
        let mut b = bot();
        let mut o = Options::default();
        o.sync(&b);
        assert_eq!(o.refresh, "60");
        assert_eq!(
            (seconds("9"), seconds("4000"), seconds("NaN")),
            (10, 3600, 60)
        );
        o.edited(Field::Footer);
        o.footer = " demo ".into();
        o.edited(Field::ChatId);
        o.target = "oc_draft".into();
        o.sync(&b);
        assert_eq!(
            o.footer_patch(&b),
            Some(json!({"bridge":{"card_footer_extension_command":"demo"}}))
        );
        o.edited(Field::Refresh);
        o.refresh = "15".into();
        let patch = o.footer_patch(&b).unwrap();
        assert_eq!(patch["bridge"]["card_footer_extension_refresh_seconds"], 15);
        b.bridge = patch["bridge"].clone();
        o.pending = Some(EditBot::Test);
        assert!(o.sync(&b));
        assert!(!o.sync(&b));
        o.pending = Some(EditBot::Test);
        o.footer = "different".into();
        assert!(!o.sync(&b));
        assert_eq!(o.target, "oc_draft");
        assert_eq!(o.footer_patch(&b), None);
        assert_eq!(
            preview(&json!({"ok":true,"segments":["a","b"]})),
            Ok("a · b".into())
        );
        o.preview = Some(preview(&json!({"ok":false,"message":"timeout"})));
        assert_eq!(o.preview, Some(Err("timeout".into())));
        b.app_id = "replacement".into();
        o.sync(&b);
        assert_eq!(o.target, "oc_first");
        assert!(o.preview.is_none());
    }
}
