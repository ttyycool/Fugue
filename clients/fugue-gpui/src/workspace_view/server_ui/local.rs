//! Local-only Server page. All writes are patches sent over the named pipe.
//! Never persist the effective token in the client preferences.
use super::*;
use serde::Deserialize;
use std::path::PathBuf;

mod labels;
use labels::Label;

#[derive(Default, Clone, Copy)]
pub(super) enum Connection {
    // Embedded pages already use the workspace's client.
    #[default]
    Online,
    Connecting(Instant),
    // A live pipe alone cannot make the previous server's values actionable.
    Reading(Instant),
    ReadFailed,
    // A workspace without a persistent client retries by requesting the page.
    OpenFailed(ConnectIssue),
    Unavailable(ConnectIssue),
    Closed,
}

// Retain the cause, not a rendered error. The settings helper can change
// language while offline. Transport errors can contain the private pipe
// name or a complete RPC payload, neither belongs in selectable text.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum ConnectIssue {
    Offline,
    Denied,
    Busy,
    Timeout,
    Closed,
    Handshake,
}

impl std::fmt::Display for ConnectIssue {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.label())
    }
}
impl std::error::Error for ConnectIssue {}

impl ConnectIssue {
    pub(super) fn classify(error: &anyhow::Error) -> Self {
        use std::io::{Error, ErrorKind};
        if let Some(io) = error.downcast_ref::<Error>() {
            #[cfg(windows)]
            if io.raw_os_error() == Some(windows_sys::Win32::Foundation::ERROR_PIPE_BUSY as i32) {
                return Self::Busy;
            }
            return match io.kind() {
                ErrorKind::NotFound | ErrorKind::ConnectionRefused => Self::Offline,
                ErrorKind::PermissionDenied => Self::Denied,
                ErrorKind::TimedOut => Self::Timeout,
                ErrorKind::WouldBlock => Self::Busy,
                ErrorKind::BrokenPipe | ErrorKind::UnexpectedEof | ErrorKind::ConnectionReset
                    | ErrorKind::ConnectionAborted | ErrorKind::NotConnected => Self::Closed,
                _ => Self::Handshake,
            };
        }
        let message = error.root_cause().to_string();
        if message.starts_with("RPC `") && message.ends_with("` timed out") {
            Self::Timeout
        } else if message.starts_with("RPC `") && message.ends_with("` canceled") {
            Self::Closed
        } else {
            Self::Handshake
        }
    }

    pub(super) fn label(self) -> &'static str {
        match self {
            Self::Offline => "The local Fugue Server is offline.",
            Self::Denied => "Access to the local Fugue Server was denied.",
            Self::Busy => "Fugue Server is busy. Try again in a moment.",
            Self::Timeout => "Fugue Server did not respond in time.",
            Self::Closed => "Fugue Server closed the connection",
            Self::Handshake => "Could not read the local Fugue Server's status.",
        }
    }
}

#[derive(Deserialize, Default)]
pub(super) struct Snapshot {
    #[serde(skip)]
    status_issue: Option<ConnectIssue>,
    #[serde(skip)]
    status_pending: bool,
    // ServerInfoDTO allows older servers to omit individual status fields.
    // Missing metadata must not invalidate a successful server.get_config.
    server_pid: Option<u64>,
    version: Option<String>,
    uptime_seconds: Option<u64>,
    session_count: Option<usize>,
    window_count: Option<usize>,
    block_count: Option<usize>,
    runtime_dir: Option<PathBuf>,
    #[serde(skip)]
    settings: Settings,
}
#[derive(Deserialize, Default)]
#[serde(try_from = "SettingsReply")]
pub(super) struct Settings {
    // The two text fields edit the file. The toggle, token and listener
    // describe the running process, including its command-line overrides.
    saved: Option<(u16, String)>,
    effective: Effective,
    overridden: Vec<String>,
    path: PathBuf,
    http: Listener,
}

#[derive(Deserialize)]
struct SettingsReply {
    config: Option<Effective>,
    effective: Option<Effective>,
    overridden: Option<Vec<String>>,
    path: Option<PathBuf>,
    http: Option<Listener>,
    mobile_pairing: Option<PairingFlags>,
}

// This page needs only the startup lock. Do not retain the pairing URL.
#[derive(Deserialize)]
struct PairingFlags {
    lan_locked: Option<bool>,
}

impl TryFrom<SettingsReply> for Settings {
    type Error = &'static str;

    fn try_from(reply: SettingsReply) -> Result<Self, Self::Error> {
        // Keep only editable fields from the file, never a second token.
        let saved = reply.config.as_ref().map(|c| (c.http_port, c.node_name.clone()));
        let mut overridden = reply.overridden.unwrap_or_default();
        if reply.mobile_pairing.and_then(|flags| flags.lan_locked) == Some(true)
            && !crate::host_settings::locked_by_startup(&overridden, "allow_lan")
        {
            overridden.push("allow_lan".into());
        }
        Ok(Self {
            saved,
            effective: reply.effective.or(reply.config).ok_or("Missing server configuration")?,
            overridden,
            path: reply.path.unwrap_or_default(),
            http: reply.http.unwrap_or_default(),
        })
    }
}

impl Settings {
    fn port(&self) -> u16 {
        self.saved.as_ref().map_or(self.effective.http_port, |(port, _)| *port)
    }

    fn name(&self) -> &str {
        self.saved.as_ref().map_or(&self.effective.node_name, |(_, name)| name)
    }
}
// Match ServerConfigReplyDTO.Config for older replies. These defaults
// only populate the displayed snapshot. Writes remain explicit field patches.
#[derive(Deserialize)]
struct ConfigFields {
    http_port: Option<u16>,
    allow_lan: Option<bool>,
    node_name: Option<String>,
    auth_token: Option<String>,
}

#[derive(Deserialize, Default)]
#[serde(from = "ConfigFields")]
struct Effective {
    http_port: u16,
    allow_lan: bool,
    node_name: String,
    auth_token: String,
}

impl From<ConfigFields> for Effective {
    fn from(fields: ConfigFields) -> Self {
        Self {
            http_port: fields.http_port.unwrap_or(17777),
            allow_lan: fields.allow_lan.unwrap_or(true),
            node_name: fields.node_name.unwrap_or_default(),
            auth_token: fields.auth_token.unwrap_or_default(),
        }
    }
}

#[derive(Deserialize, Default)]
struct Listener {
    listening: Option<String>,
    error: Option<String>,
}
impl Snapshot {
    // ServerSettingsStore commits server.get_config before reading server.info.
    // A failed second read cannot discard the saved configuration or make
    // stale counts, a PID or paths look like the current server's metadata.
    fn with_status(settings: Settings, response: anyhow::Result<Value>) -> Self {
        let mut snapshot = response
            .and_then(|value| Ok(serde_json::from_value::<Self>(value)?))
            .unwrap_or_else(|error| Self {
                status_issue: Some(ConnectIssue::classify(&error)),
                ..Self::default()
            });
        snapshot.settings = settings;
        snapshot
    }

    fn locked(&self, name: &str) -> bool {
        crate::host_settings::locked_by_startup(&self.settings.overridden, name)
    }
    fn overridden_note(&self, zh: bool) -> Option<String> {
        let fields = [
            ("allow_lan", "LAN access", "局域网访问"),
            ("http_port", "web port", "网页端口"),
            ("node_name", "name", "名称"),
        ];
        let names: Vec<_> = fields.into_iter()
            .filter(|(key, _, _)| self.locked(key))
            .map(|(_, en, cn)| if zh { cn } else { en })
            .collect();
        if names.is_empty() {
            None
        } else if zh {
            Some(format!("Fugue Server 启动时已通过命令行或环境变量指定了{}，本次运行期间无法在此修改。", names.join("、")))
        } else {
            Some(format!("Fugue Server was started with the {} on its command line or in its environment. It cannot be changed here while that run lasts.", names.join(", ")))
        }
    }
    pub(super) fn fields(&self) -> Vec<Field> {
        [(Field::Port, "http_port"), (Field::NodeName, "node_name")]
            .into_iter()
            .filter_map(|(f, key)| (!self.locked(key)).then_some(f))
            .collect()
    }
    fn status(&self, language: Language) -> String {
        let zh = language.is_chinese();
        let mut parts = vec![language.text("Running").to_owned()];
        if let Some(version) = self.version.as_deref().filter(|v| !v.trim().is_empty()) {
            parts.push(format!("v{version}"));
        }
        if let Some(seconds) = self.uptime_seconds {
            parts.push(format!("{} {}", if zh { "已运行" } else { "up" }, Self::uptime(seconds, zh)));
        }
        if let Some(pid) = self.server_pid {
            parts.push(format!("pid {pid}"));
        }
        parts.join(" · ")
    }
    fn log_path(&self) -> Option<PathBuf> {
        self.runtime_dir.as_ref()
            .filter(|dir| !dir.as_os_str().is_empty())
            .map(|dir| dir.join("server.log"))
    }
    fn terminal_summary(&self, zh: bool) -> String {
        let sessions = self.session_count.unwrap_or_default();
        let tabs = self.window_count.unwrap_or_default();
        let terminals = self.block_count.unwrap_or_default();
        if zh {
            format!("{sessions} 个会话 · {tabs} 个标签页 · {terminals} 个终端")
        } else {
            format!("{sessions} sessions · {tabs} tabs · {terminals} terminals")
        }
    }
    fn uptime(s: u64, chinese: bool) -> String {
        let (d, h, m, sec) = if chinese {
            ("天", "小时", "分钟", "秒")
        } else {
            ("d", "h", "m", "s")
        };
        if s >= 86400 {
            format!("{}{d} {}{h}", s / 86400, s / 3600 % 24)
        } else if s >= 3600 {
            format!("{}{h} {}{m}", s / 3600, s / 60 % 60)
        } else {
            format!("{}{m} {}{sec}", s / 60, s % 60)
        }
    }
}
pub(super) async fn load(
    client: &FugueClient,
    method: &str,
    params: Value,
    config_first: bool,
) -> anyhow::Result<ResultData> {
    let settings: Settings = serde_json::from_value(client.call_rpc_async(method, params).await?)?;
    if method == "server.set_config" {
        // The write has already succeeded. A later status read is independent.
        return Ok(ResultData::Saved(Box::new(settings)));
    }
    if config_first {
        if !client.is_connected() {
            return Err(std::io::Error::from(std::io::ErrorKind::BrokenPipe).into());
        }
        return Ok(ResultData::Config(Box::new(settings)));
    }
    let info = client.call_rpc_async("server.info", json!({})).await;
    // A lost connection still suspends all controls until the replacement
    // server has supplied its own configuration.
    if !client.is_connected() {
        return Err(std::io::Error::from(std::io::ErrorKind::BrokenPipe).into());
    }
    Ok(ResultData::Local(Box::new(Snapshot::with_status(settings, info))))
}

enum Failure {
    // A LAN write has no text field. Editing either draft must leave its
    // diagnostic visible until the next write or reconnect.
    Save(Option<Field>, String),
    Refresh(String),
}

struct SubmittedDraft {
    field: Field,
    sent: String,
    // Revert dismisses the draft, without cancelling the server request.
    follow_reply: bool,
}

// Use opaque identities in button keys. Never put a token or a path in an
// element ID. Replacing a page or returning to an earlier value starts a
// new press lifetime, even if the intermediate refresh was never painted.
pub(super) fn next_target() -> usize {
    use std::sync::atomic::{AtomicUsize, Ordering};
    static NEXT: AtomicUsize = AtomicUsize::new(1);
    NEXT.fetch_add(1, Ordering::Relaxed)
}

#[derive(Default)]
pub(super) struct Page {
    pub(super) report: Option<Snapshot>,
    token_id: usize,
    log_id: usize,
    config_id: usize,
    pub(super) port: String,
    pub(super) name: String,
    reveal: bool,
    labels: labels::Selection,
    pub(super) request: u64,
    pub(super) refreshing: bool,
    copied: Option<Instant>,
    applied: Option<SubmittedDraft>,
    // IME preedit lives in Line, outside the committed draft. While the
    // original range is in use, only the report should advance.
    composing_over_update: Option<Field>,
    loaded: Option<Instant>,
    invalid: bool,
    failure: Option<Failure>,
}
#[derive(Clone, Copy)]
pub(super) enum Edit {
    Apply(Field),
    Revert,
    Lan(bool),
    Reveal(usize),
    Copy(usize),
    Log(usize),
    Config(usize),
}

impl Page {
    pub(super) fn scroll_target(&self, requested: &'static str) -> Option<&'static str> {
        let report = self.report.as_ref()?;
        // An older server may omit its token. Avoid a pending request
        // that would unexpectedly scroll if a later refresh adds the row.
        Some(if requested == "server-token" && report.settings.effective.auth_token.is_empty() {
            "server-status"
        } else {
            requested
        })
    }

    fn shows_status_error(&self) -> bool {
        !self.invalid && self.failure.is_none()
            && self.report.as_ref().is_some_and(|r| r.status_issue.is_some())
    }

    fn failure_text(&self) -> Option<&str> {
        match &self.failure {
            Some(Failure::Save(_, text) | Failure::Refresh(text)) => Some(text),
            None => None,
        }
    }

    fn set_failure(&mut self, next: Option<Failure>) {
        if self.failure.is_some() || next.is_some() {
            self.deselect_error();
        }
        self.failure = next;
    }

    pub(super) fn edited(&mut self, key: Field) {
        if self.composing_over_update == Some(key) {
            self.composing_over_update = None;
        }
        if key == Field::Port {
            self.invalid = false;
        }
        if let Some(pending) = &mut self.applied {
            if pending.field == key {
                pending.follow_reply = false;
            }
        }
        if matches!(&self.failure, Some(Failure::Save(Some(field), _)) if *field == key) {
            self.set_failure(None);
        }
    }

    fn revert_name(&mut self) {
        if let Some(report) = &self.report {
            self.name = report.settings.name().to_owned();
            self.edited(Field::NodeName);
            if let Some(pending) = &mut self.applied {
                if pending.field == Field::NodeName {
                    pending.follow_reply = true;
                }
            }
        }
    }

    pub(super) fn rejected(&mut self, reason: String) {
        let field = self.applied.take().map(|pending| pending.field);
        self.loaded = None;
        self.set_failure(Some(Failure::Save(field, reason)));
    }

    pub(super) fn refresh_failed(&mut self, reason: String) {
        // Do not replace a more useful write error with a status error.
        if !matches!(self.failure, Some(Failure::Save(..))) {
            self.set_failure(Some(Failure::Refresh(reason)));
        }
        self.loaded = Some(Instant::now());
    }

    pub(super) fn due(&self) -> bool {
        self.loaded
            .is_none_or(|time| time.elapsed() >= Duration::from_secs(5))
    }
    pub(super) fn begin(&mut self, local: bool, read: bool, params: &Value) -> u64 {
        if local {
            if !read {
                self.set_failure(None);
            }
            self.refreshing = read;
            self.request += 1;
            self.applied = if params.get("http_port").is_some() {
                Some(SubmittedDraft { field: Field::Port, sent: self.port.clone(), follow_reply: false })
            } else if params.get("node_name").is_some() {
                Some(SubmittedDraft { field: Field::NodeName, sent: self.name.clone(), follow_reply: false })
            } else {
                None
            };
        }
        self.request
    }
    fn changed_field(&self, field: Field) -> bool {
        if self.composing_over_update == Some(field) {
            return false;
        }
        self.report.as_ref().is_some_and(|r| match field {
            Field::Port => self.port != r.settings.port().to_string(),
            Field::NodeName => self.name != r.settings.name(),
            _ => false,
        })
    }
    pub(super) fn has_draft(&self) -> bool {
        self.changed_field(Field::Port) || self.changed_field(Field::NodeName)
    }
    fn accept(&mut self, mut report: Snapshot) {
        if matches!(self.failure, Some(Failure::Refresh(_))) {
            self.set_failure(None);
        }
        // Legacy servers keep saved network defaults in "effective" even when
        // the listener is pinned. Prefer the address actually in use.
        if report.settings.saved.is_none() && report.locked("http_bind") {
            if let Some(addr) = report.settings.http.listening.as_deref()
                .and_then(|value| value.parse::<std::net::SocketAddr>().ok())
            {
                report.settings.effective.http_port = addr.port();
                report.settings.effective.allow_lan = !addr.ip().is_loopback();
            }
        }
        // A reply can arrive after a second edit, including a change back to
        // the previous value. Only acknowledge the draft we actually sent.
        let unchanged = |key, draft: &str, clean| match &self.applied {
            Some(pending) if pending.field == key => pending.follow_reply || pending.sent == draft,
            _ => clean,
        };
        let old = self.report.as_ref().map(|s| &s.settings);
        let next = &report.settings;
        if report.locked("http_port")
            || unchanged(Field::Port, &self.port, old.is_none_or(|s| s.port().to_string() == self.port))
        {
            self.port = next.port().to_string();
            self.invalid = false;
        }
        if report.locked("node_name")
            || unchanged(Field::NodeName, &self.name, old.is_none_or(|s| s.name() == self.name))
        {
            self.name = next.name().to_owned();
        }
        if old.is_none_or(|s| s.path != next.path) {
            self.config_id = next_target();
        }
        if old.is_none_or(|s| s.effective.auth_token != next.effective.auth_token) {
            self.token_id = next_target();
            self.hide_text();
            self.copied = None;
        } else if self.labels.changed(self, &report) {
            self.deselect();
        }
        self.applied = None;
        self.replace_report(report);
        self.loaded = Some(Instant::now());
    }

    fn replace_report(&mut self, report: Snapshot) {
        // server.info may arrive separately from server.get_config.
        if self.report.as_ref().is_none_or(|old| old.runtime_dir != report.runtime_dir) {
            self.log_id = next_target();
        }
        self.report = Some(report);
    }
    pub(super) fn allows(&self, edit: Edit, saving: bool) -> bool {
        let Some(report) = &self.report else { return false };
        match edit {
            Edit::Revert => !report.locked("node_name") && self.changed_field(Field::NodeName),
            Edit::Apply(field) => !saving && report.fields().contains(&field) && self.changed_field(field),
            Edit::Lan(on) => !saving && !report.locked("allow_lan")
                && on != report.settings.effective.allow_lan,
            Edit::Copy(id) | Edit::Reveal(id) => {
                id == self.token_id && !report.settings.effective.auth_token.is_empty()
            }
            Edit::Log(id) => id == self.log_id && report.log_path().is_some(),
            Edit::Config(id) => id == self.config_id && !report.settings.path.as_os_str().is_empty(),
        }
    }

    fn patch(&self, edit: Edit) -> Result<Option<Value>, ()> {
        if !self.allows(edit, false) {
            return Ok(None);
        }
        Ok(match edit {
            Edit::Apply(Field::Port) => {
                let port = self
                    .port
                    .trim()
                    .parse::<u16>()
                    .ok()
                    .filter(|p| *p > 0)
                    .ok_or(())?;
                Some(json!({"http_port":port}))
            }
            Edit::Apply(Field::NodeName) => {
                Some(json!({"node_name":self.name.trim()}))
            }
            Edit::Lan(on) => Some(json!({"allow_lan": on})),
            _ => None,
        })
    }
    pub(super) fn fixture(&mut self, method: &str, params: Value) {
        self.begin(true, false, &params);
        let mut effective = json!({"http_port":17777,"allow_lan":false,"auth_token":"fixture-only","node_name":"DESKTOP-01"});
        if method == "server.set_config" {
            if let Some(r) = &self.report {
                let prev = &r.settings.effective;
                effective["http_port"] = json!(prev.http_port);
                effective["allow_lan"] = json!(prev.allow_lan);
                effective["node_name"] = json!(prev.node_name);
            }
            effective
                .as_object_mut()
                .unwrap()
                .extend(params.as_object().unwrap().clone());
        }
        let host = if effective["allow_lan"] == true {
            "0.0.0.0"
        } else {
            "127.0.0.1"
        };
        let mut info:Snapshot=serde_json::from_value(json!({"server_pid":42,"version":"0.1.0","uptime_seconds":95,"session_count":1,"window_count":2,"block_count":3,"runtime_dir":"Fugue Dev"})).unwrap();
        info.settings=serde_json::from_value(json!({"path":"Fugue Dev/server/server-config.json","http":{"listening":format!("{host}:{}",effective["http_port"])},"effective":effective})).unwrap();
        self.accept(info);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn page() -> Page {
        let mut page = Page::default();
        page.fixture("server.get_config", json!({}));
        page
    }
    #[test]
    fn unchanged_fields_never_send_patches_and_delayed_replies_keep_new_edits() {
        let mut p = page();
        assert_eq!(p.patch(Edit::Apply(Field::Port)), Ok(None));
        assert_eq!(p.patch(Edit::Apply(Field::NodeName)), Ok(None));
        p.port = "20000".into();
        p.begin(true, false, &json!({"http_port": 20000}));
        p.port = "17777".into();
        let mut reply = page().report.unwrap();
        reply.settings.effective.http_port = 20000;
        p.accept(reply);
        assert_eq!(p.port, "17777");
        assert!(p.has_draft());
        p.name = "submitted".into();
        p.begin(true, false, &json!({"node_name": "submitted"}));
        p.name = "继续编辑".into();
        let mut reply = page().report.unwrap();
        reply.settings.effective.node_name = "submitted".into();
        p.accept(reply);
        assert_eq!(p.name, "继续编辑");
    }

    #[test]
    fn revert_during_name_save_follows_the_reply_until_the_next_edit() {
        for edit in [None, Some("another name"), Some("DESKTOP-01")] {
            let mut s = State::default();
            s.local = page();
            s.local.name = "submitted".into();
            s.local.begin(true, false, &json!({"node_name": "submitted"}));
            s.loading = true;
            s.focus = Some(Field::NodeName);
            assert!(s.allows_action(&Action::Local(Edit::Revert)));
            assert!(!s.allows_action(&Action::Local(Edit::Apply(Field::NodeName))));
            s.revert_local_name();
            assert_eq!(s.local.name, "DESKTOP-01");
            assert!(!s.allows_action(&Action::Local(Edit::Revert)));
            if let Some(value) = edit {
                s.local.name = value.into();
                s.local.edited(Field::NodeName);
            }
            let mut saved = page().report.unwrap().settings;
            saved.effective.node_name = "submitted".into();
            s.loading = false;
            s.accept_saved(saved);
            assert_eq!(s.focus, Some(Field::NodeName));
            assert_eq!(s.local.name, edit.unwrap_or("submitted"));
            assert_eq!(s.local.has_draft(), edit.is_some());
        }
    }

    #[test]
    fn reverting_a_name_preserves_a_pending_port_edit_and_its_error() {
        let mut s = State::default();
        s.local = page();
        s.focus = Some(Field::Port);
        s.local.port = "20000".into();
        s.local.begin(true, false, &json!({"http_port": 20000}));
        s.loading = true;
        s.local.name = "discard".into();
        let (line, value, _) = s.active_line().unwrap();
        line.mark(value, None, "1", Some(1..1));
        s.revert_local_name();
        assert_eq!(s.focus, Some(Field::Port));
        let (line, value, _) = s.active_line().unwrap();
        assert!(line.marked(value).is_some());
        s.loading = false;
        s.local.rejected("Port busy".into());
        s.local.edited(Field::NodeName);
        assert_eq!(s.local.failure_text(), Some("Port busy"));
        s.local.edited(Field::Port);
        assert!(s.local.failure_text().is_none());
    }

    #[test]
    fn lan_ignores_stale_actions_and_keeps_its_error_across_text_edits() {
        let mut s = State::default();
        s.local = page();
        assert!(!s.allows_action(&Action::Local(Edit::Lan(false))));
        assert_eq!(s.local.patch(Edit::Lan(false)), Ok(None));
        s.local.begin(true, false, &json!({"allow_lan": true}));
        s.local.rejected("Bind failed".into());
        s.local.edited(Field::NodeName);
        s.local.edited(Field::Port);
        assert_eq!(s.local.failure_text(), Some("Bind failed"));
        s.local.begin(true, false, &json!({"allow_lan": true}));
        assert!(s.local.failure_text().is_none());
        let mut reply = page().report.unwrap();
        reply.settings.effective.allow_lan = true;
        s.accept_local(reply);
        assert!(!s.allows_action(&Action::Local(Edit::Lan(true))));
        assert_eq!(s.local.patch(Edit::Lan(true)), Ok(None));
        assert!(s.allows_action(&Action::Local(Edit::Lan(false))));
        s.disconnected();
        assert!(!s.allows_action(&Action::Local(Edit::Lan(false))));
    }

    #[test]
    fn pending_save_allows_editing_without_another_write_or_stealing_focus() {
        let mut s = State::default();
        s.local = page();
        s.local.port = "24001".into();
        s.local.begin(true, false, &json!({"http_port": 24001}));
        s.loading = true;
        assert!(s.allows_action(&Action::Focus(Field::Port)));
        assert!(s.allows_action(&Action::Focus(Field::NodeName)));
        assert!(s.allows_action(&Action::Local(Edit::Copy(s.local.token_id))));
        assert!(!s.allows_action(&Action::Local(Edit::Apply(Field::NodeName))));
        assert!(!s.allows_action(&Action::Local(Edit::Lan(true))));
        assert!(!s.allows_action(&Action::Focus(Field::RelayName)));
        s.focus = Some(Field::Port);
        s.next_field(false);
        assert!(s.commit_line(None, "新名称"));
        let mut saved = page().report.unwrap().settings;
        saved.effective.http_port = 24001;
        s.loading = false;
        s.accept_saved(saved);
        assert_eq!(s.focus, Some(Field::NodeName));
        assert_eq!(s.local.name, "新名称");
        assert!(!s.local.changed_field(Field::Port));
        assert!(s.local.changed_field(Field::NodeName));
        s.disconnected();
        assert!(!s.allows_action(&Action::Focus(Field::Port)));
        assert!(!s.allows_action(&Action::Local(Edit::Copy(s.local.token_id))));
    }

    fn composing_name() -> State {
        let mut s = State::default();
        s.local = page();
        s.next_field(true);
        assert_eq!(s.focus, Some(Field::NodeName));
        let (line, value, _) = s.active_line().unwrap();
        line.mark(value, None, "主机", Some(2..2));
        for name in ["First", "Second"] {
            let mut next = page().report.unwrap();
            next.settings.effective.node_name = name.into();
            s.accept_local(next);
            s.settle_local_input();
            assert_eq!(s.local.name, "DESKTOP-01");
            assert_eq!(s.local.patch(Edit::Apply(Field::NodeName)), Ok(None));
            let (line, value, _) = s.active_line().unwrap();
            assert_eq!(line.marked(value), Some(0..2));
        }
        s
    }

    #[test]
    fn refresh_during_ime_commit_keeps_the_new_draft() {
        let mut s = composing_name();
        assert!(s.commit_line(None, "主机"));
        s.settle_local_input();
        assert_eq!(s.local.name, "主机");
        assert_eq!(s.local.patch(Edit::Apply(Field::NodeName)), Ok(Some(json!({"node_name":"主机"}))));
    }

    #[test]
    fn refresh_during_ime_cancel_adopts_the_latest_value() {
        let mut s = composing_name();
        s.blur_line();
        assert_eq!(s.local.name, "Second");
        assert!(!s.local.has_draft());
        assert_eq!(s.focus, Some(Field::NodeName));
        let (line, value, _) = s.active_line().unwrap();
        assert_eq!(line.selected(value), 0..value.len());
    }

    #[test]
    fn server_lock_ends_composition_and_skips_the_locked_field() {
        let mut s = composing_name();
        let mut next = page().report.unwrap();
        next.settings.overridden.push("node_name".into());
        next.settings.effective.node_name = "Pinned".into();
        s.accept_local(next);
        assert_eq!(s.local.name, "Pinned");
        assert_eq!(s.focus, None);
        assert!(!s.allows_action(&Action::Focus(Field::NodeName)));
        assert!(s.local.composing_over_update.is_none());
        s.next_field(true);
        assert_eq!(s.focus, Some(Field::Port));
    }

    #[test]
    fn rejected_save_keeps_edits_and_reads_back_the_retained_settings() {
        let mut p = page();
        p.name = "Draft name".into();
        p.port = "21111".into();
        p.begin(true, false, &json!({"http_port":21111}));
        p.rejected("Access denied".into());
        assert!(p.due());
        assert!(p.applied.is_none());
        p.begin(true, true, &json!({}));
        let mut retained = page().report.unwrap();
        retained.settings.effective.allow_lan = true;
        p.accept(retained);
        assert!(p.report.as_ref().unwrap().settings.effective.allow_lan);
        assert_eq!(p.port, "21111");
        assert_eq!(p.name, "Draft name");
        assert_eq!(p.failure_text(), Some("Access denied"));
        p.refresh_failed("timeout".into());
        assert_eq!(p.failure_text(), Some("Access denied"));
        p.edited(Field::Port);
        assert!(p.failure_text().is_none());
    }

    #[test]
    fn revert_and_new_connections_clear_old_write_errors_but_keep_other_drafts() {
        let mut s = State::default();
        s.local = page();
        s.local.name = "rejected".into();
        s.local.port = "32001".into();
        s.local.begin(true, false, &json!({"node_name": "rejected"}));
        s.local.rejected("Access denied".into());
        s.local.revert_name();
        assert_eq!(s.local.name, "DESKTOP-01");
        assert!(s.local.failure_text().is_none());
        s.local.rejected("Server busy".into());
        s.disconnected();
        s.reconnected(SettingsTab::Server);
        assert!(s.reading_settings() && !s.connecting());
        s.finish_read(None);
        assert!(s.local.failure_text().is_none());
        assert_eq!(s.local.port, "32001");
        assert!(s.local.due());
    }

    #[test]
    fn save_acknowledgement_is_independent_of_the_follow_up_status_read() {
        let mut s = State::default();
        s.local = page();
        s.local.name = "  New name  ".into();
        s.local.begin(true, false, &json!({"node_name":"New name"}));
        let mut saved = page().report.unwrap().settings;
        saved.effective.node_name = "New name".into();
        s.accept_saved(saved);
        assert!(s.local.due() && s.hosts_changed);
        assert_eq!(s.local.name, "New name");
        s.local.refresh_failed("timeout".into());
        assert_eq!(s.local.failure_text(), Some("timeout"));
        assert!(!s.local.due());
        assert!(!s.local.has_draft());
        let mut next = page().report.unwrap();
        next.settings.effective.node_name = "New name".into();
        s.accept_local(next);
        assert!(s.local.failure_text().is_none());
    }

    #[test]
    fn pairing_startup_lock_only_disables_lan_access() {
        let mut p = page();
        let mut r = page().report.unwrap();
        r.settings = serde_json::from_value(json!({
            "config":{"http_port":17777,"allow_lan":false},
            "mobile_pairing":{"reason":"loopback_only","lan_locked":true}
        })).unwrap();
        p.accept(r);
        assert_eq!(p.patch(Edit::Lan(true)), Ok(None));
        p.port = "33952".into();
        assert_eq!(p.patch(Edit::Apply(Field::Port)), Ok(Some(json!({"http_port":33952}))));
        let mut refreshed = page().report.unwrap();
        refreshed.settings = serde_json::from_value(json!({
            "config":{"http_port":17777,"allow_lan":false},
            "mobile_pairing":{"reason":"loopback_only","lan_locked":null}
        })).unwrap();
        p.accept(refreshed);
        assert_eq!(p.patch(Edit::Lan(true)), Ok(Some(json!({"allow_lan":true}))));
        assert_eq!(p.port, "33952");
    }

    #[test]
    fn startup_overrides_do_not_replace_saved_fields_or_create_drafts() {
        let mut p = page();
        let mut r = page().report.unwrap();
        r.settings = serde_json::from_value(json!({
            "config":{"http_port":17777,"allow_lan":false,"node_name":"saved"},
            "effective":{"http_port":33952,"allow_lan":true,"node_name":"running"},
            "overridden":["http_bind","http_port","allow_lan","node_name"],
            "http":{"listening":"0.0.0.0:33952"}
        })).unwrap();
        p.accept(r);
        assert_eq!(p.port, "17777");
        assert_eq!(p.name, "saved");
        assert!(!p.has_draft());
        let r = p.report.as_ref().unwrap();
        assert!(r.fields().is_empty());
        assert!(r.settings.effective.allow_lan);
        assert_eq!(r.settings.http.listening.as_deref(), Some("0.0.0.0:33952"));
        assert_eq!(p.patch(Edit::Apply(Field::Port)), Ok(None));
        assert_eq!(p.patch(Edit::Apply(Field::NodeName)), Ok(None));
        assert_eq!(p.patch(Edit::Lan(false)), Ok(None));
    }

    #[test]
    fn missing_and_null_config_fields_do_not_create_a_draft_or_mask_explicit_false() {
        let mut p = page();
        let mut r = page().report.unwrap();
        r.settings = serde_json::from_value(json!({
            "config": {"http_port":null,"node_name":null,"auth_token":null},
            "overridden":null
        })).unwrap();
        assert!(r.settings.effective.allow_lan);
        assert!(r.settings.effective.auth_token.is_empty() && r.settings.overridden.is_empty());
        p.accept(r);
        assert_eq!(p.port, "17777");
        assert!(p.name.is_empty() && !p.has_draft());
        assert_eq!(p.patch(Edit::Apply(Field::Port)), Ok(None));
        let s: Settings = serde_json::from_value(json!({
            "config": {}, "effective":{"allow_lan":false,"http_port":33952}
        })).unwrap();
        assert_eq!(s.port(), 17777);
        assert_eq!(s.effective.http_port, 33952);
        assert!(!s.effective.allow_lan);
        assert!(serde_json::from_value::<Settings>(json!({"config":null})).is_err());
    }

    #[test]
    fn config_only_reply_can_be_edited_without_a_listener_or_file_path() {
        let mut p = page();
        let mut r = page().report.unwrap();
        r.settings = serde_json::from_value(json!({
            "config":{"http_port":17800,"allow_lan":false,"node_name":"local"}
        })).unwrap();
        p.accept(r);
        assert_eq!(p.port, "17800");
        assert_eq!(p.name, "local");
        assert!(!p.has_draft());
        p.name = "new".into();
        assert_eq!(p.patch(Edit::Apply(Field::NodeName)), Ok(Some(json!({"node_name":"new"}))));
        p.revert_name();
        assert!(!p.has_draft());
        assert!(serde_json::from_value::<Settings>(json!({})).is_err());
    }

    #[test]
    fn legacy_bind_flag_locks_the_port_and_lan_but_leaves_name_editable() {
        let mut s = State::default();
        s.local = page();
        s.focus = Some(Field::Port);
        s.local.port = "30000".into();
        let mut r = page().report.unwrap();
        r.settings.overridden = vec!["http_bind".into()];
        r.settings.http.listening = Some("[::]:33952".into());
        s.accept_local(r);
        assert!(s.focus.is_none());
        assert_eq!(s.local.port, "33952");
        assert!(!s.local.has_draft());
        let r = s.local.report.as_ref().unwrap();
        assert!(r.settings.effective.allow_lan);
        assert!(r.overridden_note(true).unwrap().contains("局域网访问、网页端口"));
        assert!(r.overridden_note(false).unwrap().contains("LAN access, web port"));
        assert_eq!(s.local.patch(Edit::Lan(false)), Ok(None));
        assert_eq!(s.local.patch(Edit::Apply(Field::Port)), Ok(None));
        s.next_field(false);
        assert_eq!(s.focus, Some(Field::NodeName));
    }

    #[test]
    fn pairing_shortcut_preserves_unapplied_name_and_port() {
        let mut page = Page::default();
        page.fixture("server.get_config", json!({}));
        assert!(!page.has_draft());
        page.name.push('x');
        assert!(page.has_draft());
        page.name.pop();
        page.port.clear();
        assert!(page.has_draft());
    }
    #[test]
    fn partial_info_keeps_known_fields_and_never_invents_a_log_path() {
        for payload in [json!({}), json!({"runtime_dir": null}), json!({"runtime_dir": ""})] {
            let info: Snapshot = serde_json::from_value(payload).unwrap();
            assert_eq!(info.status(Language::English), "Running");
            assert!(info.log_path().is_none());
        }
        let info: Snapshot = serde_json::from_value(json!({
            "server_pid": 41, "version": null, "uptime_seconds": 0,
            "window_count": 2, "block_count": null, "runtime_dir": "run"
        })).unwrap();
        assert_eq!(info.status(Language::English), "Running · up 0m 0s · pid 41");
        assert_eq!(info.terminal_summary(false), "0 sessions · 2 tabs · 0 terminals");
        assert_eq!(info.terminal_summary(true), "0 个会话 · 2 个标签页 · 0 个终端");
        assert_eq!(info.log_path(), Some(PathBuf::from("run").join("server.log")));
        assert!(serde_json::from_value::<Snapshot>(json!({"server_pid": "invalid"})).is_err());
    }

    #[test]
    fn port_range_and_narrow_patches() {
        let mut p = page();
        for bad in ["", "0", "-1", "1.5", "65536", "80\n81"] {
            p.port = bad.into();
            assert!(p.patch(Edit::Apply(Field::Port)).is_err());
        }
        for valid in [1, 65535] {
            p.port = format!(" {valid} ");
            assert_eq!(
                p.patch(Edit::Apply(Field::Port)),
                Ok(Some(json!({"http_port":valid})))
            );
        }
        p.name = "  本机  ".into();
        assert_eq!(
            p.patch(Edit::Apply(Field::NodeName)),
            Ok(Some(json!({"node_name":"本机"})))
        );
        assert_eq!(
            p.patch(Edit::Lan(true)),
            Ok(Some(json!({"allow_lan":true})))
        );
    }
    #[test]
    fn a_held_control_tracks_only_its_own_target_across_polls() {
        let mut p = page();
        let reveal = Edit::Reveal(p.token_id);
        let copy = Edit::Copy(p.token_id);
        let config = Edit::Config(p.config_id);
        let log = Edit::Log(p.log_id);
        let mut next = page().report.unwrap();
        next.uptime_seconds = Some(135);
        next.session_count = Some(15);
        p.accept(next);
        for action in [reveal, copy, config, log] {
            assert!(p.allows(action, false));
        }

        let mut next = page().report.unwrap();
        next.settings.effective.auth_token = "other-fixture".into();
        p.accept(next);
        assert!(!p.allows(reveal, false) && !p.allows(copy, false));
        assert!(p.allows(config, false) && p.allows(log, false));
        assert!(p.allows(Edit::Copy(p.token_id), false));

        // Restoring the same value before mouse-up cannot rearm a stale click.
        let mut next = page().report.unwrap();
        next.settings.path = "another/config.json".into();
        p.accept(next);
        assert!(!p.allows(reveal, false) && !p.allows(copy, false));
        assert!(!p.allows(config, false) && p.allows(log, false));
        assert!(p.allows(Edit::Config(p.config_id), false));
        assert!(!page().allows(log, false));
    }

    #[test]
    fn a_late_status_replaces_the_log_target_without_interrupting_the_form() {
        let mut s = State::default();
        s.local = page();
        let log = Edit::Log(s.local.log_id);
        let config = Edit::Config(s.local.config_id);
        let reveal = Edit::Reveal(s.local.token_id);
        s.local.refreshing = true;
        s.local.report.as_mut().unwrap().status_pending = true;
        assert!(s.accept_local_status(s.generation, s.connection_epoch, s.local.request,
            Ok(json!({"runtime_dir": "next-runtime"}))));
        assert!(!s.local.allows(log, false));
        assert!(s.local.allows(Edit::Log(s.local.log_id), false));
        assert!(s.local.allows(config, false) && s.local.allows(reveal, false));
    }

    #[test]
    fn refresh_keeps_unapplied_edits_and_masks_a_changed_token() {
        let mut p = page();
        p.port = "32109".into();
        p.name = "draft".into();
        p.fixture("server.set_config", json!({"allow_lan":true}));
        assert_eq!(p.port, "32109");
        assert_eq!(p.name, "draft");
        p.reveal = true;
        p.copied = Some(Instant::now());
        let mut r = page().report.unwrap();
        r.settings.effective.auth_token = "rotated-fixture".into();
        r.settings.overridden = vec!["http_port".into(), "allow_lan".into()];
        p.accept(r);
        assert!(!p.reveal && p.copied.is_none());
        assert_eq!(p.port, "17777");
        assert_eq!(p.name, "draft");
        assert_eq!(p.patch(Edit::Lan(false)), Ok(None));
        assert_eq!(p.patch(Edit::Apply(Field::Port)), Ok(None));
        assert_eq!(p.report.unwrap().fields(), vec![Field::NodeName]);
    }
    #[test]
    fn connection_reasons_are_localized_and_omit_transport_details() {
        use std::io::{Error, ErrorKind};
        for (kind, expected) in [
            (ErrorKind::NotFound, ConnectIssue::Offline),
            (ErrorKind::PermissionDenied, ConnectIssue::Denied),
            (ErrorKind::WouldBlock, ConnectIssue::Busy),
            (ErrorKind::TimedOut, ConnectIssue::Timeout),
            (ErrorKind::BrokenPipe, ConnectIssue::Closed),
            (ErrorKind::InvalidData, ConnectIssue::Handshake),
        ] {
            let error = anyhow::Error::new(Error::from(kind)).context("private endpoint");
            let issue = ConnectIssue::classify(&error);
            assert_eq!(issue, expected);
            assert!(!issue.label().contains("private endpoint"));
            assert_ne!(Language::SimplifiedChinese.text(issue.label()), issue.label());
        }
        #[cfg(windows)]
        assert_eq!(ConnectIssue::classify(&Error::from_raw_os_error(
            windows_sys::Win32::Foundation::ERROR_PIPE_BUSY as i32,
        ).into()), ConnectIssue::Busy);
        assert_eq!(ConnectIssue::classify(&anyhow::anyhow!("RPC `server.version` canceled")), ConnectIssue::Closed);
        assert_eq!(ConnectIssue::classify(&anyhow::anyhow!("private payload")), ConnectIssue::Handshake);
    }

    #[test]
    fn silent_probes_keep_the_reason_until_an_explicit_retry() {
        let mut s = State::default();
        s.local = page();
        s.local.name = "draft".into();
        s.begin_connection();
        s.connection_failed(&std::io::Error::from(std::io::ErrorKind::PermissionDenied).into());
        let epoch = s.connection_epoch;
        s.connection_failed(&std::io::Error::from(std::io::ErrorKind::NotFound).into());
        assert!(matches!(s.connection, Connection::Unavailable(ConnectIssue::Denied)));
        assert_eq!(s.connection_epoch, epoch);
        s.begin_connection();
        s.connection_failed(&anyhow::anyhow!("RPC `server.version` timed out"));
        assert!(matches!(s.connection, Connection::Unavailable(ConnectIssue::Timeout)));
        assert_eq!(s.local.name, "draft");
    }

    #[test]
    fn temporary_connections_retry_the_page_without_a_background_observer() {
        let mut s = State::default();
        s.local = page();
        s.local.port = "19000".into();
        for issue in [ConnectIssue::Offline, ConnectIssue::Busy] {
            s.loading = true;
            s.temporary_open_failed(issue);
            assert!(matches!(s.connection, Connection::OpenFailed(i) if i == issue));
            assert!(!s.loading && s.unavailable());
            assert!(s.local.report.as_ref().unwrap().settings.effective.auth_token.is_empty());
            s.begin_connection();
            assert!(s.reading_settings() && !s.connecting());
        }
        s.finish_read(None);
        s.accept_local(page().report.unwrap());
        assert!(!s.unavailable());
        assert_eq!(s.local.port, "19000");
    }

    #[test]
    fn token_search_waits_for_configuration_and_handles_a_missing_token() {
        let mut p = Page::default();
        assert_eq!(p.scroll_target("server-token"), None);
        p = page();
        assert_eq!(p.scroll_target("server-token"), Some("server-token"));
        p.report.as_mut().unwrap().settings.effective.auth_token.clear();
        assert_eq!(p.scroll_target("server-token"), Some("server-status"));
        assert_eq!(p.scroll_target("server-port"), Some("server-port"));
    }

    #[test]
    fn initial_config_is_editable_while_status_is_pending() {
        let mut s = State::default();
        s.local = page();
        s.disconnected();
        s.reconnected(SettingsTab::Server);
        s.finish_read(None);
        s.accept_initial_config(page().report.unwrap().settings);
        assert!(s.local.refreshing && s.local.report.as_ref().unwrap().status_pending);
        assert_eq!(s.local.port, "17777");
        assert!(s.local.report.as_ref().unwrap().server_pid.is_none());
        assert!(s.allows_action(&Action::Local(Edit::Lan(true))));
        s.next_field(true);
        assert_eq!(s.focus, Some(Field::NodeName));
        s.local.name = "typing".into();
        let (line, value, _) = s.active_line().unwrap();
        line.mark(value, None, "名", Some(1..1));
        s.changed("server");
        assert!(s.accept_local_status(s.generation, s.connection_epoch, s.local.request,
            Ok(json!({"server_pid": 111, "session_count": 4}))));
        let report = s.local.report.as_ref().unwrap();
        assert_eq!(report.server_pid, Some(111));
        assert!(!report.status_pending && !s.local.refreshing);
        assert!(s.local.due());
        assert_eq!(s.local.name, "typing");
        assert_eq!(s.focus, Some(Field::NodeName));
        let (line, value, _) = s.active_line().unwrap();
        assert!(line.marked(value).is_some());
    }

    #[test]
    fn late_status_cannot_replace_a_write_a_new_page_or_a_different_server() {
        for step in 0..3 {
            let mut s = State::default();
            s.accept_initial_config(page().report.unwrap().settings);
            let (generation, epoch, request) = (s.generation, s.connection_epoch, s.local.request);
            match step {
                0 => { s.local.begin(true, false, &json!({"http_port": 19001})); }
                1 => s.leave(),
                _ => {
                    s.disconnected();
                    s.reconnected(SettingsTab::Server);
                    s.finish_read(None);
                }
            }
            s.accept_initial_config(page().report.unwrap().settings);
            assert!(!s.accept_local_status(generation, epoch, request, Ok(json!({"server_pid": 999}))));
            assert!(s.local.refreshing && s.local.report.as_ref().unwrap().server_pid.is_none());
            assert!(s.accept_local_status(s.generation, s.connection_epoch, s.local.request,
                Err(anyhow::anyhow!("RPC `server.info` timed out"))));
            assert!(s.local.shows_status_error() && !s.local.refreshing);
            s.local.invalid = true;
            assert!(!s.local.shows_status_error());
            s.local.invalid = false;
            s.local.rejected("denied".into());
            assert!(!s.local.shows_status_error());
            assert_eq!(s.local.failure_text(), Some("denied"));
        }
    }

    #[test]
    fn status_failure_keeps_configuration_drafts_and_save_errors_until_recovery() {
        let mut s = State::default();
        s.local = page();
        s.local.name = "draft".into();
        s.local.rejected("read only".into());
        let mut settings = page().report.unwrap().settings;
        settings.effective.http_port = 19191;
        settings.http.listening = Some("127.0.0.1:19191".into());
        let partial = Snapshot::with_status(settings, Err(anyhow::anyhow!("RPC `server.info` timed out")));
        s.accept_local(partial);
        let report = s.local.report.as_ref().unwrap();
        assert_eq!(report.status_issue, Some(ConnectIssue::Timeout));
        assert!(report.server_pid.is_none() && report.session_count.is_none() && report.log_path().is_none());
        assert_eq!(report.settings.http.listening.as_deref(), Some("127.0.0.1:19191"));
        assert_eq!(s.local.port, "19191");
        assert_eq!(s.local.failure_text(), Some("read only"));
        s.accept_local(page().report.unwrap());
        let recovered = s.local.report.as_ref().unwrap();
        assert_eq!(recovered.status_issue, None);
        assert_eq!(recovered.session_count, Some(1));
        assert_eq!(s.local.name, "draft");
        assert_eq!(s.local.failure_text(), Some("read only"));
    }

    #[test]
    fn connection_failure_retries_without_resetting_the_page_or_restart_timer() {
        let mut s = State::default();
        s.local = page();
        s.local.name = "draft".into();
        s.begin_connection();
        let Connection::Connecting(start) = s.connection else { panic!() };
        s.begin_connection();
        assert!(matches!(s.connection, Connection::Connecting(t) if t == start));
        s.disconnected();
        assert!(matches!(s.connection, Connection::Unavailable(ConnectIssue::Offline)));
        let generation = s.generation;
        let epoch = s.connection_epoch;
        s.disconnected();
        assert_eq!(s.generation, generation);
        assert_eq!(s.connection_epoch, epoch);
        s.begin_connection();
        assert!(s.connecting() && s.unavailable());
        s.reconnected(SettingsTab::Server);
        assert!(s.reading_settings() && !s.connecting());
        s.finish_read(None);
        assert!(!s.unavailable());
        assert_eq!(s.local.name, "draft");
        s.hosts.applying = Some(Instant::now());
        s.installing_agents = Some(Instant::now());
        s.calendar_check = Some(Instant::now());
        s.options.audit_loading = true;
        s.options.chats_loading = true;
        s.disconnected();
        assert!(matches!(s.connection, Connection::Closed));
        assert_ne!(s.connection_epoch, epoch);
        assert!(s.hosts.applying.is_none() && s.installing_agents.is_none() && s.calendar_check.is_none());
        assert!(!s.options.audit_loading && !s.options.chats_loading);
        for label in ["Cannot reach Fugue Server", "Fugue Server closed the connection",
                      "Reading Fugue Server's settings…", "Try Again"] {
            assert_ne!(Language::SimplifiedChinese.text(label), label);
        }
    }

    #[test]
    fn reconnect_waits_for_the_visible_page_and_retries_only_the_read() {
        for page in [SettingsTab::Server, SettingsTab::RemoteHosts,
                     SettingsTab::Integrations, SettingsTab::Schedules] {
            let mut s = State::default();
            s.disconnected();
            s.begin_connection();
            let Connection::Connecting(start) = s.connection else { panic!() };
            s.reconnected(page);
            assert!(matches!(s.connection, Connection::Reading(at) if at == start));
            let epoch = s.connection_epoch;
            s.finish_read(Some("Timed out".into()));
            assert!(s.unavailable() && !s.connecting() && !s.loading);
            assert_eq!(s.error.as_deref(), Some("Timed out"));
            s.begin_connection();
            assert!(s.reading_settings() && !s.connecting());
            assert_eq!(s.connection_epoch, epoch);
            assert!(s.error.is_none());
            s.finish_read(None);
            assert!(!s.unavailable());
        }
    }

    #[test]
    fn navigation_and_another_disconnect_cancel_the_pending_read() {
        let mut state = State::default();
        state.disconnected();
        state.reconnected(SettingsTab::RemoteHosts);
        state.loading = true;
        let generation = state.generation;
        state.leave();
        assert_ne!(state.generation, generation);
        assert!(!state.loading && !state.unavailable());
        state.disconnected();
        state.reconnected(SettingsTab::Schedules);
        let epoch = state.connection_epoch;
        state.disconnected();
        state.finish_read(None);
        assert_ne!(state.connection_epoch, epoch);
        assert!(matches!(state.connection, Connection::Closed));
        state.reconnected(SettingsTab::Terminal);
        assert!(!state.unavailable());
    }

    #[test]
    fn leaving_or_losing_the_server_hides_credentials() {
        let mut s = State::default();
        s.local = page();
        s.local.reveal = true;
        s.changed("server");
        assert!(s.local.due() && s.hosts_changed);
        s.disconnected();
        assert!(s.unavailable() && !s.local.reveal);
        assert!(s.local.report.as_ref().unwrap().settings.effective.auth_token.is_empty());
        s.reconnected(SettingsTab::Server);
        assert!(s.reading_settings() && !s.connecting());
        s.finish_read(None);
        assert!(!s.unavailable());
        s.leave();
        assert!(s.local.report.is_none());
    }
}

impl State {
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn fixture_port_save(&mut self, pending: bool) {
        if pending {
            assert_eq!(self.focus, Some(Field::Port));
            assert!(self.local.invalid);
            self.local.port = "24001".into();
            self.local.edited(Field::Port);
            self.local.begin(true, false, &json!({"http_port": 24001}));
            self.loading = true;
        } else {
            assert_eq!(self.focus, Some(Field::NodeName));
            let mut reply = Page::default();
            reply.fixture("server.get_config", json!({}));
            let mut saved = reply.report.unwrap().settings;
            saved.effective.http_port = 24001;
            saved.effective.node_name = "Updated elsewhere".into();
            self.loading = false;
            self.accept_saved(saved);
            self.local.loaded = Some(Instant::now());
            assert!(!self.local.has_draft());
        }
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn fixture_network_controls(&mut self, state: &str) {
        self.local = Page::default();
        self.local.fixture("server.get_config", json!({}));
        if state == "server-settings-partial" {
            let mut info: Snapshot = serde_json::from_value(json!({
                "session_count": 1, "runtime_dir": "", "server_pid": null
            })).unwrap();
            info.settings = self.local.report.take().unwrap().settings;
            assert_eq!(info.status(Language::English), "Running");
            assert!(info.log_path().is_none());
            self.accept_local(info);
            assert!(self.local.patch(Edit::Lan(true)).unwrap().is_some());
            self.scroll.set_offset(gpui::point(px(0.), px(0.)));
        } else if state == "server-settings-status-pending" {
            let settings = self.local.report.take().unwrap().settings;
            self.accept_initial_config(settings);
            assert!(self.local.refreshing && self.local.report.as_ref().unwrap().status_pending);
            assert!(self.allows_action(&Action::Local(Edit::Lan(true))));
            self.scroll.set_offset(gpui::point(px(0.), px(0.)));
        } else if state == "server-settings-status-timeout" {
            let settings = self.local.report.take().unwrap().settings;
            self.accept_initial_config(settings);
            assert!(self.accept_local_status(self.generation, self.connection_epoch, self.local.request,
                Err(anyhow::anyhow!("RPC `server.info` timed out"))));
            assert_eq!(self.local.port, "17777");
            assert_eq!(self.local.name, "DESKTOP-01");
            assert!(self.local.patch(Edit::Lan(true)).unwrap().is_some());
            self.scroll.scroll_to_bottom();
        } else if state == "server-settings-failed" {
            let report = self.local.report.as_mut().unwrap();
            report.version = Some("0.1.0 (Windows development build, x86_64, 2026-12-26)".into());
            report.settings.http.listening = None;
            report.settings.http.error = Some("Cannot listen on 127.0.0.1:17777 because the port is already in use. Choose another web port or stop the application using it.".into());
        } else if state == "server-settings-locked" {
            let mut report = self.local.report.take().unwrap();
            report.settings.saved = Some((17777, "DESKTOP-01".into()));
            report.settings.overridden = vec!["http_bind".into(), "http_port".into(), "allow_lan".into()];
            report.settings.effective.http_port = 33952;
            report.settings.effective.allow_lan = true;
            report.settings.http.listening = Some("0.0.0.0:33952".into());
            self.accept_local(report);
            self.next_field(false);
            assert_eq!(self.focus, Some(Field::NodeName));
            assert_eq!(self.local.port, "17777");
            assert!(!self.local.has_draft());
            assert_eq!(self.local.report.as_ref().unwrap().settings.http.listening.as_deref(), Some("0.0.0.0:33952"));
            assert_eq!(self.local.patch(Edit::Lan(false)), Ok(None));
            self.blur();
        } else if state == "server-settings-rejected" {
            self.local.name = "Keep my draft".into();
            self.local.begin(true, false, &json!({"node_name": "Keep my draft"}));
            self.local.rejected("Could not save the server settings. Access denied.".into());
            let mut retained = Page::default();
            retained.fixture("server.get_config", json!({}));
            self.accept_local(retained.report.unwrap());
            assert_eq!(self.local.name, "Keep my draft");
            assert_eq!(self.local.report.as_ref().unwrap().settings.effective.node_name, "DESKTOP-01");
            self.scroll.scroll_to_bottom();
        } else {
            self.local.port = "65536".into();
            self.local.invalid = self.local.patch(Edit::Apply(Field::Port)).is_err();
            assert!(self.local.invalid);
            self.scroll.scroll_to_bottom();
        }
    }
    pub(in crate::workspace_view) fn changed(&mut self, area: &str) {
        if area == "feishu" { self.oauth.invalidate(); }
        if matches!(area, "feishu" | "feishu_routes") {
            self.routes.invalidate();
            if area == "feishu_routes" { return; }
        }
        match area {
            "server" | "relay" => {
                self.local.loaded = None;
                self.hosts_changed = true;
                self.config_revision = self.config_revision.wrapping_add(1);
            }
            "webshell" if self.web_change.is_some() => return, // The write reads its own status back.
            "webshell" | "feishu" | "feishu_schedules" | "feishu_grants"
            | "agent_integrations" | "agent_commands" => {}
            _ => return,
        }
        self.report_revision = self.report_revision.wrapping_add(1);
        self.loaded = None;
    }
    pub(in crate::workspace_view) fn unavailable(&self) -> bool {
        !matches!(self.connection, Connection::Online)
    }

    pub(in crate::workspace_view) fn connecting(&self) -> bool {
        matches!(self.connection, Connection::Connecting(_))
    }

    pub(super) fn reading_settings(&self) -> bool {
        matches!(self.connection, Connection::Reading(_))
    }

    pub(super) fn finish_read(&mut self, error: Option<String>) {
        if self.reading_settings() {
            self.loading = false;
            self.loading_read = false;
            if error.is_none() {
                self.suspended_input = false;
            }
            self.connection = if error.is_some() { Connection::ReadFailed } else { Connection::Online };
            self.error = error;
        }
    }

    pub(super) fn leave_read(&mut self) {
        // The new page will start its own read. The generation check drops
        // the previous page's reply without changing the next page's state.
        if matches!(self.connection, Connection::Reading(_) | Connection::ReadFailed | Connection::OpenFailed(_)) {
            self.connection = Connection::Online;
            self.loading = false;
        }
    }

    pub(in crate::workspace_view) fn begin_connection(&mut self) {
        if self.connecting() || self.reading_settings() {
            return;
        }
        self.local.deselect();
        if matches!(self.connection, Connection::ReadFailed | Connection::OpenFailed(_)) {
            self.error = None;
            self.connection = Connection::Reading(Instant::now());
        } else {
            self.connection = Connection::Connecting(Instant::now());
        }
    }

    pub(super) fn temporary_open_failed(&mut self, issue: ConnectIssue) {
        if !self.unavailable() || self.reading_settings() {
            self.disconnected();
            self.error = None;
            self.connection = Connection::OpenFailed(issue);
        }
    }

    pub(in crate::workspace_view) fn connection_failed(&mut self, error: &anyhow::Error) {
        // Silent probes must not replace a reason the user is selecting
        // or turn a dropped live session into a fresh connection failure.
        if self.connecting() {
            self.disconnected();
            self.connection = Connection::Unavailable(ConnectIssue::classify(error));
        }
    }

    pub(in crate::workspace_view) fn disconnected(&mut self) {
        let next = match self.connection {
            Connection::Online | Connection::Reading(_) | Connection::ReadFailed | Connection::OpenFailed(_) => Connection::Closed,
            Connection::Connecting(_) => Connection::Unavailable(ConnectIssue::Offline),
            Connection::Closed | Connection::Unavailable(_) => return,
        };
        // End composition before active_line becomes unavailable. Preserve the
        // sheet's selected field for a reconnect, without exposing it offline.
        if !self.unavailable() {
            self.suspended_input = self.focus.is_some() || self.has_sheet();
        }
        self.deactivate();
        self.hosts.cancel_removal();
        self.connection = next;
        // Stop polling while the settings connection is down. A separate
        // permissions window may still own its own reference to the monitor.
        self.permissions = None;
        self.local.applied = None;
        self.local.set_failure(None);
        if let Some(report) = &mut self.local.report {
            report.settings.effective.auth_token.clear();
        }
        self.report = None;
        self.loaded = None;
        self.web_panel = Default::default();
        self.oauth = Default::default();
        self.owner_label.clear();
        self.web_change = None;
        self.web_commands.disconnected();
        self.commands.disconnected();
        self.hosts.disconnected();
        self.connection_epoch += 1;
        self.hosts.applying = None;
        self.installing_agents = None;
        self.agent_error = None;
        self.bot_write = None;
        self.bot_error = None;
        self.calendar_check = None;
        self.options.audit_loading = false;
        self.options.chats_loading = false;
        self.options.audit = None;
        self.options.chats_loaded = false;
        self.routes.disconnect();
        self.local.copied = None;
        self.local.refreshing = false;
        self.loading = false;
        self.loading_read = false;
        self.cancel_scan();
        self.generation += 1;
    }
    pub(in crate::workspace_view) fn reconnected(&mut self, page: SettingsTab) {
        self.local.deselect();
        let started = match self.connection {
            Connection::Connecting(start) => start,
            _ => Instant::now(),
        };
        self.connection = match page {
            SettingsTab::Server | SettingsTab::RemoteHosts |
            SettingsTab::Integrations | SettingsTab::AgentCommands | SettingsTab::Schedules if self.unavailable() => {
                Connection::Reading(started)
            }
            _ => Connection::Online,
        };
        self.error = None;
        self.changed("server");
    }
    pub(super) fn accept_saved(&mut self, settings: Settings) {
        // Acknowledge the exact submitted value before the follow-up read,
        // keeping edits made while the write was in flight.
        if let Some(last) = &self.local.report {
            self.accept_local(Snapshot {
                status_issue: last.status_issue,
                status_pending: last.status_pending,
                server_pid: last.server_pid,
                version: last.version.clone(),
                uptime_seconds: last.uptime_seconds,
                session_count: last.session_count,
                window_count: last.window_count,
                block_count: last.block_count,
                runtime_dir: last.runtime_dir.clone(),
                settings,
            });
        }
        // Refresh the listener and invalidate Remote Hosts and Web Shell
        // even when an older server doesn't emit settings.changed.
        self.changed("server");
    }

    fn revert_local_name(&mut self) {
        self.local.revert_name();
        let line = &mut self.form_lines[Field::NodeName as usize];
        *line = Default::default();
        if self.focus == Some(Field::NodeName) {
            line.focus(&self.local.name, true);
        }
    }

    // On cancellation, adopt the latest read, including any intervening
    // refreshes. A commit already dropped the marker in Page::edited.
    pub(super) fn settle_local_input(&mut self) {
        let Some(key) = self.local.composing_over_update else { return };
        let Some(report) = &self.local.report else { return };
        let line = &mut self.form_lines[key as usize];
        let value = match key {
            Field::Port => &mut self.local.port,
            Field::NodeName => &mut self.local.name,
            _ => return,
        };
        if line.marked(value).is_some() {
            return;
        }
        self.local.composing_over_update = None;
        *value = match key {
            Field::Port => report.settings.port().to_string(),
            _ => report.settings.name().to_owned(),
        };
        *line = Default::default();
        if self.focus == Some(key) {
            line.focus(value, true);
        }
    }

    pub(super) fn accept_initial_config(&mut self, settings: Settings) {
        // A new connection may be a different daemon. Show its configuration
        // immediately without carrying over the previous PID, log or counts.
        self.accept_local(Snapshot {
            settings,
            status_pending: true,
            ..Snapshot::default()
        });
        self.local.refreshing = true;
    }

    fn accept_local_status(&mut self, generation: u64, epoch: u64, request: u64,
                           response: anyhow::Result<Value>) -> bool {
        if !self.accepts_reply(generation, epoch, true)
            || self.local.request != request || self.unavailable()
            || !self.local.refreshing
            || !self.local.report.as_ref().is_some_and(|r| r.status_pending)
        {
            return false;
        }
        // The user may already be typing or selecting a value. Only replace
        // the status fields. Do not acknowledge edits or resync text inputs.
        let mut next = Snapshot::with_status(Settings::default(), response);
        if self.local.labels.status_changed(&self.local, &next) {
            self.local.deselect();
        }
        let current = self.local.report.as_mut().unwrap();
        next.settings = std::mem::take(&mut current.settings);
        self.local.replace_report(next);
        self.local.refreshing = false;
        // Measure the poll interval from completion. Preserve invalidations
        // from settings.changed received while the status RPC was pending.
        if self.local.loaded.is_some() {
            self.local.loaded = Some(Instant::now());
        }
        true
    }

    pub(super) fn accept_local(&mut self, report: Snapshot) {
        if self.focus.is_some_and(|f| !report.fields().contains(&f)) {
            self.blur();
        }
        let old_port = self.local.port.clone();
        let old_name = self.local.name.clone();
        self.local.accept(report);
        for (key, old, value) in [
            (Field::Port, old_port, &mut self.local.port),
            (Field::NodeName, old_name, &mut self.local.name),
        ] {
            if old != *value {
                let line = &mut self.form_lines[key as usize];
                if self.focus == Some(key) && line.marked(&old).is_some() {
                    *value = old;
                    self.local.composing_over_update = Some(key);
                    continue;
                }
                *line = Default::default();
                if self.focus == Some(key) {
                    line.focus(value, true);
                }
            }
        }
    }
}

impl FugueWorkspace {
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn fixture_revert_pending_name(&mut self, cx: &mut Context<Self>) {
        let state = &mut self.services;
        assert_eq!(state.focus, Some(Field::NodeName));
        assert_eq!(state.local.name, "办公主机");
        state.local.begin(true, false, &json!({"node_name": "办公主机"}));
        state.loading = true;
        assert!(state.allows_action(&Action::Local(Edit::Revert)));
        assert!(!state.allows_action(&Action::Local(Edit::Lan(true))));
        self.service_action(Action::Local(Edit::Revert), cx);
        let state = &mut self.services;
        assert_eq!(state.local.name, "Updated elsewhere");
        let mut reply = Page::default();
        reply.fixture("server.get_config", json!({}));
        let mut settings = reply.report.unwrap().settings;
        settings.effective.node_name = "办公主机".into();
        settings.effective.http_port = 24001;
        state.loading = false;
        state.accept_saved(settings);
        state.local.loaded = Some(Instant::now());
        assert_eq!(state.local.name, "办公主机");
        assert!(!state.local.has_draft());
        assert_eq!(state.focus, Some(Field::NodeName));
    }

    pub(super) fn read_local_status(&mut self, cx: &mut Context<Self>) {
        let Some(client) = self.local_server.clone() else {
            self.services.local.refreshing = false;
            self.poll_local(cx);
            return;
        };
        let generation = self.services.generation;
        let epoch = self.services.connection_epoch;
        let request = self.services.local.request;
        cx.spawn(async move |view, cx| {
            let response = crate::remote::runtime().spawn(async move {
                client.call_rpc_async("server.info", json!({})).await
            }).await.map_err(anyhow::Error::from).and_then(|r| r);
            let _ = view.update(cx, |v, cx| {
                if v.settings_page == SettingsTab::Server
                    && v.services.accept_local_status(generation, epoch, request, response)
                {
                    v.poll_local(cx);
                    cx.notify();
                }
            });
        }).detach();
    }

    pub(super) fn poll_local(&self, cx: &mut Context<Self>) {
        let generation = self.services.generation;
        let request = self.services.local.request;
        cx.spawn(async move |view, cx| {
            cx.background_executor().timer(Duration::from_secs(5)).await;
            let _ = view.update(cx, |v, cx| {
                if v.services.generation == generation
                    && v.services.local.request == request
                    && v.settings_page == SettingsTab::Server
                {
                    cx.notify();
                }
            });
        })
        .detach();
    }
    pub(super) fn local_key(&mut self, key: &gpui::Keystroke, cx: &mut Context<Self>) -> bool {
        let s = &mut self.services;
        if s.local.label_key(key, cx) {
            return true;
        }
        s.settle_local_input();
        if key.key == "tab" && s.local.report.is_some() {
            s.local.deselect();
            self.search.blur();
            s.next_field(key.modifiers.shift);
            cx.notify();
            return true;
        }
        if let Some(field) = s.focus {
            if key.key == "enter" {
                self.service_action(Action::Local(Edit::Apply(field)), cx);
                return true;
            }
        }
        false
    }
    pub(super) fn local_action(&mut self, edit: Edit, cx: &mut Context<Self>) {
        let page = &mut self.services.local;
        let Some(report) = &page.report else { return };
        let cfg = &report.settings.effective;
        match edit {
            Edit::Log(_) | Edit::Config(_) => {
                let path = if matches!(edit, Edit::Log(_)) {
                    let Some(log) = report.log_path() else { return };
                    log
                } else {
                    report.settings.path.clone()
                };
                if path.is_file() {
                    cx.reveal_path(&path);
                }
            }
            Edit::Reveal(_) => {
                if page.reveal {
                    page.hide_text();
                } else {
                    page.reveal = true;
                }
            }
            Edit::Copy(_) => {
                page.copy_value(cfg.auth_token.clone(), cx);
                let copied = Instant::now();
                page.copied = Some(copied);
                cx.spawn(async move |view, cx| {
                    cx.background_executor().timer(Duration::from_secs(2)).await;
                    let _ = view.update(cx, |v, cx| {
                        if v.services.local.copied == Some(copied) {
                            v.services.local.copied = None;
                            cx.notify();
                        }
                    });
                })
                .detach();
            }
            Edit::Revert => self.services.revert_local_name(),
            _ => match page.patch(edit) {
                Err(()) => {
                    page.deselect_error();
                    page.invalid = true;
                    self.services.scroll.scroll_to_bottom();
                }
                Ok(Some(patch)) => self.server_request("server.set_config", patch, cx),
                Ok(None) => {}
            },
        }
    }

    fn local_path(
        &self,
        report: &Snapshot,
        label: &'static str,
        edit: Edit,
        cx: &mut Context<Self>,
    ) -> gpui::Div {
        let t = self.theme();
        let help = self.tr("Show in File Explorer");
        let (id, key, exists) = match edit {
            Edit::Log(id) => (
                Label::Log,
                format!("show-server-log-{id}"),
                report.log_path().is_some_and(|log| log.is_file()),
            ),
            Edit::Config(id) => (
                Label::Config,
                format!("show-server-config-{id}"),
                report.settings.path.is_file(),
            ),
            _ => unreachable!(),
        };
        div()
            .flex()
            .gap(px(8.))
            .items_center()
            .min_h(px(32.))
            .child(div().flex_shrink_0().child(self.tr(label)))
            .child(self.local_label(report, id, cx))
            .when(exists, |d| {
                d.child(
                    self.switches.pressed
                        .card(key, 0.6, cx.listener(move |v, _: &MouseUpEvent, _, cx| {
                            v.service_action(Action::Local(edit), cx)
                        }))
                        .size(px(20.))
                        .flex_shrink_0()
                        .flex()
                        .items_center()
                        .justify_center()
                        .rounded(px(5.))
                        .hover(move |d| d.bg(t.hover_fill()))
                        .tooltip(move |_, cx| update_notice::detail(help, t, cx))
                        .child(hosts::symbol(
                            "M19 10A9 9 0 1 1 1 10A9 9 0 1 1 19 10 M12 9A3.5 3.5 0 1 1 5 9A3.5 3.5 0 1 1 12 9 M11 11.5L14.5 15",
                            t.secondary,
                            16.,
                        )),
                )
            })
    }

    fn local_input(
        &self,
        field: Field,
        label: &'static str,
        value: &str,
        width: f32,
        enabled: bool,
        cx: &mut Context<Self>,
    ) -> gpui::Div {
        let t = self.theme();
        let active = self.services.focus == Some(field);
        let hint = if field == Field::NodeName {
            std::env::var("COMPUTERNAME").unwrap_or_default()
        } else {
            String::new()
        };
        div()
            .flex()
            .items_center()
            .min_h(px(38.))
            .gap(px(6.))
            .child(div().flex_1().child(self.tr(label)))
            .child(
                div()
                    .id(("server-input", field as usize))
                    .when(field == Field::Port, |d| d.font_family("Consolas"))
                    .flex()
                    .items_center()
                    .overflow_hidden()
                    .w(px(width))
                    .h(px(26.))
                    .px(px(7.))
                    .rounded(px(6.))
                    .border_1()
                    .bg(t.surface)
                    .border_color(if active {
                        t.accent_solid
                    } else {
                        t.border_alpha(0.6)
                    })
                    .when(!enabled, |v| v.opacity(0.55))
                    .when(enabled, |v| {
                        v.cursor_text().on_mouse_down(
                            MouseButton::Left,
                            cx.listener(move |v, event, _, cx| {
                                v.service_field_down(field, event, cx)
                            }),
                        )
                    })
                    .child(
                        self.services.form_lines[field as usize]
                            .field(value, &hint, active, false, false, 12., t),
                    ),
            )
    }

    pub(super) fn connection_page(&self, cx: &mut Context<Self>) -> gpui::AnyElement {
        let theme = self.theme();
        let center = div()
            .size_full()
            .flex()
            .flex_col()
            .items_center()
            .justify_center()
            .gap(px(10.))
            .px(px(24.))
            .text_center()
            .text_size(px(13.))
            .line_height(px(17.));
        if let Connection::Connecting(start) | Connection::Reading(start) = self.services.connection {
            let animate = self.prefs.motion != Motion::Off && !crate::config::reduce_motion();
            return center
                .child(hosts::applying_indicator(start, theme.secondary, animate))
                .child(self.detail(self.tr("Reading Fugue Server's settings…")))
                .into_any_element();
        }
        let reason = match self.services.connection {
            Connection::ReadFailed => self.services.error.as_deref().unwrap_or_default(),
            Connection::Closed => self.tr("Fugue Server closed the connection"),
            Connection::Unavailable(issue) | Connection::OpenFailed(issue) => self.tr(issue.label()),
            _ => self.tr("The local Fugue Server is offline."),
        };
        center
            .child(hosts::symbol(
                "M10 1.5A8.5 8.5 0 1 1 9.99 1.5Z M4.8 11L10.7 6L10 9H15.2L9.3 14L10 11Z",
                theme.secondary, 28.,
            ))
            .child(div().font_weight(FontWeight::SEMIBOLD).child(self.tr("Cannot reach Fugue Server")))
            .child(self.connection_reason(reason, cx))
            .child(self.button("retry-connection", "Try Again", Action::Retry, false, cx))
            .into_any_element()
    }

    fn local_warning(&self, r: &Snapshot, id: Label, cx: &mut Context<Self>) -> gpui::Div {
        let shape = if id == Label::ListenerError {
            "M10 2L19 17H1Z M10 8V11M10 14V14.5"
        } else {
            "M18.5 10A8.5 8.5 0 1 1 1.5 10A8.5 8.5 0 1 1 18.5 10 M10 5V11M10 14V14.5"
        };
        div().flex().gap(px(5.)).items_start()
            .child(hosts::symbol(shape, rgb(0xd04d48).into(), 14.))
            .child(self.local_label(r, id, cx))
    }

    pub(super) fn local_page(&self, cx: &mut Context<Self>) -> gpui::AnyElement {
        let state = &self.services;
        let page = &state.local;
        let mut root = div().pt(px(12.)).text_size(px(13.)).line_height(px(18.));
        if let Some(error) = &state.error {
            root = root.child(self.server_error(error.clone(), cx));
        }
        let Some(r) = &page.report else {
            return root
                .when(state.loading, |d| d.child(self.detail(self.tr("Loading…"))))
                .into_any_element();
        };
        let settings = &r.settings;
        let cfg = &settings.effective;
        let row = |key: &'static str| {
            div()
                .flex()
                .items_center()
                .min_h(px(32.))
                .gap(px(6.))
                .child(div().flex_shrink_0().child(self.tr(key)))
        };
        let zh = self.prefs.language.is_chinese();
        let summary = r.terminal_summary(zh);
        let info = self
            .panel()
            .child(
                row("Status")
                    .child(div().flex_1())
                    .child(div().size(px(7.)).flex_shrink_0().rounded_full().bg(rgb(0x32bf61)))
                    .child(self.local_label(r, Label::Status, cx)),
            )
            .when(!r.status_pending && r.status_issue.is_none(), |d| {
                d.child(row("Terminals").child(div().flex_1()).child(self.detail(summary)))
            })
            .when(r.log_path().is_some(), |d| {
                d.child(self.local_path(r, "Log", Edit::Log(page.log_id), cx))
            })
            .when(!settings.path.as_os_str().is_empty(), |d| {
                d.child(self.local_path(r, "Settings file", Edit::Config(page.config_id), cx))
            });
        let port = self
            .local_input(
                Field::Port,
                "Web port",
                &page.port,
                90.,
                !r.locked("http_port"),
                cx,
            )
            .when(
                page.changed_field(Field::Port) && !r.locked("http_port"),
                |d| {
                    d.child(self.button(
                        "apply-port",
                        "Apply",
                        Action::Local(Edit::Apply(Field::Port)),
                        true,
                        cx,
                    ))
                },
            );
        let lan=div().flex().items_center().gap(px(26.)).py(px(7.))
            .child(div().flex_1().min_w_0().child(self.tr("Allow LAN access")).child(self.detail(self.tr("Fugue Server listens on every network interface, so phones and other machines on this network can connect. Its token still guards it."))))
            .child(self.settings_switch("Allow LAN access", cfg.allow_lan,
                state.allows_action(&Action::Local(Edit::Lan(!cfg.allow_lan))), {
                let next=!cfg.allow_lan;
                cx.listener(move|v,_,_,cx|v.service_action(Action::Local(Edit::Lan(next)),cx))
            }));
        let name = self.local_input(
            Field::NodeName,
            "Name",
            &page.name,
            220.,
            !r.locked("node_name"),
            cx,
        );
        let network = self
            .panel()
            .child(self.anchor("server-port", port))
            .when(settings.http.listening.is_some(), |d| {
                d.child(row("Listening on").child(self.local_label(r, Label::Listening, cx)))
            })
            .when_some(
                settings.http.error.as_ref().filter(|v| !v.is_empty()),
                |d, _| d.child(self.local_warning(r, Label::ListenerError, cx)),
            )
            .child(self.anchor("server-lan", lan))
            .child(self.anchor("server-name", name))
            .child(
                self.detail(self.tr("How other machines and the relay list this server."))
                    .pb(px(6.)),
            )
            .when(page.changed_field(Field::NodeName) && !r.locked("node_name"), |d| {
                d.child(
                    div()
                        .flex()
                        .justify_end()
                        .gap(px(6.))
                        .pb(px(6.))
                        .child(self.button(
                            "revert-name",
                            "Revert",
                            Action::Local(Edit::Revert),
                            false,
                            cx,
                        ))
                        .child(self.button(
                            "apply-name",
                            "Apply",
                            Action::Local(Edit::Apply(Field::NodeName)),
                            true,
                            cx,
                        )),
                )
            })
            .when(!cfg.auth_token.is_empty(), |d| {
                d.child(
                    self.anchor(
                        "server-token",
                        row("Access token")
                            .py(px(5.))
                            .child(self.local_label(r, Label::Token, cx))
                            .child(self.service_eye(
                                format!("server-reveal-{}", page.token_id),
                                page.reveal,
                                Action::Local(Edit::Reveal(page.token_id)),
                                state.allows_action(&Action::Local(Edit::Reveal(page.token_id))),
                                cx,
                            ).tooltip({
                                let tip = self.tr(if page.reveal { "Hide Token" } else { "Show Token" });
                                let theme = self.theme();
                                move |_, cx| update_notice::detail(tip, theme, cx)
                            }))
                            .child(self.button(
                                ("server-copy", page.token_id),
                                if page.copied.is_some() {
                                    "Copied"
                                } else {
                                    "Copy Token"
                                },
                                Action::Local(Edit::Copy(page.token_id)),
                                false,
                                cx,
                            )),
                    ),
                )
            })
            .when_some(r.overridden_note(zh), |d, note| {
                d.child(div().flex().items_start().gap(px(6.)).py(px(8.))
                    .child(hosts::lock(self.theme().secondary))
                    .child(self.detail(note).flex_1().min_w_0()))
            })
            .when(page.invalid, |d| d.child(self.local_warning(r, Label::PortError, cx)))
            .when(page.failure_text().is_some(), |d| d.child(self.local_warning(r, Label::ServerError, cx)))
            .when(page.shows_status_error(), |d| d.child(self.local_warning(r, Label::StatusError, cx)));
        let permission = if let Some(source) = &state.permissions {
            let theme = self.theme();
            permissions::section(
                source, self.prefs.language, self.panel(), &self.switches.pressed,
                theme.foreground, theme.secondary, cx,
            )
        } else {
            let text = if cfg!(debug_assertions) && std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() {
                self.tr("Not needed: a %@ server has no such permissions.").replace("%@", "Windows")
            } else {
                self.tr("Checking…").to_owned()
            };
            self.panel().py(px(9.)).child(self.detail(text))
        };
        root.child(self.anchor("server-status", self.heading("Fugue Server", None)))
            .child(info)
            .child(self.heading("System Permissions", None).mt(px(18.)))
            .child(permission)
            .child(self.heading("Network", None).mt(px(18.)))
            .child(network)
            .into_any_element()
    }
}
