//! The server's web terminal: the page that opens one of the server's terminals in a browser,
//! for Feishu's one-time links (`/s/<block>?ticket=…`), for the permanent Web Shell link
//! (`/w?token=…`, see `web_shell.rs`) and for the pairing link (`/mobile?token=…`).
//!
//! Every route is mounted at `/` and under `/t/<tunnel>` (behind `fugue_relay.py`); cookies are
//! scoped to that mount prefix. The page and its xterm.js assets are the Mac app's
//! (`shared/resources/WebTerminalAssets`), embedded in the binary: nothing comes from a CDN.
//!
//! Routes:
//! - `GET /w?token=<permanent>[&pane=<id>]`: the permanent link. Issues (or keeps) a session in
//!   the `fugue_wt_ws` cookie and redirects to a terminal page. `GET /w` with the cookie (the home
//!   screen's icon, a bookmark) answers with that page at once, a round trip earlier.
//! - `GET /mobile?token=<server token>`: the pairing link, which the QR codes of the menus and of
//!   Settings hold. It opens the same pages, whether or not Web Shell is on: its token already
//!   opens everything the server does.
//! - `GET /manifest.json`: the PWA manifest (`start_url` `<prefix>/w`).
//! - `GET /_assets/<name>`: the bundled page assets, the command palette the page loads on
//!   first use (`fugue-palette.js`), the page's own styles and scripts (`web_terminal_parts.rs`),
//!   and the app's Symbols Nerd Font for the terminal's icons (`web_terminal_fonts.rs`). An
//!   address with the version of what it names (`?v=`) is kept by the browser; without one, an
//!   asset that changes with the server is revalidated by its ETag.
//! - `GET /s/<block>` (and `/s/<block>/`): the page, or its WebSocket when it asks to upgrade.
//! - `GET|POST /s/<block>/nav`: the owner's pane picker (sessions, tabs, new tab, splits), the
//!   page's preferences (`setPrefs`) and folders for Go to Directory (`listDirs`).
//!
//! Preferences. The page draws with the state `{rev, desktop, web}` (`web_prefs`): the Mac app's
//! settings (`desktop`, `webshell.set_appearance`'s `defaults`) under the values changed from a
//! browser (`web`). It is embedded in the page and sent to every open page when it changes (a
//! `prefs` control message); `rev` goes up with every change. Pages now keep their own changes in
//! their browser (one set for the phone layout, one for the desktop's) over this state, which
//! they only read; `setPrefs` stays for older pages. What the server does for a page from a
//! setting comes with the request: the page's language (the `fugue_wt_lang` cookie), Prefer
//! Generated Titles (`GET nav?generated=0|1`) and Autobalance Splits (`autobalance` in
//! `splitPane` / `closePane`).
//!
//! Terminal size. The server owns each PTY's size and several clients share it (the Mac app,
//! Fugue Agents, Fugue Mobile, web pages). A writable page sizes the PTY only while it holds the
//! grid ("Auto-fit"); otherwise it draws the PTY's size scaled to fit ("Follow"). A page takes
//! the grid when its user types into it, shows or focuses it (`grid_take`: picks its tab, clicks
//! its pane, comes back to the browser window), or picks Auto-fit (last used client wins, as
//! between the app's mirror windows), and on connect when nothing but web pages has the terminal
//! open (the Mac app is closed or does not show it). Another client resizing the PTY (the Mac app's user coming back to it) takes the
//! grid back from the page. The Mac app cannot be told it is "followed" any more, so after a page
//! sized the PTY the Mac shows that size until its user interacts with the terminal there.

use crate::web_shell::{self, WebShellAppearance, WebShellSettings};
use serde_json::Map;
#[path = "web_terminal_agents.rs"]
pub mod agents;
#[path = "web_terminal_remote.rs"]
pub mod remote;
#[path = "web_terminal_relay.rs"]
mod relay;
#[path = "web_terminal_feishu.rs"]
pub mod feishu;
#[path = "web_terminal_more.rs"]
pub mod more;
#[path = "web_terminal_deck.rs"]
pub mod deck;
#[path = "web_terminal_deck_images.rs"]
mod deck_images;
#[path = "web_terminal_deck_ui.rs"]
mod deck_ui;
#[path = "web_terminal_deck_cards.rs"]
mod deck_cards;
#[path = "web_terminal_icons.rs"]
pub mod icons;
#[path = "web_terminal_fonts.rs"]
mod fonts;
#[path = "web_terminal_parts.rs"]
mod parts;
#[path = "web_terminal_preview.rs"]
pub mod preview;
#[path = "web_terminal_site.rs"]
pub mod site;
#[path = "web_terminal_site_loopback.rs"]
pub mod site_loopback;
#[path = "web_terminal_diag.rs"]
mod diag;
use crate::web_terminal_i18n;
use axum::body::Body;
use axum::extract::ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade};
use axum::extract::{FromRequestParts, OriginalUri, Path, Query, RawQuery, Request, State};
use axum::http::{header, HeaderMap, HeaderValue, Method, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::Router;
use chrono::Utc;
use fugue_conversations::ServerBridge;
use fugue_protocol::{
    BlockMetaPayload, BlockSnapshot, FeishuWebTerminalLinkDto, Frame, FrameKind, LayoutNode,
    SessionSnapshot, SnapshotBeginPayload,
};
use futures_util::{SinkExt, StreamExt};
use parking_lot::{Mutex, RwLock};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};
use tokio::sync::mpsc;
use uuid::Uuid;

/// How long a link may wait before it is opened. Opening it trades the ticket for a session.
const TICKET_TTL_SECONDS: i64 = 15 * 60;
const SESSION_TTL_SECONDS: i64 = 8 * 3600;
/// A pane picker's ticket to the next page of the same session.
const NAV_TICKET_TTL_SECONDS: i64 = 60;
const MAX_GRANTS: usize = 4096;
const FEISHU_COOKIE: &str = "fugue_wt";
/// How often an open page's session is checked again (expiry; revocation closes at once).
const REVALIDATE_INTERVAL: Duration = Duration::from_secs(15);
const MAX_INPUT_BYTES: usize = 65_536;
const MAX_NAV_BODY_BYTES: usize = 4096;

/// WebSocket close codes the page understands.
const CLOSE_POLICY: u16 = 1008;
const CLOSE_TERMINAL_GONE: u16 = 4410;
/// A program's output reaches a page in one message per burst (`gather_output`): the socket waits
/// this long after each piece for the next one, at most `OUTPUT_HOLD` in all and up to
/// `OUTPUT_BATCH_MAX` bytes.
const OUTPUT_GAP: Duration = Duration::from_millis(4);
const OUTPUT_HOLD: Duration = Duration::from_millis(16);
const OUTPUT_BATCH_MAX: usize = 1 << 20;

#[derive(Debug, Clone)]
struct Grant {
    token: String,
    /// The terminal the grant is for; for a workspace session, the one it was opened from.
    block_id: String,
    writable: bool,
    /// Owner only: may open any terminal and use the pane picker.
    workspace: bool,
    one_time: bool,
    /// A permanent Web Shell session (or a picker ticket of one).
    permanent: bool,
    /// A picker ticket continues this session instead of starting a new one.
    session_token: Option<String>,
    expires_at: i64,
}

enum ConnCommand {
    Control(String),
    Close(u16),
}

struct LiveConn {
    block_id: String,
    token: String,
    permanent: bool,
    writable: bool,
    /// An owner page (pane picker): told when the workspace changes (`nav`).
    workspace: bool,
    sub_id: u64,
    tx: mpsc::UnboundedSender<ConnCommand>,
}

/// Who sizes one PTY among its writable pages (see the module comment).
#[derive(Default)]
struct BlockGrid {
    owner: Option<u64>,
    /// Writable pages, the most recently active last.
    writers: Vec<u64>,
    /// Pages whose user picked Follow: never take the grid by typing.
    followers: HashSet<u64>,
    /// Sizes the owner asked for lately: a resize notice of one of them is the owner's own.
    requested: VecDeque<(u16, u16, Instant)>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum GridMode {
    Auto,
    Owner,
    Follow,
}

pub struct WebTerminalState {
    bridge: Arc<dyn ServerBridge>,
    grants: RwLock<HashMap<String, Grant>>,
    /// Where `web-shell.json` is kept; `None` keeps Web Shell in memory (tests).
    state_dir: Option<PathBuf>,
    web_shell: RwLock<WebShellSettings>,
    /// The server's own token: opens the pairing link and signs its sessions.
    server_token: RwLock<String>,
    conns: Mutex<HashMap<u64, LiveConn>>,
    grids: Mutex<HashMap<String, BlockGrid>>,
    mobile_modes: Mutex<HashMap<String, &'static str>>,
    next_conn: AtomicU64,
    /// The installed agents the pane picker offers (`agents`).
    launchers: Mutex<agents::LauncherCache>,
    /// The Feishu bridge this web terminal belongs to, for the menus' Feishu items (`feishu`).
    /// Where the agents' status line reports are kept (`agent_status`).
    statusline_dir: RwLock<Option<PathBuf>>,
    feishu: OnceLock<std::sync::Weak<dyn feishu::FeishuItems>>,
    /// The relays the pages made and clients told of (`relay.note`), newest first (`relay`:
    /// Return Findings finds a pane's partner).
    relays: Mutex<Vec<fugue_conversations::agent_relay::AgentRelayRecord>>,
    /// The preview origin's tickets and capabilities (`preview`).
    preview: preview::PreviewState,
    /// The images its pages' conversations name (`deck_images`).
    images: deck_images::Images,
}

/// What `webshell.status` reports besides the URL (which needs the server's addresses).
#[derive(Debug, Clone, PartialEq)]
pub struct WebShellState {
    pub enabled: bool,
    pub has_token: bool,
    /// The permanent token while Web Shell is on.
    pub active_token: Option<String>,
    pub active_sessions: usize,
}

impl WebTerminalState {
    pub fn new(bridge: Arc<dyn ServerBridge>) -> Arc<Self> {
        Self::build(bridge, None)
    }

    /// The bridge its pages act through (the server's terminals and remote hosts).
    pub fn bridge(&self) -> &Arc<dyn ServerBridge> {
        &self.bridge
    }

    /// Web Shell's settings in `state_dir` (`web-shell.json`).
    pub fn with_state_dir(bridge: Arc<dyn ServerBridge>, state_dir: PathBuf) -> Arc<Self> {
        Self::build(bridge, Some(state_dir))
    }

    fn build(bridge: Arc<dyn ServerBridge>, state_dir: Option<PathBuf>) -> Arc<Self> {
        let web_shell = state_dir
            .as_deref()
            .map(WebShellSettings::load)
            .unwrap_or_default();
        Arc::new(Self {
            bridge,
            grants: RwLock::new(HashMap::new()),
            state_dir,
            web_shell: RwLock::new(web_shell),
            // Nobody knows this one: no pairing link opens until the server sets its own.
            server_token: RwLock::new(web_shell::generate_permanent_token()),
            conns: Mutex::new(HashMap::new()),
            grids: Mutex::new(HashMap::new()),
            mobile_modes: Mutex::new(HashMap::new()),
            next_conn: AtomicU64::new(1),
            launchers: Mutex::new(agents::LauncherCache::default()),
            statusline_dir: RwLock::new(None),
            feishu: OnceLock::new(),
            images: deck_images::Images::default(),
            relays: Mutex::new(Vec::new()),
            preview: preview::PreviewState::default(),
        })
    }

    /// The preview origin's state (its listener, the server's own ports, the relay's preview port).
    pub fn preview(&self) -> &preview::PreviewState {
        &self.preview
    }

    pub fn set_statusline_dir(&self, dir: Option<PathBuf>) {
        *self.statusline_dir.write() = dir;
    }

    /// The Feishu bot whose items the pages show (set once, as the bot's service starts; the
    /// service owns this state).
    pub fn attach_feishu(&self, items: std::sync::Weak<dyn feishu::FeishuItems>) {
        let _ = self.feishu.set(items);
    }

    fn feishu(&self) -> Option<Arc<dyn feishu::FeishuItems>> {
        self.feishu.get().and_then(std::sync::Weak::upgrade)
    }

    // MARK: - Feishu one-time links

    pub fn issue_link(
        &self,
        block_id: &str,
        writable: bool,
        workspace: bool,
        base_url: &str,
    ) -> anyhow::Result<FeishuWebTerminalLinkDto> {
        if remote::is_remote_id(block_id) {
            anyhow::bail!("block not found: {block_id}");
        }
        let block = self
            .resolve_block(block_id)
            .ok_or_else(|| anyhow::anyhow!("block not found: {block_id}"))?;
        let token = random_token();
        let expires_at = Utc::now().timestamp() + TICKET_TTL_SECONDS;
        self.insert_grant(Grant {
            token: token.clone(),
            block_id: block.block_id.clone(),
            writable,
            workspace: workspace && writable,
            one_time: true,
            permanent: false,
            session_token: None,
            expires_at,
        });
        let base = base_url.trim_end_matches('/');
        Ok(FeishuWebTerminalLinkDto {
            url: format!("{base}/s/{}?ticket={token}", page_id(&block.block_id)),
            block_id: block.block_id,
            writable,
            expires_at_unix: expires_at,
        })
    }

    fn insert_grant(&self, grant: Grant) -> bool {
        let now = Utc::now().timestamp();
        let mut grants = self.grants.write();
        if grants.len() >= MAX_GRANTS {
            grants.retain(|_, g| g.expires_at > now);
            if grants.len() >= MAX_GRANTS {
                return false;
            }
        }
        grants.insert(grant.token.clone(), grant);
        true
    }

    // MARK: - Web Shell settings

    pub fn web_shell_state(&self) -> WebShellState {
        let settings = self.web_shell.read();
        WebShellState {
            enabled: settings.enabled,
            has_token: settings.has_token(),
            active_token: settings.active_token().map(str::to_string),
            active_sessions: self.active_permanent_sessions(),
        }
    }

    fn save_web_shell(&self, settings: &WebShellSettings) -> anyhow::Result<()> {
        if let Some(dir) = &self.state_dir {
            settings.save(dir)?;
        }
        Ok(())
    }

    /// Turns Web Shell on (with a new token when there is none yet) or off. Off ends every
    /// session its link opened; the token is kept, so turning it on again revives the same link.
    pub fn set_web_shell_enabled(&self, enabled: bool) -> anyhow::Result<()> {
        {
            let mut settings = self.web_shell.write();
            let mut next = settings.clone();
            next.enabled = enabled;
            if enabled && !next.has_token() {
                next.token = web_shell::generate_permanent_token();
            }
            if next != *settings {
                self.save_web_shell(&next)?;
                *settings = next;
            }
        }
        if !enabled {
            self.end_unsigned_sessions();
        }
        Ok(())
    }

    /// A new permanent token: the old link and every session it opened stop working.
    pub fn rotate_web_shell(&self) -> anyhow::Result<()> {
        {
            let mut settings = self.web_shell.write();
            let mut next = settings.clone();
            next.token = web_shell::generate_permanent_token();
            self.save_web_shell(&next)?;
            *settings = next;
        }
        self.end_unsigned_sessions();
        Ok(())
    }

    /// The server's own token, at start and whenever it changes: the old pairing link and every
    /// session it opened stop working. A server without a token has no pairing link.
    pub fn set_server_token(&self, token: Option<&str>) {
        *self.server_token.write() = token.map_or_else(web_shell::generate_permanent_token, str::to_string);
        self.end_unsigned_sessions();
    }

    /// The Mac app's own token (and on/off) when the server has none yet, so the links the
    /// owner saved keep their token. `false` when the server already has one.
    pub fn adopt_web_shell_token(&self, token: &str, enabled: bool) -> anyhow::Result<bool> {
        let token = token.trim();
        if !web_shell::is_acceptable_permanent_token(token) {
            anyhow::bail!("unacceptable Web Shell token");
        }
        let mut settings = self.web_shell.write();
        if settings.has_token() {
            return Ok(false);
        }
        let mut next = settings.clone();
        next.token = token.to_string();
        next.enabled = enabled;
        self.save_web_shell(&next)?;
        *settings = next;
        Ok(true)
    }

    /// The Mac app's theme catalog, its theme and (`defaults`, when given) its own settings as
    /// the page's `desktop` preferences: keys the page does not have and values out of range are
    /// left out. Without `defaults` the desktop layer stays as it was.
    pub fn set_web_shell_appearance(&self, themes: Value, desktop_theme_id: &str, defaults: Option<&Value>) -> anyhow::Result<()> {
        if !themes.is_array() {
            anyhow::bail!("themes must be an array");
        }
        let defaults: Option<Map<String, Value>> = defaults.map(|d| {
            d.as_object()
                .map(|m| m.iter().filter(|(k, v)| web_shell::valid_pref(k, v)).map(|(k, v)| (k.clone(), v.clone())).collect())
                .unwrap_or_default()
        });
        let titles_before = self.prefers_generated_titles();
        let (theme_changed, prefs) = {
            let mut settings = self.web_shell.write();
            let mut next = settings.clone();
            let previous_defaults = settings.appearance.as_ref().map(|a| a.defaults.clone()).unwrap_or_default();
            let defaults = defaults.unwrap_or_else(|| previous_defaults.clone());
            let desktop_changed = defaults != previous_defaults;
            next.appearance = Some(WebShellAppearance {
                themes,
                desktop_theme_id: desktop_theme_id.trim().to_string(),
                defaults,
            });
            if desktop_changed {
                next.prefs.rev += 1;
            }
            let theme_changed = settings.appearance.as_ref().map(|a| a.desktop_theme_id.as_str())
                != next.appearance.as_ref().map(|a| a.desktop_theme_id.as_str());
            if next != *settings {
                self.save_web_shell(&next)?;
                *settings = next;
            }
            (theme_changed, desktop_changed.then(|| prefs_state(&settings)))
        };
        // Open pages draw with the desktop's theme at once, as the app's windows do.
        if theme_changed {
            self.broadcast_control(false, &control_theme(desktop_theme_id.trim()));
        }
        if let Some(prefs) = prefs {
            self.broadcast_control(false, &control_prefs(&prefs));
            if self.prefers_generated_titles() != titles_before {
                self.notify_nav_changed();
            }
        }
        Ok(())
    }

    /// A program in `block_id` asked for a notification (OSC 9 / 777, the server's event
    /// `terminal.notification`): owner pages raise it as the app does (Terminal Notifications).
    /// `id` tells a page the copies its several sockets get apart.
    pub fn notify_terminal(&self, block_id: &str, title: &str, body: &str) {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        let text = json!({ "fugue": "wt.control", "type": "notify", "id": id, "pane": page_id(block_id), "title": title, "body": body }).to_string();
        self.broadcast_control(true, &text);
    }

    /// Prefer generated titles (on unless a layer turns it off), as [`block_title`] takes it.
    pub(crate) fn prefers_generated_titles(&self) -> bool {
        effective_pref(&self.web_shell.read(), "preferGeneratedTitles") != Some(Value::Bool(false))
    }

    /// Autobalance Splits (the app's default, on unless a layer turns it off): a split or a
    /// closed pane made from a page leaves `window_id`'s panes sharing their axis equally, as
    /// the app's own splits do. The app keeps dividers someone resized; the server balances all.
    /// `asked`: the page's own setting (pages keep their settings in the browser and send it
    /// with the request), over the preferences'.
    fn autobalance(&self, window_id: &str, asked: Option<bool>) {
        if asked.unwrap_or_else(|| effective_pref(&self.web_shell.read(), "autobalance") != Some(Value::Bool(false))) {
            let _ = self.bridge.balance_window(window_id);
        }
    }

    /// The page's preferences: `{rev, desktop, web}`.
    pub fn web_prefs(&self) -> Value {
        prefs_state(&self.web_shell.read())
    }

    /// Changes the `web` layer: `changes` maps keys to a value or `null` (back to the desktop's).
    /// Every change is checked first; one invalid key or value rejects them all. Every open page
    /// hears the new state when anything changed.
    pub fn set_web_prefs(&self, changes: &Value) -> Result<Value, PrefsRejected> {
        let Some(changes) = changes.as_object() else {
            return Err(PrefsRejected { error: "invalid", key: String::new() });
        };
        if let Some((key, _)) = changes
            .iter()
            .find(|(k, v)| if v.is_null() { web_shell::pref_kind(k).is_none() } else { !web_shell::valid_pref(k, v) })
        {
            return Err(PrefsRejected { error: "invalid", key: key.clone() });
        }
        let titles_before = self.prefers_generated_titles();
        let (state, changed) = {
            let mut settings = self.web_shell.write();
            let mut next = settings.clone();
            let mut changed = false;
            for (key, value) in changes {
                if value.is_null() {
                    changed |= next.prefs.values.remove(key).is_some();
                } else if next.prefs.values.get(key) != Some(value) {
                    next.prefs.values.insert(key.clone(), value.clone());
                    changed = true;
                }
            }
            if changed {
                next.prefs.rev += 1;
                if let Err(error) = self.save_web_shell(&next) {
                    tracing::warn!(%error, "web-shell.json not saved");
                    return Err(PrefsRejected { error: "save", key: String::new() });
                }
                *settings = next;
            }
            (prefs_state(&settings), changed)
        };
        if changed {
            self.broadcast_control(false, &control_prefs(&state));
            if self.prefers_generated_titles() != titles_before {
                self.notify_nav_changed();
            }
        }
        Ok(state)
    }

    /// The workspace changed (a tab, a pane, a split, a title, a zoom): owner pages read their
    /// tree again instead of waiting for their next poll. fugue-server calls it from its events,
    /// at most every few tens of milliseconds.
    pub fn notify_nav_changed(&self) {
        self.broadcast_control(true, &control_nav());
    }

    /// Sends a control message to every open page (`workspace_only`: owner pages only).
    fn broadcast_control(&self, workspace_only: bool, text: &str) {
        for conn in self.conns.lock().values() {
            if !workspace_only || conn.workspace {
                let _ = conn.tx.send(ConnCommand::Control(text.to_string()));
            }
        }
    }

    fn active_permanent_token(&self) -> Option<String> {
        self.web_shell.read().active_token().map(str::to_string)
    }

    /// Browsers with a permanent session that have a terminal open now.
    pub fn active_permanent_sessions(&self) -> usize {
        self.conns
            .lock()
            .values()
            .filter(|c| c.permanent)
            .map(|c| c.token.as_str())
            .collect::<HashSet<_>>()
            .len()
    }

    /// The tokens that sign permanent sessions: the Web Shell's while it is on, and the server's.
    fn session_keys(&self) -> Vec<String> {
        self.active_permanent_token().into_iter().chain([self.server_token.read().clone()]).collect()
    }

    /// The token that signed `session`, and when; `None` once neither does any more.
    fn signature(&self, session: &str, now: i64) -> Option<(String, i64)> {
        signature(&self.session_keys(), session, now)
    }

    /// Ends the permanent sessions whose token was replaced or turned off.
    fn end_unsigned_sessions(&self) {
        let (keys, now) = (self.session_keys(), Utc::now().timestamp());
        let ended = |session: &str| signature(&keys, session, now).is_none();
        self.grants
            .write()
            .retain(|_, g| !g.permanent || !ended(g.session_token.as_deref().unwrap_or(&g.token)));
        self.images.forget();
        for conn in self.conns.lock().values().filter(|c| c.permanent && ended(&c.token)) {
            let _ = conn.tx.send(ConnCommand::Close(CLOSE_POLICY));
        }
    }

    // MARK: - Grants

    /// The grant for a token a browser presented. A permanent session issued before the server
    /// restarted is not in `grants`; when a current token signed it (`session_keys`) it is
    /// restored here, so every check sees it the same way.
    fn presented_grant(&self, candidate: &str, now: i64) -> Option<Grant> {
        if candidate.is_empty() {
            return None;
        }
        if let Some(grant) = self.grants.read().get(candidate).cloned() {
            return Some(grant);
        }
        let (_, issued_at) = self.signature(candidate, now)?;
        let grant = permanent_session_grant(candidate, issued_at);
        self.insert_grant(grant.clone()).then_some(grant)
    }

    /// A live session (never a ticket) that may open `block_id`.
    fn validate_session(&self, candidate: &str, block_id: &str, require_writable: bool) -> Option<Grant> {
        let now = Utc::now().timestamp();
        let grant = self.presented_grant(candidate, now)?;
        let ok = !grant.one_time
            && grant.expires_at > now
            && (grant.workspace || grant.block_id == block_id)
            && (!remote::is_remote_id(block_id) || remote::owner(&grant))
            && (!require_writable || grant.writable)
            && web_shell::constant_time_eq(candidate, &grant.token);
        ok.then_some(grant)
    }

    /// A live writable workspace session (the pane picker's).
    fn workspace_session(&self, candidate: &str) -> Option<Grant> {
        let now = Utc::now().timestamp();
        self.presented_grant(candidate, now)
            .filter(|g| g.workspace && g.writable && !g.one_time && g.expires_at > now)
    }

    fn live_permanent_session(&self, candidate: &str) -> Option<Grant> {
        self.workspace_session(candidate).filter(|g| g.permanent)
    }

    /// The session for a visit by a permanent link: the browser's own while it is less than a day
    /// old, else a newly issued one. `key` is the token the link held; a visit without one
    /// (`/w` from the home screen) goes on with what signed the browser's session.
    fn issue_or_reuse_permanent_session(&self, existing: Option<&str>, key: Option<String>) -> Option<String> {
        let now = Utc::now().timestamp();
        let signed = existing.and_then(|session| self.signature(session, now));
        if let (Some(existing), Some((signer, issued_at))) = (existing, &signed) {
            if key.as_ref().is_none_or(|k| k == signer) && now - issued_at < web_shell::SESSION_REFRESH_AGE_SECS {
                return Some(existing.to_string());
            }
        }
        let key = key.or(signed.map(|(signer, _)| signer))?;
        let token = web_shell::make_session_token(&key, now);
        self.insert_grant(permanent_session_grant(&token, now)).then_some(token)
    }

    fn peek_ticket(&self, ticket: &str, block_id: &str) -> Option<bool> {
        let now = Utc::now().timestamp();
        self.grants
            .read()
            .get(ticket)
            .filter(|g| g.one_time && g.block_id == block_id && g.expires_at > now)
            .map(|g| g.writable)
    }

    /// Trades a one-time ticket for a session: a new one, or the picker's session it continues.
    fn redeem_ticket(&self, ticket: &str, block_id: &str) -> Option<Grant> {
        let now = Utc::now().timestamp();
        let grant = {
            let mut grants = self.grants.write();
            grants.retain(|_, g| g.expires_at > now);
            let grant = grants.get(ticket).cloned()?;
            if !grant.one_time || grant.block_id != block_id || !web_shell::constant_time_eq(ticket, &grant.token) {
                return None;
            }
            if remote::is_remote_id(block_id) && !grant.permanent {
                return None;
            }
            grants.remove(ticket);
            grant
        };
        if let Some(session) = &grant.session_token {
            return self.workspace_session(session);
        }
        let session = Grant {
            token: random_token(),
            block_id: grant.block_id,
            writable: grant.writable,
            workspace: grant.workspace && grant.writable,
            one_time: false,
            permanent: false,
            session_token: None,
            expires_at: now + SESSION_TTL_SECONDS,
        };
        self.insert_grant(session.clone()).then_some(session)
    }

    fn issue_nav_ticket(&self, block_id: &str, session: &Grant) -> Option<String> {
        let ticket = random_token();
        let grant = Grant {
            token: ticket.clone(),
            block_id: block_id.to_string(),
            writable: true,
            workspace: true,
            one_time: true,
            permanent: session.permanent,
            session_token: Some(session.token.clone()),
            expires_at: Utc::now().timestamp() + NAV_TICKET_TTL_SECONDS,
        };
        self.insert_grant(grant).then_some(ticket)
    }

    /// Ends the Feishu workspace sessions opened from `blocks` (closing that terminal ends them).
    fn end_workspace_sessions_from(&self, blocks: &HashSet<String>) {
        let ended: HashSet<String> = {
            let mut grants = self.grants.write();
            let ended: HashSet<String> = grants
                .values()
                .filter(|g| g.workspace && !g.permanent && !g.one_time && blocks.contains(&g.block_id))
                .map(|g| g.token.clone())
                .collect();
            grants.retain(|t, g| {
                !ended.contains(t) && !g.session_token.as_ref().is_some_and(|s| ended.contains(s))
            });
            ended
        };
        for conn in self.conns.lock().values().filter(|c| ended.contains(&c.token)) {
            let _ = conn.tx.send(ConnCommand::Close(CLOSE_POLICY));
        }
    }

    // MARK: - Blocks

    /// A block by any of the names a page uses: `block:<UUID>`, or the bare (lowercase) UUID.
    fn resolve_block(&self, raw: &str) -> Option<BlockSnapshot> {
        let raw = raw.trim();
        if raw.is_empty() {
            return None;
        }
        let bare = raw.strip_prefix("block:").unwrap_or(raw);
        [
            format!("block:{}", bare.to_uppercase()),
            raw.to_string(),
            format!("block:{bare}"),
        ]
        .iter()
        .find_map(|id| self.bridge.get_block(id))
    }

    /// The terminal `/w` opens when the link names none: the first session's current tab.
    fn default_block(&self) -> Option<String> {
        let sessions = self.bridge.list_sessions();
        for session in &sessions {
            let window = session
                .active_window_id
                .as_ref()
                .and_then(|id| session.windows.iter().find(|w| &w.window_id == id))
                .or_else(|| session.windows.first());
            if let Some(window) = window {
                if let Some(block) = focused_or_first(window) {
                    return Some(block);
                }
            }
        }
        sessions
            .iter()
            .flat_map(|s| s.windows.iter())
            .find_map(focused_or_first)
    }

    // MARK: - Grid ownership

    fn send_control(&self, conn_id: u64, text: String) {
        if let Some(conn) = self.conns.lock().get(&conn_id) {
            let _ = conn.tx.send(ConnCommand::Control(text));
        }
    }

    fn current_size(&self, block_id: &str) -> (u16, u16) {
        self.bridge
            .get_block(block_id)
            .map(|b| (b.cols, b.rows))
            .unwrap_or((80, 24))
    }

    /// A writable page connected. Returns whether it holds the grid.
    fn grid_connect(&self, block_id: &str, conn: u64, mode: GridMode, others_attached: bool) -> bool {
        let previous = {
            let mut grids = self.grids.lock();
            let grid = grids.entry(block_id.to_string()).or_default();
            grid.writers.retain(|c| *c != conn);
            grid.writers.push(conn);
            let previous = grid.owner;
            match mode {
                GridMode::Follow => {
                    grid.followers.insert(conn);
                }
                GridMode::Owner => {
                    grid.followers.remove(&conn);
                    grid.owner = Some(conn);
                }
                GridMode::Auto => {
                    grid.followers.remove(&conn);
                    if !others_attached && grid.owner.is_none() {
                        grid.owner = Some(conn);
                    }
                }
            }
            if grid.owner == Some(conn) {
                grid.requested.clear();
            }
            (grid.owner == Some(conn)).then_some(previous).flatten().filter(|p| *p != conn)
        };
        if let Some(previous) = previous {
            let (cols, rows) = self.current_size(block_id);
            self.send_control(previous, control_grid_pin(cols, rows));
        }
        self.grids.lock().get(block_id).and_then(|g| g.owner) == Some(conn)
    }

    /// The page takes the grid (its user typed, showed or focused the terminal, or picked Auto-fit).
    fn grid_claim(&self, block_id: &str, conn: u64, explicit: bool) {
        let previous = {
            let mut grids = self.grids.lock();
            let Some(grid) = grids.get_mut(block_id) else { return };
            if !explicit && grid.followers.contains(&conn) {
                return;
            }
            if explicit {
                grid.followers.remove(&conn);
            }
            grid.writers.retain(|c| *c != conn);
            grid.writers.push(conn);
            if grid.owner == Some(conn) {
                return;
            }
            let previous = grid.owner.replace(conn);
            grid.requested.clear();
            previous
        };
        if let Some(previous) = previous {
            let (cols, rows) = self.current_size(block_id);
            self.send_control(previous, control_grid_pin(cols, rows));
        }
        self.send_control(conn, control_grid_owner());
    }

    /// The page's user picked Follow: it stops sizing the PTY.
    fn grid_follow(&self, block_id: &str, conn: u64) {
        if let Some(grid) = self.grids.lock().get_mut(block_id) {
            grid.followers.insert(conn);
            if grid.owner == Some(conn) {
                grid.owner = None;
            }
        }
        let (cols, rows) = self.current_size(block_id);
        self.send_control(conn, control_grid_pin(cols, rows));
    }

    fn grid_is_owner(&self, block_id: &str, conn: u64) -> bool {
        self.grids.lock().get(block_id).and_then(|g| g.owner) == Some(conn)
    }

    fn grid_note_request(&self, block_id: &str, cols: u16, rows: u16) {
        if let Some(grid) = self.grids.lock().get_mut(block_id) {
            let now = Instant::now();
            grid.requested.retain(|(_, _, at)| now.duration_since(*at) < Duration::from_secs(5));
            grid.requested.push_back((cols, rows, now));
            while grid.requested.len() > 8 {
                grid.requested.pop_front();
            }
        }
    }

    /// The PTY is now `cols`x`rows`. A size the owning page did not ask for came from another
    /// client (the Mac app's user resizing or coming back to the terminal): that client has the
    /// grid now, and the page follows it until its user types again.
    fn grid_note_size(&self, block_id: &str, cols: u16, rows: u16) {
        if let Some(grid) = self.grids.lock().get_mut(block_id) {
            if grid.owner.is_some() && !grid.requested.iter().any(|(c, r, _)| *c == cols && *r == rows) {
                grid.owner = None;
                grid.requested.clear();
            }
        }
    }

    /// A page closed: the next writable page that does not follow takes the grid it held.
    fn grid_disconnect(&self, block_id: &str, conn: u64) {
        let promoted = {
            let mut grids = self.grids.lock();
            let Some(grid) = grids.get_mut(block_id) else { return };
            grid.writers.retain(|c| *c != conn);
            grid.followers.remove(&conn);
            let promoted = if grid.owner == Some(conn) {
                let next = grid.writers.iter().rev().find(|c| !grid.followers.contains(c)).copied();
                grid.owner = next;
                grid.requested.clear();
                next
            } else {
                None
            };
            if grid.writers.is_empty() {
                grids.remove(block_id);
            }
            promoted
        };
        if let Some(next) = promoted {
            self.send_control(next, control_grid_owner());
        }
    }

    fn mobile_mode(&self, block_id: &str) -> &'static str {
        self.mobile_modes.lock().get(block_id).copied().unwrap_or("buffer")
    }

    fn set_mobile_mode(&self, block_id: &str, mode: &'static str, from: u64) {
        self.mobile_modes.lock().insert(block_id.to_string(), mode);
        let text = control_mobile_mode(mode);
        for (id, conn) in self.conns.lock().iter() {
            if *id != from && conn.block_id == block_id && conn.writable {
                let _ = conn.tx.send(ConnCommand::Control(text.clone()));
            }
        }
    }
}

/// Why `set_web_prefs` changed nothing: `invalid` (`key` names the first bad key; empty when
/// `changes` is not an object) or `save`.
#[derive(Debug, Clone, PartialEq)]
pub struct PrefsRejected {
    pub error: &'static str,
    pub key: String,
}

impl std::fmt::Display for PrefsRejected {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match (self.error, self.key.as_str()) {
            ("invalid", "") => write!(f, "changes must be an object of preferences"),
            ("invalid", key) => write!(f, "invalid preference: {key}"),
            (error, _) => write!(f, "preferences not saved: {error}"),
        }
    }
}

impl std::error::Error for PrefsRejected {}

/// The page's preferences as pages and RPCs see them.
/// `early`, only when set: `true`, the page loads fugue-palette.js at once, as only it draws some
/// of these values ([`web_shell::prefs_need_palette`]); else `"notify"` while Terminal
/// Notifications is on ([`web_shell::prefs_notify`]): only that file shows a program's
/// notification, so a page the browser lets notify loads it at once too, and none arriving in its
/// first seconds waits for the idle load.
fn prefs_state(settings: &WebShellSettings) -> Value {
    let desktop = settings.appearance.as_ref().map(|a| a.defaults.clone()).unwrap_or_default();
    let mut state = json!({ "rev": settings.prefs.rev, "desktop": desktop, "web": settings.prefs.values });
    if web_shell::prefs_need_palette(&desktop, &settings.prefs.values) {
        state["early"] = json!(true);
    } else if web_shell::prefs_notify(&desktop, &settings.prefs.values) {
        state["early"] = json!("notify");
    }
    state
}

/// A preference as the page sees it: the web layer's value, else the desktop's, else `None`.
fn effective_pref(settings: &WebShellSettings, key: &str) -> Option<Value> {
    settings
        .prefs
        .values
        .get(key)
        .or_else(|| settings.appearance.as_ref().and_then(|a| a.defaults.get(key)))
        .cloned()
}

/// The page's language as its preferences choose it (the web value, else the desktop's):
/// `Some(true)` for Chinese, `Some(false)` for English, `None` to follow the browser.
fn prefs_language(prefs: &Value) -> Option<bool> {
    let pick = |layer: &str| prefs.get(layer).and_then(|l| l.get("language")).and_then(Value::as_str);
    match pick("web").or_else(|| pick("desktop")) {
        Some("zh-Hans") => Some(true),
        Some("en") => Some(false),
        _ => None,
    }
}

/// Which of `keys` signed `session`, and when.
fn signature(keys: &[String], session: &str, now: i64) -> Option<(String, i64)> {
    keys.iter().find_map(|key| Some((key.clone(), web_shell::verify_session_token(session, key, now)?)))
}

fn permanent_session_grant(token: &str, issued_at: i64) -> Grant {
    Grant {
        token: token.to_string(),
        block_id: String::new(),
        writable: true,
        workspace: true,
        one_time: false,
        permanent: true,
        session_token: None,
        expires_at: issued_at + web_shell::SESSION_LIFETIME_SECS,
    }
}

/// The window's focused terminal, or its first one still running; `None` when every terminal in
/// it has exited. Never an exited one: `/w` sends the page there, and a page reloaded on an
/// exited terminal used to come back to `/w`, which picked the same terminal again (a redirect
/// loop on a phone that reloads a tab whose agent has finished).
fn focused_or_first(window: &fugue_protocol::WindowSnapshot) -> Option<String> {
    window
        .blocks
        .iter()
        .find(|b| b.block_id == window.focused_block_id && b.exited.is_none())
        .or_else(|| window.blocks.iter().find(|b| b.exited.is_none()))
        .map(|b| b.block_id.clone())
}

fn random_token() -> String {
    format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple())
}

/// How a page names a server id: `block:ABC-…` is `abc-…` (the Mac app's pane ids).
pub fn page_id(id: &str) -> String {
    id.split_once(':').map(|(_, rest)| rest).unwrap_or(id).to_lowercase()
}

fn same_page_id(id: &str, page: &str) -> bool {
    page_id(id) == page.trim().to_lowercase()
}

// MARK: - Control messages (text frames; PTY output always goes in binary frames)

fn control_write(writable: bool) -> String {
    format!(r#"{{"botmux":"terminal.write","write":{writable}}}"#)
}

/// The rows of the snapshot just sent where shell prompts start, from the top of its active
/// screen (`SnapshotBeginPayload::prompts`): the page's Jump to Prompt marks them.
fn control_prompts(rows: &[i64]) -> String {
    json!({ "fugue": "wt.control", "type": "prompts", "rows": rows }).to_string()
}

fn control_mobile_mode(mode: &str) -> String {
    let mode = if mode == "live" { "live" } else { "buffer" };
    format!(r#"{{"fugue":"wt.control","type":"mobile_input_mode","mode":"{mode}"}}"#)
}

/// The desktop's theme changed (`webshell.set_appearance`): pages that follow it switch.
fn control_theme(id: &str) -> String {
    json!({ "fugue": "wt.control", "type": "theme", "id": id }).to_string()
}

/// The page's preferences changed (`webshell.set_prefs`, a page's `setPrefs`, or the desktop's).
fn control_prefs(prefs: &Value) -> String {
    let mut message = json!({ "fugue": "wt.control", "type": "prefs" });
    if let Some(fields) = prefs.as_object() {
        for (k, v) in fields {
            message[k.as_str()] = v.clone();
        }
    }
    message.to_string()
}

fn control_nav() -> String {
    json!({ "fugue": "wt.control", "type": "nav" }).to_string()
}

fn control_exited(code: i32) -> String {
    format!(r#"{{"fugue":"wt.control","type":"exited","code":{code}}}"#)
}

/// The page's `{"type":"ping"}`, sent while it is idle so that a stalled link does not keep
/// saying "connected".
fn is_ping(text: &str) -> bool {
    text.len() <= 64 && serde_json::from_str::<Value>(text).is_ok_and(|v| v.get("type").and_then(Value::as_str) == Some("ping"))
}

fn control_pong() -> String {
    r#"{"fugue":"wt.control","type":"pong"}"#.to_string()
}

fn control_grid_owner() -> String {
    r#"{"fugue":"wt.control","type":"grid_owner"}"#.to_string()
}

/// The size of the snapshot that follows (for a page holding the grid).
fn control_snapshot_size(cols: u16, rows: u16) -> String {
    format!(r#"{{"fugue":"wt.control","type":"snapshot","cols":{cols},"rows":{rows}}}"#)
}

fn control_grid_pin(cols: u16, rows: u16) -> String {
    format!(r#"{{"fugue":"wt.control","type":"grid_pin","cols":{cols},"rows":{rows}}}"#)
}

// MARK: - Requests

/// The path the pages live under: `/t/<tunnel>` behind a relay, empty on a direct connection.
fn mount_prefix(path: &str) -> String {
    if let Some(rest) = path.strip_prefix("/t/") {
        let tunnel = rest.split('/').next().unwrap_or("");
        if !tunnel.is_empty()
            && tunnel
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_' || b == b'.')
        {
            return format!("/t/{tunnel}");
        }
    }
    String::new()
}

fn request_prefix(parts: &axum::http::request::Parts) -> String {
    let path = parts
        .extensions
        .get::<OriginalUri>()
        .map(|u| u.0.path().to_string())
        .unwrap_or_else(|| parts.uri.path().to_string());
    mount_prefix(&path)
}

/// A request a page of this server made, not one another site made with its cookie: the
/// browser's `Origin`, when it sends one, names the host the request went to (the relay keeps
/// `Host`; a proxy in front may set `X-Forwarded-Host`).
fn origin_matches(headers: &HeaderMap) -> Option<bool> {
    let origin = headers.get(header::ORIGIN)?.to_str().ok()?;
    let Some((scheme, rest)) = origin.split_once("://") else {
        return Some(false);
    };
    if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
        return Some(false);
    }
    let origin_host = rest.trim_end_matches('/');
    let default_port = if scheme.eq_ignore_ascii_case("https") { "443" } else { "80" };
    let matches = |host: &str| {
        let host = host.trim();
        host.eq_ignore_ascii_case(origin_host)
            || host.eq_ignore_ascii_case(&format!("{origin_host}:{default_port}"))
    };
    Some(["x-forwarded-host", "host"].iter().any(|name| {
        headers
            .get(*name)
            .and_then(|v| v.to_str().ok())
            .map(|h| matches(h.split(',').next().unwrap_or("")))
            .unwrap_or(false)
    }))
}

fn same_origin(headers: &HeaderMap) -> bool {
    origin_matches(headers).unwrap_or(true)
}

/// A `0` / `1` parameter of a query string (`None` when absent or anything else).
fn query_flag(query: Option<&str>, name: &str) -> Option<bool> {
    query?.split('&').filter_map(|pair| pair.split_once('=')).find(|(k, _)| *k == name).and_then(|(_, v)| match v {
        "1" => Some(true),
        "0" => Some(false),
        _ => None,
    })
}

/// Every value the request's cookies give `name`.
fn cookie_values(headers: &HeaderMap, name: &str) -> Vec<String> {
    headers
        .get_all(header::COOKIE)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|raw| raw.split(';'))
        .filter_map(|pair| {
            let (k, v) = pair.trim().split_once('=')?;
            (k.trim() == name && !v.trim().is_empty()).then(|| v.trim().to_string())
        })
        .collect()
}

/// The cookie a page sets from its own browser's Language setting (the page keeps its settings in
/// the browser, not here): `zh-Hans`, `en` or `system`. The server renders the page's language, so
/// it reads this first.
const LANG_COOKIE: &str = "fugue_wt_lang";

/// The page's language for this request: the browser's own setting (`LANG_COOKIE`), else the
/// preferences' (web, then desktop), else the browser's languages. `true` for Chinese.
fn page_language(prefs: &Value, headers: &HeaderMap) -> bool {
    let own = match cookie_values(headers, LANG_COOKIE).last().map(String::as_str) {
        Some("zh-Hans") => Some(true),
        Some("en") => Some(false),
        Some("system") => Some(wants_chinese(headers)),
        _ => None,
    };
    own.or_else(|| prefs_language(prefs)).unwrap_or_else(|| wants_chinese(headers))
}

fn wants_chinese(headers: &HeaderMap) -> bool {
    headers
        .get(header::ACCEPT_LANGUAGE)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.split(',').next())
        .map(|first| first.trim().to_ascii_lowercase().starts_with("zh"))
        .unwrap_or(false)
}

fn forwarded_https(headers: &HeaderMap) -> bool {
    headers
        .get("x-forwarded-proto")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.split(',').next())
        .is_some_and(|p| p.trim().eq_ignore_ascii_case("https"))
}

#[derive(Debug, Default, Deserialize)]
struct TerminalQuery {
    ticket: Option<String>,
    token: Option<String>,
    #[serde(rename = "viewToken")]
    view_token: Option<String>,
    #[serde(rename = "gridMode")]
    grid_mode: Option<String>,
    pane: Option<String>,
}

pub fn build_web_terminal_router(state: Arc<WebTerminalState>) -> Router {
    Router::new()
        .route("/w", get(permanent_entry))
        .route("/mobile", get(pairing_entry))
        .route("/manifest.json", get(serve_manifest))
        .route("/_assets/{name}", get(serve_asset))
        .route("/s/{block_id}", get(terminal_route))
        .route("/s/{block_id}/", get(terminal_route))
        .route("/s/{block_id}/nav", get(nav_route).post(nav_route).layer(axum::extract::DefaultBodyLimit::max(deck_ui::BODY_MAX)))
        .with_state(state)
        .layer(axum::middleware::from_fn(refuse_same_site))
}

/// Refuses what a page of another origin of this site sent with the Web Shell's cookie (browsers
/// do not keep cookies apart by port: the preview origin, `preview`, is the same site): the API,
/// uploads and every WebSocket, when the browser says (`Sec-Fetch-Site`) the request came from
/// another origin. Navigations still come in (a link opened from Feishu is `cross-site`), and so
/// do requests without the header (older browsers, the CLI and other clients).
pub async fn refuse_same_site(req: Request, next: axum::middleware::Next) -> Response {
    if same_site_refused(req.method(), req.uri().path(), req.headers()) {
        return plain_status(StatusCode::FORBIDDEN);
    }
    next.run(req).await
}

fn same_site_refused(method: &Method, path: &str, headers: &HeaderMap) -> bool {
    let site = headers.get("sec-fetch-site").and_then(|v| v.to_str().ok()).unwrap_or("");
    if !site.eq_ignore_ascii_case("same-site") && !site.eq_ignore_ascii_case("cross-site") {
        return false;
    }
    let upgrade = headers
        .get(header::UPGRADE)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.eq_ignore_ascii_case("websocket"));
    upgrade || (method != Method::GET && method != Method::HEAD) || path.ends_with("/nav")
}

fn security_headers(resp: &mut Response, html: bool, cache: &'static str) {
    let h = resp.headers_mut();
    h.insert(header::CACHE_CONTROL, HeaderValue::from_static(cache));
    h.insert(header::REFERRER_POLICY, HeaderValue::from_static("no-referrer"));
    h.insert(header::X_CONTENT_TYPE_OPTIONS, HeaderValue::from_static("nosniff"));
    h.insert(header::X_FRAME_OPTIONS, HeaderValue::from_static("DENY"));
    let csp = if html {
        "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; \
         img-src 'self' data: blob:; font-src 'self' data:; connect-src 'self' ws: wss:; \
         frame-src 'self' http: https:; object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'"
    } else {
        "default-src 'none'; frame-ancestors 'none'"
    };
    h.insert(header::CONTENT_SECURITY_POLICY, HeaderValue::from_static(csp));
}

fn html_response(status: StatusCode, html: String) -> Response {
    let mut resp = (status, [(header::CONTENT_TYPE, "text/html; charset=utf-8")], html).into_response();
    security_headers(&mut resp, true, "no-store");
    resp
}

/// The terminal page, compressed for a browser that takes it: it is asked for again at every load
/// (`no-store`), and on a phone's network its transfer was most of the wait for the first list.
fn page_response(html: String, headers: &HeaderMap) -> Response {
    let (body, gzipped) = gzip_body(html.into_bytes(), accepts_gzip(headers));
    let mut resp = ([(header::CONTENT_TYPE, "text/html; charset=utf-8")], body).into_response();
    if gzipped {
        resp.headers_mut().insert(header::CONTENT_ENCODING, HeaderValue::from_static("gzip"));
    }
    resp.headers_mut().insert(header::VARY, HeaderValue::from_static("Accept-Encoding"));
    security_headers(&mut resp, true, "no-store");
    resp
}

fn redirect(location: &str, cookie: Option<String>) -> Response {
    let mut resp = StatusCode::FOUND.into_response();
    if let Ok(v) = HeaderValue::from_str(location) {
        resp.headers_mut().insert(header::LOCATION, v);
    }
    if let Some(cookie) = cookie.and_then(|c| HeaderValue::from_str(&c).ok()) {
        resp.headers_mut().insert(header::SET_COOKIE, cookie);
    }
    security_headers(&mut resp, false, "no-store");
    resp
}

fn plain_status(status: StatusCode) -> Response {
    let mut resp = (status, status.canonical_reason().unwrap_or("Error").to_string()).into_response();
    security_headers(&mut resp, false, "no-store");
    resp
}

/// What an error page says, in the visitor's language.
#[derive(Clone, Copy)]
enum ErrorPage {
    WebShellInvalid,
    PairingInvalid,
    FeishuLinkExpired,
    FeishuTicketUsed,
    TerminalClosed,
}

impl ErrorPage {
    fn texts(self, zh: bool) -> (&'static str, &'static str) {
        match (self, zh) {
            (ErrorPage::WebShellInvalid, false) => (
                "Web Shell Link Invalid or Disabled",
                "Enable Web Shell in Fugue Settings or copy the latest permanent URL.",
            ),
            (ErrorPage::WebShellInvalid, true) => (
                "Web Shell 链接无效或已关闭",
                "请在 Fugue 设置中开启 Web Shell，或复制最新的永久访问链接。",
            ),
            (ErrorPage::PairingInvalid, false) => (
                "Pairing Link Invalid",
                "The server's token has changed. Scan the QR code in Fugue Server's menu or in Settings again.",
            ),
            (ErrorPage::PairingInvalid, true) => (
                "配对链接无效",
                "服务器的令牌已更换，请重新扫描 Fugue Server 菜单或设置里的二维码。",
            ),
            (ErrorPage::FeishuLinkExpired, false) => (
                "Web Terminal Link Invalid or Expired",
                "Please return to the Feishu session card and click \"Web Terminal\" to open a fresh link.",
            ),
            (ErrorPage::FeishuLinkExpired, true) => (
                "网页终端链接无效或已过期",
                "请返回飞书会话卡片，重新点击「网页终端」打开最新链接。",
            ),
            (ErrorPage::FeishuTicketUsed, false) => (
                "Web Terminal Link Invalid or Already Used",
                "To prevent forwarded cards from leaking access, each ticket can only be opened once. Reopen \"Web Terminal\" from Feishu.",
            ),
            (ErrorPage::FeishuTicketUsed, true) => (
                "网页终端链接无效或已被使用",
                "为防止卡片转发泄密，该链接门票仅限首次打开有效。请返回飞书重新点击「网页终端」。",
            ),
            (ErrorPage::TerminalClosed, false) => (
                "Terminal Window Closed",
                "The corresponding Fugue terminal window has exited or closed.",
            ),
            (ErrorPage::TerminalClosed, true) => ("终端窗口已关闭", "对应的 Fugue 终端窗口已结束或关闭。"),
        }
    }
}

fn error_page(status: StatusCode, page: ErrorPage, headers: &HeaderMap) -> Response {
    let zh = wants_chinese(headers);
    let (title, detail) = page.texts(zh);
    html_response(status, render_error_page(status.as_u16(), title, detail, zh))
}

fn render_error_page(status: u16, title: &str, detail: &str, zh: bool) -> String {
    let (title, detail) = (escape_html(title), escape_html(detail));
    let lang = if zh { "zh-CN" } else { "en" };
    format!(
        r#"<!doctype html>
<html lang="{lang}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{title}</title>
<link rel="icon" type="image/png" href="{FAVICON_DATA_URI}">
<style>
html,body{{height:100%;margin:0;background:#1a1b26;color:#c0caf5;font:14px/1.6 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}}
body{{display:grid;place-items:center;padding:24px;box-sizing:border-box}}
.card{{max-width:420px;padding:20px 22px;border-radius:12px;background:#24283b;border:1px solid rgba(247,118,142,0.35);text-align:center}}
h1{{margin:0 0 8px;font-size:16px;color:#f7768e}}
p{{margin:0;color:#a9b1d6;font-size:13px}}
.code{{display:inline-block;margin-bottom:8px;padding:2px 8px;border-radius:4px;background:rgba(247,118,142,0.14);color:#f7768e;font:12px monospace}}
</style>
</head>
<body>
<div class="card">
  <div class="code">HTTP {status}</div>
  <h1>{title}</h1>
  <p>{detail}</p>
</div>
</body>
</html>"#
    )
}

/// `GET /w?token=<permanent>[&pane=<id>]`: the permanent Web Shell link.
async fn permanent_entry(
    State(state): State<Arc<WebTerminalState>>,
    Query(q): Query<TerminalQuery>,
    OriginalUri(uri): OriginalUri,
    headers: HeaderMap,
) -> Response {
    let key = state.active_permanent_token();
    owner_entry(&state, key, &q, &uri, &headers)
        .unwrap_or_else(|| error_page(StatusCode::FORBIDDEN, ErrorPage::WebShellInvalid, &headers))
}

/// `GET /mobile?token=<server token>`: the pairing link.
async fn pairing_entry(
    State(state): State<Arc<WebTerminalState>>,
    Query(q): Query<TerminalQuery>,
    OriginalUri(uri): OriginalUri,
    headers: HeaderMap,
) -> Response {
    let key = Some(state.server_token.read().clone());
    owner_entry(&state, key, &q, &uri, &headers)
        .unwrap_or_else(|| error_page(StatusCode::UNAUTHORIZED, ErrorPage::PairingInvalid, &headers))
}

/// Opens a terminal's page for who holds a link with `key` in it, or a session from an earlier
/// visit; `None` for anyone else.
fn owner_entry(
    state: &Arc<WebTerminalState>,
    key: Option<String>,
    q: &TerminalQuery,
    uri: &axum::http::Uri,
    headers: &HeaderMap,
) -> Option<Response> {
    let prefix = mount_prefix(uri.path());
    let existing = cookie_values(headers, web_shell::COOKIE_NAME)
        .into_iter()
        .find(|t| state.live_permanent_session(t).is_some());
    let given = q.token.as_deref().unwrap_or_default();
    let key = key.filter(|k| !given.is_empty() && web_shell::constant_time_eq(given, k));
    let session = state.issue_or_reuse_permanent_session(existing.as_deref(), key)?;
    let target = q
        .pane
        .as_deref()
        .and_then(|p| remote::sync_scope(true, || state.resolve_block(p)))
        .filter(|b| b.exited.is_none())
        .map(|b| b.block_id)
        .or_else(|| state.default_block())
        // Nothing open (the Mac app is closed and every terminal was closed): start one.
        .or_else(|| state.bridge.create_session(None).ok().map(|b| b.block_id));
    let Some(target) = target else {
        return Some(error_page(StatusCode::SERVICE_UNAVAILABLE, ErrorPage::TerminalClosed, headers));
    };
    let secure = if forwarded_https(headers) { "; Secure" } else { "" };
    let path = if prefix.is_empty() { "/".to_string() } else { prefix.clone() };
    let cookie = format!(
        "{}={session}; HttpOnly; SameSite=Lax{secure}; Path={path}; Max-Age={}",
        web_shell::COOKIE_NAME,
        web_shell::SESSION_LIFETIME_SECS
    );
    let address = format!("{prefix}/s/{}", page_id(&target));
    // A link with its token in it is left for the terminal's own address, so the token is in
    // neither the address bar nor the history.
    let grant = if q.token.is_none() { state.workspace_session(&session) } else { None };
    let block = grant.is_some().then(|| remote::sync_scope(true, || state.resolve_block(&target))).flatten();
    let (Some(grant), Some(block)) = (grant, block) else {
        return Some(redirect(&address, Some(cookie)));
    };
    let mut resp = page_for(state, &grant, &block, headers, &prefix, Some(&address));
    if let Ok(v) = HeaderValue::from_str(&cookie) {
        resp.headers_mut().insert(header::SET_COOKIE, v);
    }
    Some(resp)
}

async fn serve_manifest(OriginalUri(uri): OriginalUri) -> Response {
    let prefix = mount_prefix(uri.path());
    let manifest = json!({
        "name": "Fugue Web Shell",
        "short_name": "Fugue",
        "start_url": format!("{prefix}/w"),
        "scope": if prefix.is_empty() { "/".to_string() } else { format!("{prefix}/") },
        "display": "standalone",
        "background_color": "#14161a",
        "theme_color": "#14161a",
        "icons": [
            { "src": format!("{prefix}/_assets/fugue-192.png"), "sizes": "192x192", "type": "image/png", "purpose": "any" },
            { "src": format!("{prefix}/_assets/fugue-512.png"), "sizes": "512x512", "type": "image/png", "purpose": "any" },
            { "src": format!("{prefix}/_assets/fugue-maskable-512.png"), "sizes": "512x512", "type": "image/png", "purpose": "maskable" },
        ],
    });
    let mut resp = (
        [(header::CONTENT_TYPE, "application/manifest+json; charset=utf-8")],
        manifest.to_string(),
    )
        .into_response();
    security_headers(&mut resp, false, "no-cache");
    resp
}

/// How a page was let in, and with which session.
struct PageAuth {
    session: Grant,
    by_cookie: bool,
    /// A Feishu session cookie to set (a ticket was just redeemed).
    new_feishu_cookie: Option<String>,
}

enum AuthOutcome {
    Ok(PageAuth),
    TicketPeeked,
    Denied(Response),
}

fn authorize_page(
    state: &WebTerminalState,
    block_id: &str,
    q: &TerminalQuery,
    headers: &HeaderMap,
    head_only: bool,
    upgrade: bool,
) -> AuthOutcome {
    if let Some(ticket) = q.ticket.as_deref().filter(|t| !t.is_empty()) {
        if upgrade {
            return AuthOutcome::Denied(plain_status(StatusCode::FORBIDDEN));
        }
        if head_only {
            return match state.peek_ticket(ticket, block_id) {
                Some(_) => AuthOutcome::TicketPeeked,
                None => AuthOutcome::Denied(error_page(StatusCode::FORBIDDEN, ErrorPage::FeishuLinkExpired, headers)),
            };
        }
        return match state.redeem_ticket(ticket, block_id) {
            Some(session) => {
                let new_feishu_cookie = (!session.permanent).then(|| session.token.clone());
                AuthOutcome::Ok(PageAuth { session, by_cookie: false, new_feishu_cookie })
            }
            None => AuthOutcome::Denied(error_page(StatusCode::FORBIDDEN, ErrorPage::FeishuTicketUsed, headers)),
        };
    }
    if let Some(session) = q
        .token
        .as_deref()
        .and_then(|t| state.validate_session(t, block_id, true))
    {
        return AuthOutcome::Ok(PageAuth { session, by_cookie: false, new_feishu_cookie: None });
    }
    if let Some(session) = q
        .view_token
        .as_deref()
        .and_then(|t| state.validate_session(t, block_id, false))
    {
        let session = Grant { writable: false, ..session };
        return AuthOutcome::Ok(PageAuth { session, by_cookie: false, new_feishu_cookie: None });
    }
    for name in [FEISHU_COOKIE, web_shell::COOKIE_NAME] {
        for value in cookie_values(headers, name) {
            if let Some(session) = state.validate_session(&value, block_id, false) {
                return AuthOutcome::Ok(PageAuth { session, by_cookie: true, new_feishu_cookie: None });
            }
        }
    }
    if upgrade {
        return AuthOutcome::Denied(plain_status(StatusCode::FORBIDDEN));
    }
    // A browser that came in through a permanent link, after the link was reset or Web Shell
    // was turned off: Feishu has nothing to do with it.
    let page = if cookie_values(headers, web_shell::COOKIE_NAME).is_empty() {
        ErrorPage::FeishuLinkExpired
    } else {
        ErrorPage::WebShellInvalid
    };
    AuthOutcome::Denied(error_page(StatusCode::FORBIDDEN, page, headers))
}

/// The page showing `block`, for `session`. `address`: the terminal's own address, for a page
/// answered at another (`/w`).
fn page_for(
    state: &Arc<WebTerminalState>,
    session: &Grant,
    block: &BlockSnapshot,
    headers: &HeaderMap,
    prefix: &str,
    address: Option<&str>,
) -> Response {
    let writable = session.writable;
    let ws_query = format!(
        "?{}={}",
        if writable { "token" } else { "viewToken" },
        session.token
    );
    let nav_token = (writable && session.workspace).then(|| session.token.clone());
    // What the page's own first `/nav` would answer, so its list shows with the page instead of a
    // round trip after it; the preferences are in the page already.
    let first_tree = nav_token.is_some().then(|| {
        let generated = state.prefers_generated_titles();
        let mut tree = page_tree(state, session, &block.block_id, generated);
        if let Some(fields) = tree.as_object_mut() {
            fields.remove("prefs");
        }
        json!({ "generated": generated, "tree": tree })
    });
    let appearance = state.web_shell.read().appearance.clone();
    let prefs = state.web_prefs();
    let html = render_terminal_page(&PageParams {
        title: block.label.clone().filter(|l| !l.is_empty()).unwrap_or_else(|| block.title.clone()),
        writable,
        mobile_mode: state.mobile_mode(&block.block_id),
        ws_query: &ws_query,
        nav_token: nav_token.as_deref(),
        permanent: session.permanent,
        prefix,
        zh: page_language(&prefs, headers),
        appearance: appearance.as_ref(),
        prefs: &prefs,
        first_tree: first_tree.as_ref(),
        address,
    });
    page_response(html, headers)
}

/// `GET /s/<block>`: the page, or its WebSocket.
async fn terminal_route(
    State(state): State<Arc<WebTerminalState>>,
    Path(params): Path<HashMap<String, String>>,
    Query(q): Query<TerminalQuery>,
    req: Request,
) -> Response {
    let (mut parts, _body) = req.into_parts();
    let headers = parts.headers.clone();
    let prefix = request_prefix(&parts);
    let head_only = parts.method == Method::HEAD;
    let upgrade = headers
        .get(header::UPGRADE)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.eq_ignore_ascii_case("websocket"));
    let raw_block = params.get("block_id").cloned().unwrap_or_default();
    // A remote terminal is looked up once the session is known to be an owner's (`remote`).
    let remote_raw = remote::is_remote_id(&raw_block);
    let block = if remote_raw { None } else { state.resolve_block(&raw_block) };
    // A ticket or session names the server's id; a missing block still has to be told apart.
    let block_id = block
        .as_ref()
        .map(|b| b.block_id.clone())
        .unwrap_or_else(|| format!("block:{}", raw_block.trim_start_matches("block:").to_uppercase()));

    let auth = match authorize_page(&state, &block_id, &q, &headers, head_only, upgrade) {
        AuthOutcome::Ok(auth) => auth,
        AuthOutcome::TicketPeeked => {
            return if block.is_some() {
                html_response(StatusCode::OK, String::new())
            } else {
                error_page(StatusCode::GONE, ErrorPage::TerminalClosed, &headers)
            };
        }
        AuthOutcome::Denied(resp) => return resp,
    };
    let remote_ok = remote::owner(&auth.session);
    let block = if remote_raw && remote_ok { remote::sync_scope(true, || state.resolve_block(&raw_block)) } else { block };

    if upgrade {
        // Browsers attach cookies to a WebSocket any site opens: one let in by its cookie must
        // say where it comes from, and it must be here.
        match origin_matches(&headers) {
            Some(false) => return plain_status(StatusCode::FORBIDDEN),
            None if auth.by_cookie => return plain_status(StatusCode::FORBIDDEN),
            _ => {}
        }
        // An owner page shows a pane whose program has exited as the app does ("Exited N" over
        // its last screen, told `exited`); a Feishu page of one is told the terminal is gone.
        let Some(block) = block.filter(|b| b.exited.is_none() || auth.session.workspace) else {
            return plain_status(StatusCode::GONE);
        };
        let ws = match WebSocketUpgrade::from_request_parts(&mut parts, &()).await {
            Ok(ws) => ws,
            Err(rejection) => return rejection.into_response(),
        };
        let mode = match q.grid_mode.as_deref() {
            Some("owner") => GridMode::Owner,
            Some("follow") => GridMode::Follow,
            _ => GridMode::Auto,
        };
        let session = auth.session;
        return ws.on_upgrade(move |socket| remote::scope(remote_ok, run_terminal_socket(socket, state, block.block_id, session, mode)));
    }

    // A terminal whose program exited is still a page (its output, read-only); one that was
    // closed is gone.
    let Some(block) = block else {
        if auth.session.permanent {
            return redirect(&format!("{prefix}/w"), None);
        }
        return error_page(StatusCode::GONE, ErrorPage::TerminalClosed, &headers);
    };

    let mut resp = page_for(&state, &auth.session, &block, &headers, &prefix, None);
    if let Some(token) = auth.new_feishu_cookie {
        let secure = if forwarded_https(&headers) { "; Secure" } else { "" };
        let cookie = format!("{FEISHU_COOKIE}={token}; HttpOnly; SameSite=Lax{secure}; Path={prefix}/");
        if let Ok(v) = HeaderValue::from_str(&cookie) {
            resp.headers_mut().insert(header::SET_COOKIE, v);
        }
    }
    resp
}

// MARK: - The page

struct PageParams<'a> {
    title: String,
    writable: bool,
    mobile_mode: &'static str,
    ws_query: &'a str,
    nav_token: Option<&'a str>,
    permanent: bool,
    prefix: &'a str,
    zh: bool,
    appearance: Option<&'a WebShellAppearance>,
    /// The page's preferences (`web_prefs`).
    prefs: &'a Value,
    /// The tree an owner page starts from: `{generated, tree}`, `generated` the titles it was
    /// made with (a browser set the other way asks for its own).
    first_tree: Option<&'a Value>,
    /// The address the page goes on under, when it was asked for at another.
    address: Option<&'a str>,
}

/// The error pages' icon: the Fugue app icon (Twilight, as those pages are dark), 32 px, inline
/// because those pages may be served where `_assets` is not reachable.
const FAVICON_DATA_URI: &str = concat!("data:image/png;base64,", include_str!("../assets/favicon-32.b64"));

struct Asset {
    name: &'static str,
    content_type: &'static str,
    integrity: &'static str,
    etag: &'static str,
    gz: &'static [u8],
}

macro_rules! web_asset {
    ($name:literal, $ty:literal, $sri:literal, $etag:literal) => {
        Asset {
            name: $name,
            content_type: $ty,
            integrity: $sri,
            etag: $etag,
            gz: include_bytes!(concat!("../../../../shared/resources/WebTerminalAssets/", $name, ".gz")),
        }
    };
}

/// The page's bundled assets (`shared/resources/WebTerminalAssets`), with the integrity hashes the page names.
static ASSETS: &[Asset] = &[
    web_asset!("xterm.min.css", "text/css; charset=utf-8", "sha384-tStR1zLfWgsiXCF3IgfB3lBa8KmBe/lG287CL9WCeKgQYcp1bjb4/+mwN6oti4Co", "\"xterm-css-5.5.0\""),
    web_asset!("xterm.min.js", "application/javascript; charset=utf-8", "sha384-J4qzUjBl1FxyLsl/kQPQIOeINsmp17OHYXDOMpMxlKX53ZfYsL+aWHpgArvOuof9", "\"xterm-js-5.5.0\""),
    web_asset!("addon-fit.min.js", "application/javascript; charset=utf-8", "sha384-XGqKrV8Jrukp1NITJbOEHwg01tNkuXr6uB6YEj69ebpYU3v7FvoGgEg23C1Gcehk", "\"xterm-fit-0.10.0\""),
    web_asset!("addon-web-links.min.js", "application/javascript; charset=utf-8", "sha384-S1biLeI8L/bFduIVvCxbn/l4EtaG4nTqQjGF7qCYTbsGXGFe8KgIKXtw4+UWxprv", "\"xterm-weblinks-0.11.0\""),
    web_asset!("addon-unicode11.min.js", "application/javascript; charset=utf-8", "sha384-ehPNtYMGsNR0D1D+wbENM9EGGpCtHqf7ZRGzp/jbVfiutFchCdDErbpnwTF2KlOT", "\"xterm-unicode11-0.8.0\""),
    web_asset!("addon-webgl.min.js", "application/javascript; charset=utf-8", "sha384-suTk5GfzCaPxAJRzhqzQQvM81UskMll+stLgqXpay997ORTnMRm1IAJi143VfhXU", "\"xterm-webgl-0.18.0\""),
    web_asset!("addon-canvas.min.js", "application/javascript; charset=utf-8", "sha384-IveLZq8irhA8lKtR5dcxuwFbTZ7/BS8WipvgpGYiNzsIJ9aEwIFfEApSl8lzLE82", "\"xterm-canvas-0.7.0\""),    // Loaded by the page on its first ⌘F.
    web_asset!("addon-search.min.js", "application/javascript; charset=utf-8", "sha384-86LmRYuuZvNbzjJ7gcFKXZcXi8YHqiuLVAz9ichptrEx0IfWHcH7XRjQWA7K1Q5c", "\"xterm-search-0.15.0\""),
];

static TEMPLATE_GZ: &[u8] = include_bytes!("../../../../shared/resources/WebTerminalAssets/index.html.gz");

/// The command palette the page loads on first use (`apps/web/palette.js`, built by
/// `scripts/build-web-shell.sh`). It changes with every edit, so its SRI and ETag are computed
/// from its bytes rather than written down.
const PALETTE_NAME: &str = "fugue-palette.js";
static PALETTE_GZ: &[u8] = include_bytes!("../../../../shared/resources/WebTerminalAssets/fugue-palette.js.gz");

/// An asset whose SRI and ETag are computed from its bytes: the palette, the sounds and the page's
/// parts.
struct HashedAsset {
    plain: Vec<u8>,
    integrity: String,
    etag: String,
}

impl HashedAsset {
    fn new(plain: Vec<u8>) -> Self {
        use base64::Engine;
        use sha2::{Digest, Sha256, Sha384};
        let integrity = format!("sha384-{}", base64::engine::general_purpose::STANDARD.encode(Sha384::digest(&plain)));
        let etag = format!("\"palette-{}\"", &web_shell::hex(&Sha256::digest(&plain))[..16]);
        Self { plain, integrity, etag }
    }
}

fn builtin_palette() -> &'static HashedAsset {
    static PALETTE: OnceLock<HashedAsset> = OnceLock::new();
    PALETTE.get_or_init(|| HashedAsset::new(gunzip(PALETTE_GZ).unwrap_or_default()))
}

/// The activity sounds the page plays (the app's, `scripts/web-sounds.py`), fetched with their
/// SRI the first time a sound plays. Changes only when the sounds do; hashed like the palette.
const SOUNDS_NAME: &str = "fugue-sounds.bin";
static SOUNDS_GZ: &[u8] = include_bytes!("../../../../shared/resources/WebTerminalAssets/fugue-sounds.bin.gz");

fn builtin_sounds() -> &'static HashedAsset {
    static SOUNDS: OnceLock<HashedAsset> = OnceLock::new();
    SOUNDS.get_or_init(|| HashedAsset::new(gunzip(SOUNDS_GZ).unwrap_or_default()))
}

/// Debug builds only: with `FUGUE_DEBUG_WEB_SHELL_PAGE` set, `palette.js` from the same folder
/// as that page, read on every request (comments included).
#[cfg(debug_assertions)]
fn debug_palette() -> Option<HashedAsset> {
    let page = std::env::var_os("FUGUE_DEBUG_WEB_SHELL_PAGE").filter(|p| !p.is_empty())?;
    let path = std::path::Path::new(&page).with_file_name("palette.js");
    match std::fs::read(&path) {
        Ok(raw) => Some(HashedAsset::new(raw)),
        Err(error) => {
            tracing::warn!(?path, %error, "palette.js beside FUGUE_DEBUG_WEB_SHELL_PAGE unreadable; serving the built-in one");
            None
        }
    }
}

/// The palette's SRI, as the page asks for it.
fn palette_integrity() -> String {
    #[cfg(debug_assertions)]
    if let Some(palette) = debug_palette() {
        return palette.integrity;
    }
    builtin_palette().integrity.clone()
}

/// `GET /_assets/fugue-palette.js?v=<version>`: a page names the palette it wants (`asset_version`
/// of its SRI), and that one never changes, so the browser keeps it and a load asks for nothing.
/// Any other address is revalidated by its ETag on every use (`no-cache`), so a page after an
/// upgrade never runs an older palette.
fn serve_palette(headers: &HeaderMap, query: Option<&str>) -> Response {
    #[cfg(debug_assertions)]
    let debug = debug_palette();
    #[cfg(not(debug_assertions))]
    let debug: Option<HashedAsset> = None;
    let (palette, gz): (&HashedAsset, Option<&'static [u8]>) = match &debug {
        Some(palette) => (palette, None),
        None => (builtin_palette(), Some(PALETTE_GZ)),
    };
    serve_hashed(headers, query, palette, gz, "application/javascript; charset=utf-8")
}

/// The version an asset is asked for by: its SRI's letters and digits, as the page takes them.
fn asset_version(integrity: &str) -> String {
    integrity.chars().filter(char::is_ascii_alphanumeric).collect()
}

/// A page asset whose ETag is its hash (the palette, the sounds), revalidated on every use unless
/// asked for by its version.
fn serve_hashed(
    headers: &HeaderMap,
    query: Option<&str>,
    palette: &HashedAsset,
    gz: Option<&'static [u8]>,
    content_type: &'static str,
) -> Response {
    let not_modified = headers
        .get(header::IF_NONE_MATCH)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.split(',').any(|t| t.trim() == palette.etag));
    let mut resp = if not_modified {
        StatusCode::NOT_MODIFIED.into_response()
    } else if let (true, Some(gz)) = (accepts_gzip(headers), gz) {
        let mut resp = Response::new(Body::from(gz));
        resp.headers_mut().insert(header::CONTENT_ENCODING, HeaderValue::from_static("gzip"));
        resp
    } else {
        Response::new(Body::from(palette.plain.clone()))
    };
    let h = resp.headers_mut();
    h.insert(header::CONTENT_TYPE, HeaderValue::from_static(content_type));
    if let Ok(etag) = HeaderValue::from_str(&palette.etag) {
        h.insert(header::ETAG, etag);
    }
    h.insert(header::VARY, HeaderValue::from_static("Accept-Encoding"));
    let asked = query.and_then(|q| q.split('&').find_map(|pair| pair.strip_prefix("v=")));
    let own = asked.is_some_and(|v| v == asset_version(&palette.integrity));
    security_headers(&mut resp, false, if own { IMMUTABLE } else { "no-cache" });
    resp
}

/// For an address whose bytes never change.
const IMMUTABLE: &str = "public, max-age=31536000, immutable";

fn accepts_gzip(headers: &HeaderMap) -> bool {
    let accepted = headers.get(header::ACCEPT_ENCODING).and_then(|v| v.to_str().ok());
    accepted.is_some_and(|v| v.to_ascii_lowercase().contains("gzip"))
}

fn gunzip(bytes: &[u8]) -> Option<Vec<u8>> {
    use std::io::Read;
    let mut out = Vec::new();
    flate2::read::GzDecoder::new(bytes).read_to_end(&mut out).ok()?;
    Some(out)
}

fn integrity(name: &str) -> &'static str {
    ASSETS.iter().find(|a| a.name == name).map(|a| a.integrity).unwrap_or("")
}

const PLACEHOLDERS: &[&str] = &[
    "__LANG__",
    "__TITLE__",
    "__FAVICON__",
    "__ASSET_BASE__",
    "__SRI_XTERM_CSS__",
    "__SRI_XTERM_JS__",
    "__SRI_ADDON_FIT__",
    "__SRI_ADDON_WEB_LINKS__",
    "__SRI_ADDON_UNICODE11__",
    "__SRI_ADDON_WEBGL__",
    "__SRI_ADDON_CANVAS__",
    "__SRI_ADDON_SEARCH__",
    "__SRI_PALETTE__",
    "__SRI_SOUNDS__",
    "__PREFS_JSON__",
    "__MOBILE_MODE__",
    "__I18N_JSON__",
    "__THEMES_JSON__",
    "__DESKTOP_THEME_ID__",
    "__HAS_TOKEN__",
    "__WS_QUERY__",
    "__NAV_TOKEN__",
    "__TREE_JSON__",
];

enum Segment {
    Literal(String),
    Placeholder(&'static str),
}

/// The page template cut at its placeholders once, so substituted values (a terminal title
/// holding `__NAV_TOKEN__`) are never scanned again.
fn template_segments() -> &'static [Segment] {
    &page_template().0
}

/// The parts of the page the browser keeps (`parts`), by the names the page asks for.
fn page_parts() -> &'static [parts::PagePart] {
    &page_template().1
}

fn page_template() -> &'static (Vec<Segment>, Vec<parts::PagePart>) {
    static TEMPLATE: OnceLock<(Vec<Segment>, Vec<parts::PagePart>)> = OnceLock::new();
    TEMPLATE.get_or_init(|| {
        let raw = gunzip(TEMPLATE_GZ)
            .and_then(|b| String::from_utf8(b).ok())
            .unwrap_or_else(|| "<!DOCTYPE html><html><body><p>Web Terminal assets unavailable.</p></body></html>".into());
        let (page, parts) = parts::take(&raw);
        (split_template(&page), parts)
    })
}

fn split_template(raw: &str) -> Vec<Segment> {
    let mut segments = Vec::new();
    let mut rest = raw;
    loop {
        let next = PLACEHOLDERS
            .iter()
            .filter_map(|p| rest.find(p).map(|i| (i, *p)))
            .min_by_key(|(i, _)| *i);
        match next {
            Some((i, p)) => {
                if i > 0 {
                    segments.push(Segment::Literal(rest[..i].to_string()));
                }
                segments.push(Segment::Placeholder(p));
                rest = &rest[i + p.len()..];
            }
            None => {
                segments.push(Segment::Literal(rest.to_string()));
                break;
            }
        }
    }
    segments
}

/// Debug builds only: with `FUGUE_DEBUG_WEB_SHELL_PAGE` naming a file (the page's source,
/// `apps/web/index.html`), the page is read from it on every request, so an edit shows
/// on reload without rebuilding the server. Release builds never read the variable.
#[cfg(debug_assertions)]
fn debug_page_segments() -> Option<Vec<Segment>> {
    let path = std::env::var_os("FUGUE_DEBUG_WEB_SHELL_PAGE").filter(|p| !p.is_empty())?;
    match std::fs::read_to_string(&path) {
        Ok(raw) => Some(split_template(&raw)),
        Err(error) => {
            tracing::warn!(?path, %error, "FUGUE_DEBUG_WEB_SHELL_PAGE unreadable; serving the built-in page");
            None
        }
    }
}

fn escape_html(text: &str) -> String {
    text.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}

/// JSON fit for an inline `<script>`: nothing in it can close the script or break a line.
fn escape_for_inline_script(json: &str) -> String {
    json.replace('<', "\\u003c")
        .replace('>', "\\u003e")
        .replace('&', "\\u0026")
        .replace('\u{2028}', "\\u2028")
        .replace('\u{2029}', "\\u2029")
}

fn js_string(value: Option<&str>) -> String {
    match value.filter(|v| !v.is_empty()) {
        Some(v) => escape_for_inline_script(&serde_json::to_string(v).unwrap_or_else(|_| "\"\"".into())),
        None => "\"\"".to_string(),
    }
}

fn i18n_json(zh: bool, permanent: bool) -> String {
    let (base, extra) = if zh {
        (web_terminal_i18n::ZH, web_terminal_i18n::ZH_PERMANENT)
    } else {
        (web_terminal_i18n::EN, web_terminal_i18n::EN_PERMANENT)
    };
    let mut map: std::collections::BTreeMap<&str, &str> = base.iter().copied().collect();
    if permanent {
        map.extend(extra.iter().copied());
    }
    escape_for_inline_script(&serde_json::to_string(&map).unwrap_or_else(|_| "{}".into()))
}

/// The app's theme catalog (`WebShellThemeCatalog.themesPayload`), escaped for the page.
fn builtin_themes_json() -> &'static str {
    static THEMES: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    THEMES.get_or_init(|| escape_for_inline_script(include_str!("../assets/web-themes.json").trim()))
}

fn render_terminal_page(p: &PageParams) -> String {
    let asset_base = escape_html(&format!("{}/_assets", p.prefix));
    // The app's theme catalog as the app last handed it over, else the copy the server ships
    // (WebShellServerAssetsTests keeps it equal to the app's), so a server the app never attached
    // to still offers every theme.
    let themes = match p.appearance.map(|a| &a.themes).and_then(Value::as_array).filter(|t| !t.is_empty()) {
        Some(list) => escape_for_inline_script(&Value::Array(list.clone()).to_string()),
        None => builtin_themes_json().to_string(),
    };
    let theme_id = p
        .appearance
        .map(|a| a.desktop_theme_id.as_str())
        .filter(|id| !id.is_empty())
        .unwrap_or("merino-dark");
    #[cfg(debug_assertions)]
    let debug_segments = debug_page_segments();
    #[cfg(debug_assertions)]
    let segments: &[Segment] = debug_segments.as_deref().unwrap_or_else(|| template_segments());
    #[cfg(not(debug_assertions))]
    let segments = template_segments();
    let mut out = String::with_capacity(TEMPLATE_GZ.len() * 5);
    for segment in segments {
        match segment {
            Segment::Literal(text) => out.push_str(text),
            Segment::Placeholder(name) => out.push_str(&match *name {
                "__LANG__" => (if p.zh { "zh-CN" } else { "en" }).to_string(),
                "__TITLE__" => escape_html(&p.title),
                "__FAVICON__" => format!("{asset_base}/favicon.svg"),
                "__ASSET_BASE__" => asset_base.clone(),
                "__SRI_XTERM_CSS__" => integrity("xterm.min.css").to_string(),
                "__SRI_XTERM_JS__" => integrity("xterm.min.js").to_string(),
                "__SRI_ADDON_FIT__" => integrity("addon-fit.min.js").to_string(),
                "__SRI_ADDON_WEB_LINKS__" => integrity("addon-web-links.min.js").to_string(),
                "__SRI_ADDON_UNICODE11__" => integrity("addon-unicode11.min.js").to_string(),
                "__SRI_ADDON_WEBGL__" => integrity("addon-webgl.min.js").to_string(),
                "__SRI_ADDON_CANVAS__" => integrity("addon-canvas.min.js").to_string(),
                "__SRI_ADDON_SEARCH__" => integrity("addon-search.min.js").to_string(),
                "__SRI_PALETTE__" => palette_integrity(),
                "__SRI_SOUNDS__" => builtin_sounds().integrity.clone(),
                "__PREFS_JSON__" => escape_for_inline_script(&p.prefs.to_string()),
                "__MOBILE_MODE__" => p.mobile_mode.to_string(),
                "__I18N_JSON__" => i18n_json(p.zh, p.permanent),
                "__THEMES_JSON__" => themes.clone(),
                "__DESKTOP_THEME_ID__" => js_string(Some(theme_id)),
                "__HAS_TOKEN__" => p.writable.to_string(),
                "__WS_QUERY__" => js_string(Some(p.ws_query)),
                "__NAV_TOKEN__" => js_string(p.nav_token),
                "__TREE_JSON__" => p.first_tree.map_or_else(|| "null".into(), |t| escape_for_inline_script(&t.to_string())),
                _ => String::new(),
            }),
        }
    }
    // Before anything reads the address (the page's terminal is named in it).
    if let (Some(address), Some(i)) = (p.address, out.find("<head>")) {
        let script = format!("<script>history.replaceState(null,\"\",{});</script>", js_string(Some(address)));
        out.insert_str(i + "<head>".len(), &script);
    }
    let manifest = escape_html(&format!("{}/manifest.json", p.prefix));
    if let Some(i) = out.find("</head>") {
        out.insert_str(
            i,
            &format!(
                "<link rel=\"manifest\" href=\"{manifest}\"><meta name=\"apple-mobile-web-app-capable\" content=\"yes\"><meta name=\"apple-mobile-web-app-title\" content=\"Fugue\">"
            ),
        );
    }
    out
}

async fn serve_asset(Path(params): Path<HashMap<String, String>>, RawQuery(query): RawQuery, headers: HeaderMap) -> Response {
    let name = params.get("name").map(String::as_str).unwrap_or("");
    if let Some(stem) = name.strip_prefix("icon-").and_then(|n| n.strip_suffix(".png")) {
        // The app's tile for the glyph (or program) named, light or dark (icons.rs).
        let (id, dark) = match (stem.strip_suffix("-d"), stem.strip_suffix("-l")) {
            (Some(id), _) => (id, true),
            (None, Some(id)) => (id, false),
            _ => (stem, false),
        };
        let svg = icons::tile_svg(id, dark);
        let mut resp = ([(header::CONTENT_TYPE, "image/svg+xml")], svg).into_response();
        security_headers(&mut resp, false, "public, max-age=86400");
        return resp;
    }
    if let Some(id) = name.strip_prefix("hdr-").and_then(|n| n.strip_suffix(".svg")) {
        // The pane header's glyph, a mask the page tints (icons.rs).
        let mut resp = ([(header::CONTENT_TYPE, "image/svg+xml")], icons::header_svg(id)).into_response();
        security_headers(&mut resp, false, "public, max-age=86400");
        return resp;
    }
    // Deck mode's switch (the top left): the Fugue and Fugue Agents app icons, 88 px (the
    // largest of apps/macos/Resources/AppIcon.icns and apps/macos/Resources/FugueDeck/AppIcon.icns scaled down): the
    // phone's switch shows them 28 px wide on 3x screens.
    // The page's own icon: the Fugue app icon, Bright or Twilight as the system's appearance is
    // (favicon.svg holds both, 64 px, cropped to the shape), and the home screen's full-bleed
    // square (touch-icon.png, 180 px), both from shared/icons/terminal.
    let app_icon: Option<(&'static [u8], &'static str)> = match name {
        "app-terminal.png" => Some((include_bytes!("../assets/app-terminal.png"), "image/png")),
        "app-deck.png" => Some((include_bytes!("../assets/app-deck.png"), "image/png")),
        "favicon.svg" => Some((include_bytes!("../assets/favicon.svg"), "image/svg+xml")),
        "touch-icon.png" => Some((include_bytes!("../assets/touch-icon.png"), "image/png")),
        // The manifest's: the shape at 192 and 512 px, and a full-bleed tile with the artwork inside
        // Android's mask (maskable).
        "fugue-192.png" => Some((include_bytes!("../assets/fugue-192.png"), "image/png")),
        "fugue-512.png" => Some((include_bytes!("../assets/fugue-512.png"), "image/png")),
        "fugue-maskable-512.png" => Some((include_bytes!("../assets/fugue-maskable-512.png"), "image/png")),
        _ => None,
    };
    if let Some((bytes, content_type)) = app_icon {
        let mut resp = ([(header::CONTENT_TYPE, content_type)], bytes).into_response();
        security_headers(&mut resp, false, "public, max-age=86400");
        if name == "favicon.svg" {
            // Its two pictures are data: images, switched by its own style.
            resp.headers_mut().insert(
                header::CONTENT_SECURITY_POLICY,
                HeaderValue::from_static("default-src 'none'; img-src data:; style-src 'unsafe-inline'; frame-ancestors 'none'"),
            );
        }
        return resp;
    }
    if name == PALETTE_NAME {
        return serve_palette(&headers, query.as_deref());
    }
    if name == SOUNDS_NAME {
        return serve_hashed(&headers, query.as_deref(), builtin_sounds(), Some(SOUNDS_GZ), "application/octet-stream");
    }
    if let Some(part) = page_parts().iter().find(|p| p.name == name) {
        return serve_hashed(&headers, query.as_deref(), &part.asset, Some(&part.gz), part.content_type);
    }
    // The app's Symbols Nerd Font and its license (fonts.rs).
    if let Some(resp) = fonts::serve(name, &headers) {
        return resp;
    }
    let Some(asset) = ASSETS.iter().find(|a| a.name == name) else {
        return plain_status(StatusCode::NOT_FOUND);
    };
    let not_modified = headers
        .get(header::IF_NONE_MATCH)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.split(',').any(|t| t.trim() == asset.etag));
    let mut resp = if not_modified {
        StatusCode::NOT_MODIFIED.into_response()
    } else if accepts_gzip(&headers) {
        let mut resp = Response::new(Body::from(asset.gz));
        resp.headers_mut().insert(header::CONTENT_ENCODING, HeaderValue::from_static("gzip"));
        resp
    } else {
        match gunzip(asset.gz) {
            Some(plain) => Response::new(Body::from(plain)),
            None => return plain_status(StatusCode::INTERNAL_SERVER_ERROR),
        }
    };
    let h = resp.headers_mut();
    h.insert(header::CONTENT_TYPE, HeaderValue::from_static(asset.content_type));
    h.insert(header::ETAG, HeaderValue::from_static(asset.etag));
    h.insert(header::VARY, HeaderValue::from_static("Accept-Encoding"));
    security_headers(&mut resp, false, IMMUTABLE);
    resp
}

// MARK: - The page's WebSocket

async fn run_terminal_socket(
    socket: WebSocket,
    state: Arc<WebTerminalState>,
    block_id: String,
    session: Grant,
    mode: GridMode,
) {
    let (mut sink, mut stream) = socket.split();
    let conn_id = state.next_conn.fetch_add(1, Ordering::Relaxed);
    let writable = session.writable;
    let token = session.token.clone();

    let sub_id = state.bridge.next_subscriber_id();
    let (frames_tx, mut frames_rx) = mpsc::channel::<Frame>(1024);
    if state.bridge.subscribe_frames(&block_id, sub_id, frames_tx).is_err() {
        let _ = sink.send(close_message(CLOSE_TERMINAL_GONE)).await;
        return;
    }
    let (ctl_tx, mut ctl_rx) = mpsc::unbounded_channel::<ConnCommand>();
    let web_subs: HashSet<u64> = {
        let mut conns = state.conns.lock();
        conns.insert(
            conn_id,
            LiveConn {
                block_id: block_id.clone(),
                token: token.clone(),
                permanent: session.permanent,
                writable,
                workspace: session.workspace,
                sub_id,
                tx: ctl_tx,
            },
        );
        conns.values().filter(|c| c.block_id == block_id).map(|c| c.sub_id).collect()
    };
    let others_attached = state
        .bridge
        .block_subscriber_ids(&block_id)
        .iter()
        .any(|id| !web_subs.contains(id));
    let owner = writable && state.grid_connect(&block_id, conn_id, mode, others_attached);

    let (cols, rows) = state.current_size(&block_id);
    let mut opening = vec![control_write(writable)];
    if writable {
        opening.push(control_mobile_mode(state.mobile_mode(&block_id)));
    }
    opening.push(if owner { control_grid_owner() } else { control_grid_pin(cols, rows) });
    let mut ok = true;
    for text in opening {
        if sink.send(Message::Text(text.into())).await.is_err() {
            ok = false;
            break;
        }
    }

    let mut snapshot = Vec::new();
    let mut snapshot_prompts: Option<Vec<i64>> = None;
    // The size this page was last told to follow.
    let mut pinned = (cols, rows);
    let mut scroll_window = (Instant::now(), 0u32);
    // Once the program has exited the page is told (once) and nothing it sends reaches the block.
    let mut exited = false;
    let mut revalidate = tokio::time::interval(REVALIDATE_INTERVAL);
    revalidate.tick().await;
    // The frame that ended a burst of output (`gather_output`), handled next.
    let mut held: Option<Frame> = None;
    while ok {
        tokio::select! {
            frame = next_frame(&mut held, &mut frames_rx) => {
                let Some(frame) = frame else {
                    // The terminal closed (its subscribers are dropped with it).
                    let _ = sink.send(close_message(CLOSE_TERMINAL_GONE)).await;
                    break;
                };
                let out = match frame.kind {
                    FrameKind::SnapshotBegin => {
                        snapshot.clear();
                        let begin = serde_json::from_slice::<SnapshotBeginPayload>(&frame.payload).ok();
                        // A snapshot is drawn at the size it was taken at. A page that follows
                        // another client's size is told that size first when it is not the one
                        // the page follows (a remote host's size reaches this server late): drawn
                        // into a smaller grid, the top rows (a shell's banner) would scroll away.
                        // A page that holds the grid sized its terminal before its size reached the
                        // server: it is told the snapshot's size, draws it at that size and resizes
                        // it as the server's terminal was resized.
                        let size = begin.as_ref().map(|b| (b.cols, b.rows)).filter(|size| size.0 > 0 && size.1 > 0);
                        let pin = size.and_then(|size| {
                            if state.grid_is_owner(&block_id, conn_id) {
                                Some(Message::Text(control_snapshot_size(size.0, size.1).into()))
                            } else if size != pinned {
                                pinned = size;
                                Some(Message::Text(control_grid_pin(size.0, size.1).into()))
                            } else {
                                None
                            }
                        });
                        snapshot_prompts = begin.and_then(|b| b.prompts);
                        pin
                    }
                    FrameKind::SnapshotChunk => { snapshot.extend_from_slice(&frame.payload); None }
                    FrameKind::SnapshotReady => {
                        let screen = (!snapshot.is_empty()).then(|| Message::Binary(std::mem::take(&mut snapshot).into()));
                        // Where the snapshot's prompts are (Jump to Prompt), after the screen they
                        // belong to.
                        if let (Some(screen), Some(rows)) = (screen.as_ref(), snapshot_prompts.take()) {
                            if sink.send(screen.clone()).await.is_err() { break; }
                            Some(Message::Text(control_prompts(&rows).into()))
                        } else {
                            screen
                        }
                    }
                    FrameKind::PtyOutput => match frame.unpack_pty_output() {
                        Some((_, data)) => {
                            let mut out = data.to_vec();
                            held = gather_output(&mut frames_rx, &mut out).await;
                            (!out.is_empty()).then(|| Message::Binary(out.into()))
                        }
                        None => None,
                    },
                    FrameKind::BlockMeta => {
                        let meta = serde_json::from_slice::<BlockMetaPayload>(&frame.payload).ok();
                        if let Some(code) = meta.as_ref().and_then(|m| m.exited).filter(|_| !exited) {
                            exited = true;
                            if sink.send(Message::Text(control_exited(code).into())).await.is_err() { break; }
                        }
                        match meta.and_then(|m| m.pty_size) {
                            Some(size) => {
                                state.grid_note_size(&block_id, size.cols, size.rows);
                                (!state.grid_is_owner(&block_id, conn_id)).then(|| {
                                    pinned = (size.cols, size.rows);
                                    Message::Text(control_grid_pin(size.cols, size.rows).into())
                                })
                            }
                            None => None,
                        }
                    }
                    _ => None,
                };
                if let Some(msg) = out {
                    if sink.send(msg).await.is_err() { break; }
                }
            }
            command = ctl_rx.recv() => {
                match command {
                    Some(ConnCommand::Control(text)) => {
                        if sink.send(Message::Text(text.into())).await.is_err() { break; }
                    }
                    Some(ConnCommand::Close(code)) => {
                        let _ = sink.send(close_message(code)).await;
                        break;
                    }
                    None => break,
                }
            }
            incoming = stream.next() => {
                let Some(Ok(msg)) = incoming else { break };
                // Revocation or expiry takes effect at the next message.
                if state.validate_session(&token, &block_id, writable).is_none() {
                    let _ = sink.send(close_message(CLOSE_POLICY)).await;
                    break;
                }
                match msg {
                    // The page's liveness check: answered even after the program exited.
                    Message::Text(text) if is_ping(text.as_str()) => {
                        if sink.send(Message::Text(control_pong().into())).await.is_err() { break; }
                    }
                    Message::Text(text) if !exited => {
                        handle_client_message(&state, &block_id, conn_id, writable, text.as_str(), &mut scroll_window);
                    }
                    Message::Close(_) => break,
                    _ => {}
                }
            }
            _ = revalidate.tick() => {
                if state.validate_session(&token, &block_id, writable).is_none() {
                    let _ = sink.send(close_message(CLOSE_POLICY)).await;
                    break;
                }
            }
        }
    }

    state.bridge.unsubscribe_frames(&block_id, sub_id);
    state.conns.lock().remove(&conn_id);
    if writable {
        state.grid_disconnect(&block_id, conn_id);
    }
}

/// The frame a burst of output ended with, else the next one from the terminal.
async fn next_frame(held: &mut Option<Frame>, rx: &mut mpsc::Receiver<Frame>) -> Option<Frame> {
    match held.take() {
        Some(frame) => Some(frame),
        None => rx.recv().await,
    }
}

/// The rest of a burst of the program's output, appended to `out`; the frame after it that is not
/// output, if one ended it. A terminal hands the server a program's single write in pieces (1 KiB
/// each on macOS): sent one message each, they reach a page over several of its animation frames,
/// and it draws what a program erases and redraws (an Ink app such as Cursor's agent, 30 times a
/// second) half done. Waits `OUTPUT_GAP` after each piece, `OUTPUT_HOLD` at most.
async fn gather_output(rx: &mut mpsc::Receiver<Frame>, out: &mut Vec<u8>) -> Option<Frame> {
    let until = tokio::time::Instant::now() + OUTPUT_HOLD;
    while out.len() < OUTPUT_BATCH_MAX {
        let frame = match rx.try_recv() {
            Ok(frame) => frame,
            Err(mpsc::error::TryRecvError::Disconnected) => return None,
            Err(mpsc::error::TryRecvError::Empty) => {
                let wait = (tokio::time::Instant::now() + OUTPUT_GAP).min(until);
                match tokio::time::timeout_at(wait, rx.recv()).await {
                    Ok(Some(frame)) => frame,
                    // Quiet (or closed: the next read says so).
                    _ => return None,
                }
            }
        };
        match frame.unpack_pty_output() {
            Some((_, data)) => out.extend_from_slice(data),
            None => return Some(frame),
        }
    }
    None
}

fn close_message(code: u16) -> Message {
    Message::Close(Some(CloseFrame { code, reason: "".into() }))
}

fn handle_client_message(
    state: &WebTerminalState,
    block_id: &str,
    conn_id: u64,
    writable: bool,
    text: &str,
    scroll_window: &mut (Instant, u32),
) {
    let Ok(obj) = serde_json::from_str::<Value>(text) else { return };
    let str_field = |k: &str| obj.get(k).and_then(Value::as_str);
    match str_field("type") {
        Some("input") if writable => {
            let Some(data) = str_field("data").filter(|d| !d.is_empty() && d.len() <= MAX_INPUT_BYTES) else {
                return;
            };
            // xterm.js answers the program's terminal queries itself; the server's terminal
            // already answered them, and the answers must never reach the PTY twice.
            if is_automated_terminal_report(data) {
                return;
            }
            if should_claim_grid(data) {
                state.grid_claim(block_id, conn_id, false);
            } else if is_focus_report_only(data) && !state.grid_is_owner(block_id, conn_id) {
                // A page in the background must not tell the program it lost focus.
                return;
            }
            let _ = state.bridge.write_block(block_id, data.as_bytes());
        }
        Some("resize") if writable => {
            let dim = |k: &str| obj.get(k).and_then(Value::as_f64).map(|v| v as i64);
            let (Some(cols), Some(rows)) = (dim("cols"), dim("rows")) else { return };
            let cols = cols.clamp(20, 500) as u16;
            let rows = rows.clamp(5, 200) as u16;
            if state.grid_is_owner(block_id, conn_id) {
                state.grid_note_request(block_id, cols, rows);
                let _ = state.bridge.resize_block(block_id, cols, rows);
            }
        }
        // The page's user showed or focused this terminal (picked its tab, clicked its pane, came
        // back to the browser window): the page sizes it, as the app's window used last does. A
        // page whose user picked Follow keeps following.
        Some("grid_take") if writable => state.grid_claim(block_id, conn_id, false),
        Some("grid_mode") if writable => match str_field("mode") {
            Some("owner") => state.grid_claim(block_id, conn_id, true),
            Some("follow") => state.grid_follow(block_id, conn_id),
            _ => {}
        },
        Some("scroll") if writable => {
            let Some(seq) = str_field("data").filter(|s| is_valid_sgr_wheel_sequence(s)) else { return };
            let now = Instant::now();
            if now.duration_since(scroll_window.0) >= Duration::from_secs(1) {
                *scroll_window = (now, 0);
            }
            scroll_window.1 += 1;
            if scroll_window.1 <= 30 && state.bridge.is_alt_screen(block_id) {
                let _ = state.bridge.write_block(block_id, seq.as_bytes());
            }
        }
        Some("mobile_input_mode") if writable => match str_field("mode") {
            Some("buffer") => state.set_mobile_mode(block_id, "buffer", conn_id),
            Some("live") => state.set_mobile_mode(block_id, "live", conn_id),
            _ => {}
        },
        // The page is in front: what the terminal reported is seen.
        Some("seen") => state.bridge.mark_block_seen(block_id),
        _ => {}
    }
}

/// The alternate screen's SGR wheel sequences (`\e[<64;X;YM` / `\e[<65;X;YM`), up to 6 ticks.
fn is_valid_sgr_wheel_sequence(text: &str) -> bool {
    if text.is_empty() || text.len() > 96 {
        return false;
    }
    let mut rest = text;
    let mut ticks = 0;
    let number = |s: &str| (1..=4).contains(&s.len()) && !s.starts_with('0') && s.bytes().all(|b| b.is_ascii_digit());
    while !rest.is_empty() {
        if ticks >= 6 {
            return false;
        }
        rest = match rest.strip_prefix("\x1b[<64;").or_else(|| rest.strip_prefix("\x1b[<65;")) {
            Some(r) => r,
            None => return false,
        };
        let Some((x, r)) = rest.split_once(';') else { return false };
        let Some((y, r)) = r.split_once('M') else { return false };
        if !number(x) || !number(y) {
            return false;
        }
        rest = r;
        ticks += 1;
    }
    ticks >= 1
}

/// Only the automatic replies xterm.js sends to the program's queries (device attributes,
/// cursor position, DECRQM, kitty keyboard flags, OSC colours, DCS).
fn is_automated_terminal_report(text: &str) -> bool {
    consume_terminal_tokens(text.as_bytes(), false, false)
}

/// Only focus-in / focus-out reports (`\e[I`, `\e[O`).
fn is_focus_report_only(text: &str) -> bool {
    let b = text.as_bytes();
    !b.is_empty() && b.len() % 3 == 0 && b.chunks(3).all(|c| c == b"\x1b[I" || c == b"\x1b[O")
}

/// Input a user typed (not an automatic reply, a focus change or a passive mouse move): it
/// takes the grid for the page.
fn should_claim_grid(text: &str) -> bool {
    !consume_terminal_tokens(text.as_bytes(), true, true)
}

/// True when `bytes` is made only of the reports named.
fn consume_terminal_tokens(bytes: &[u8], allow_focus: bool, allow_passive_motion: bool) -> bool {
    let n = bytes.len();
    if n == 0 {
        return false;
    }
    let digit = |b: u8| b.is_ascii_digit();
    let number = |from: usize| -> (usize, Option<u32>) {
        let mut k = from;
        while k < n && digit(bytes[k]) {
            k += 1;
        }
        let value = std::str::from_utf8(&bytes[from..k]).ok().and_then(|s| s.parse().ok());
        (k, if k > from { value } else { None })
    };
    const PASSIVE_MOTION_BUTTONS: [u32; 8] = [35, 39, 43, 47, 51, 55, 59, 63];
    let mut i = 0;
    while i < n {
        if bytes[i] != 0x1b || i + 1 >= n {
            return false;
        }
        match bytes[i + 1] {
            b'[' => {
                let mut j = i + 2;
                if j >= n {
                    return false;
                }
                if allow_focus && (bytes[j] == b'I' || bytes[j] == b'O') {
                    i = j + 1;
                    continue;
                }
                if allow_passive_motion && bytes[j] == b'<' {
                    let (k, button) = number(j + 1);
                    if !button.is_some_and(|b| PASSIVE_MOTION_BUTTONS.contains(&b)) || k >= n || bytes[k] != b';' {
                        return false;
                    }
                    let (k, x) = number(k + 1);
                    if x.is_none() || k >= n || bytes[k] != b';' {
                        return false;
                    }
                    let (k, y) = number(k + 1);
                    if y.is_none() || k >= n || (bytes[k] != b'M' && bytes[k] != b'm') {
                        return false;
                    }
                    i = k + 1;
                    continue;
                }
                let prefix = bytes[j];
                let has_prefix = matches!(prefix, b'?' | b'>' | b'=');
                if has_prefix {
                    j += 1;
                }
                let param_start = j;
                while j < n && (digit(bytes[j]) || bytes[j] == b';') {
                    j += 1;
                }
                let has_params = j > param_start;
                if j >= n {
                    return false;
                }
                let fin = bytes[j];
                if has_prefix && fin == b'c' {
                    i = j + 1;
                    continue;
                }
                if (!has_prefix || prefix == b'?') && has_params && (fin == b'R' || fin == b'n') {
                    if !has_prefix && fin == b'R' {
                        // `\e[1;<2..16>R` is Shift/Alt/Ctrl+F3, a key, not a cursor report.
                        let params = std::str::from_utf8(&bytes[param_start..j]).unwrap_or("");
                        let parts: Vec<&str> = params.split(';').collect();
                        if parts.len() == 2 {
                            if let (Ok(row), Ok(col)) = (parts[0].parse::<u32>(), parts[1].parse::<u32>()) {
                                if row == 1 && (2..=16).contains(&col) {
                                    return false;
                                }
                            }
                        }
                    }
                    i = j + 1;
                    continue;
                }
                if has_prefix && prefix == b'?' && fin == b'u' {
                    i = j + 1;
                    continue;
                }
                if (!has_prefix || prefix == b'?') && has_params && fin == b'$' && j + 1 < n && bytes[j + 1] == b'y' {
                    i = j + 2;
                    continue;
                }
                return false;
            }
            b']' => {
                let (j, osc) = number(i + 2);
                if !osc.is_some_and(|o| matches!(o, 4 | 10 | 11 | 12 | 17 | 19)) || j >= n || bytes[j] != b';' {
                    return false;
                }
                let mut k = j + 1;
                let mut terminated = false;
                while k < n {
                    if bytes[k] == 0x07 {
                        i = k + 1;
                        terminated = true;
                        break;
                    }
                    if bytes[k] == 0x1b && k + 1 < n && bytes[k + 1] == b'\\' {
                        i = k + 2;
                        terminated = true;
                        break;
                    }
                    k += 1;
                }
                if !terminated {
                    return false;
                }
            }
            b'P' => {
                let mut k = i + 2;
                let mut terminated = false;
                while k + 1 < n {
                    if bytes[k] == 0x1b && bytes[k + 1] == b'\\' {
                        i = k + 2;
                        terminated = true;
                        break;
                    }
                    k += 1;
                }
                if !terminated {
                    return false;
                }
            }
            _ => return false,
        }
    }
    true
}

// MARK: - The pane picker

/// `GET|POST /s/<block>/nav` with the session in `X-Fugue-Token`: `nav_answer` as JSON.
async fn nav_route(
    State(state): State<Arc<WebTerminalState>>,
    Path(params): Path<HashMap<String, String>>,
    method: Method,
    OriginalUri(uri): OriginalUri,
    headers: HeaderMap,
    body: axum::body::Bytes,
) -> Response {
    let gzip = accepts_gzip(&headers);
    let (status, answer) = nav_answer(state, params, method, uri, headers, body).await;
    // Writing and compressing a long conversation takes milliseconds: off the async workers.
    let (body, gzipped) = tokio::task::spawn_blocking(move || nav_body(&answer, gzip)).await.unwrap_or_default();
    let mut resp = (status, [(header::CONTENT_TYPE, "application/json; charset=utf-8")], body).into_response();
    if gzipped {
        resp.headers_mut().insert(header::CONTENT_ENCODING, HeaderValue::from_static("gzip"));
    }
    resp.headers_mut().insert(header::VARY, HeaderValue::from_static("Accept-Encoding"));
    security_headers(&mut resp, false, "no-store");
    resp
}

/// A smaller answer fits one packet as it is.
const GZIP_FROM_BYTES: usize = 1400;

/// An answer of `/nav` as it is sent, and whether that is gzip. A conversation takes a third of its
/// size then, and on a phone's network its transfer is nearly all of the wait for it. Level 4 packs
/// it to 3 % more than the default level, in half the time (2 MB: 17 ms).
fn nav_body(answer: &Value, gzip: bool) -> (Vec<u8>, bool) {
    gzip_body(answer.to_string().into_bytes(), gzip)
}

fn gzip_body(text: Vec<u8>, gzip: bool) -> (Vec<u8>, bool) {
    use std::io::Write;
    if !gzip || text.len() < GZIP_FROM_BYTES {
        return (text, false);
    }
    let mut packer = flate2::write::GzEncoder::new(Vec::with_capacity(text.len() / 3), flate2::Compression::new(4));
    match packer.write_all(&text).and_then(|()| packer.finish()) {
        Ok(packed) => (packed, true),
        Err(_) => (text, false),
    }
}

/// The tree a page draws its lists from, for `session`'s page showing `current`: the sessions, tabs
/// and panes, and what this server and its owner's page can do.
fn page_tree(state: &Arc<WebTerminalState>, session: &Grant, current: &str, generated: bool) -> Value {
    let remote_ok = remote::owner(session);
    let (sessions, hosts) = remote::sync_scope(remote_ok, || (state.bridge.list_sessions(), state.bridge.remote_hosts()));
    let mut tree = nav_tree(&sessions, current, state.launch_list(), generated);
    // This server names its panes' agents (`agent_meta.v1`): the page's Deck mode lists a
    // conversation for a pane with an `agent` and for no other, so an agent's program that
    // has not opened its terminal UI (`codex update`) is none. Each remote host's record
    // says the same of its own server.
    tree["names_agents"] = json!(true);
    // The remote hosts this server keeps (`remote_hosts.v1`), as the Mac app's sidebar lists
    // them: with any, the sidebar groups sessions under "This Mac" and each host (the
    // connected hosts' sessions follow this Mac's, each marked with its `host`).
    tree["hosts"] = Value::Array(hosts);
    remote::tag_tree(&mut tree);
    // The Compose box's Return goes through the server (`submitInput`, `more`): it presses
    // Enter once the terminal shows the text.
    tree["submitInput"] = json!(true);
    // Copy Web Shell Link: a page of the permanent Web Shell may hand out its link.
    tree["webShellLink"] = json!(session.permanent && state.web_shell_state().enabled);
    // The server's home folder: the phone's tab list writes paths under it as `~/…`.
    if let Some(home) = std::env::var_os("HOME").or_else(|| std::env::var_os("USERPROFILE")) {
        tree["home"] = json!(home.to_string_lossy());
    }
    // This machine's names: a link to one of them is on this machine's loopback (`preview`).
    tree["hostNames"] = json!(site::host_names());
    // The page's preferences (`setPrefs`), as the page was rendered with them.
    tree["prefs"] = state.web_prefs();
    // The Feishu items of the menus (owner pages, `feishu`) and each pane's relay partner
    // (Return Findings, `relay`).
    if remote_ok {
        if let Some(info) = feishu::tree_info(state, &sessions) {
            tree["feishu"] = info;
        }
    }
    tree["relays"] = relay::partners(state, &sessions);
    tree
}

/// The sessions, tabs and panes (`GET`), or an action on them (`POST`, JSON `{action, …}`).
async fn nav_answer(
    state: Arc<WebTerminalState>,
    params: HashMap<String, String>,
    method: Method,
    uri: axum::http::Uri,
    headers: HeaderMap,
    body: axum::body::Bytes,
) -> (StatusCode, Value) {
    let token = headers.get("x-fugue-token").and_then(|v| v.to_str().ok()).unwrap_or("");
    let Some(session) = state.workspace_session(token) else {
        return (StatusCode::FORBIDDEN, json!({ "ok": false, "error": "forbidden" }));
    };
    // Owner Web Shell pages also reach the remote hosts' terminals (`remote`).
    let remote_ok = remote::owner(&session);
    let current = remote::sync_scope(remote_ok, || {
        params
            .get("block_id")
            .and_then(|raw| state.resolve_block(raw))
            .map(|b| b.block_id)
            .unwrap_or_else(|| params.get("block_id").cloned().unwrap_or_default())
    });
    if !same_origin(&headers) {
        return (StatusCode::FORBIDDEN, json!({ "ok": false, "error": "origin" }));
    }
    if method == Method::GET {
        // Prefer Generated Titles: the page's own setting (`?generated=0|1`, its browser's), else
        // the preferences'.
        let generated = query_flag(uri.query(), "generated").unwrap_or_else(|| state.prefers_generated_titles());
        return (StatusCode::OK, json!({ "ok": true, "tree": page_tree(&state, &session, &current, generated) }));
    }
    // Deck mode's prompts and attachments are larger than any other action (`deck_ui::body_max`),
    // and so are the page's diagnostics (`diag`).
    if body.len() > MAX_NAV_BODY_BYTES && body.len() > deck_ui::body_max(&body).max(diag::body_max(&body)) {
        return (StatusCode::PAYLOAD_TOO_LARGE, json!({ "ok": false, "error": "size" }));
    }
    let Ok(request) = serde_json::from_slice::<Value>(&body) else {
        return (StatusCode::BAD_REQUEST, json!({ "ok": false, "error": "request" }));
    };
    // The bridge's mutations take locks and may spawn a shell: off the async workers.
    let worker_state = Arc::clone(&state);
    let worker_session = session.clone();
    // The menus' Feishu items wait on Feishu: on the async workers (`feishu`).
    let outcome = if feishu::handles(&request) {
        feishu::perform(&state, remote_ok, &request).await
    } else if preview::handles(&request) {
        let (worker_state, prefix) = (Arc::clone(&state), mount_prefix(uri.path()));
        tokio::task::spawn_blocking(move || preview::perform(&worker_state, remote_ok, &request, &headers, &prefix))
            .await
            .unwrap_or_else(|_| NavOutcome::failure("busy", StatusCode::SERVICE_UNAVAILABLE))
    } else {
        tokio::task::spawn_blocking(move || {
            remote::sync_scope(remote_ok, || {
                diag::perform(&worker_state, &request)
                    .or_else(|| remote::perform(&worker_state, &worker_session, &request))
                    .or_else(|| more::perform(&worker_state, &worker_session, &request))
                    .or_else(|| deck_ui::perform(&worker_state, &request))
                    .or_else(|| deck_cards::perform(&worker_state, &request))
                    .unwrap_or_else(|| nav_perform(&worker_state, &current, &worker_session, &request))
            })
        })
        .await
        .unwrap_or_else(|_| NavOutcome::failure("busy", StatusCode::SERVICE_UNAVAILABLE))
    };
    if let Some(error) = outcome.error {
        return outcome.refusal(error);
    }
    if let Some(target) = outcome.open {
        return match state.issue_nav_ticket(&target, &session) {
            Some(ticket) => (StatusCode::OK, json!({ "ok": true, "pane": page_id(&target), "ticket": ticket })),
            None => (StatusCode::FORBIDDEN, json!({ "ok": false, "error": "forbidden" })),
        };
    }
    if let Some(focus) = outcome.focus {
        return (StatusCode::OK, json!({ "ok": true, "focusPane": page_id(&focus) }));
    }
    let mut body = json!({ "ok": true });
    if let Some(Value::Object(extra)) = outcome.extra {
        for (k, v) in extra {
            body[k] = v;
        }
    }
    (StatusCode::OK, body)
}

struct NavOutcome {
    open: Option<String>,
    focus: Option<String>,
    error: Option<&'static str>,
    status: StatusCode,
    confirm: Option<Value>,
    /// Fields added to the answer, beside `ok` and a failure's `error`.
    extra: Option<Value>,
    /// The preference a failed `setPrefs` stopped at.
    key: Option<String>,
}

impl NavOutcome {
    fn ok() -> Self {
        Self { open: None, focus: None, error: None, status: StatusCode::OK, confirm: None, extra: None, key: None }
    }
    fn with(extra: Value) -> Self {
        Self { extra: Some(extra), ..Self::ok() }
    }
    fn open(block: String) -> Self {
        Self { open: Some(block), ..Self::ok() }
    }
    fn focus(block: String) -> Self {
        Self { focus: Some(block), ..Self::ok() }
    }
    fn failure(error: &'static str, status: StatusCode) -> Self {
        Self { error: Some(error), status, ..Self::ok() }
    }
    /// What the page is answered when the request failed.
    fn refusal(self, error: &str) -> (StatusCode, Value) {
        let mut body = json!({ "ok": false, "error": error });
        // What it found instead (the mode the terminal is in, the system's error text: `detail`).
        if let Some(Value::Object(extra)) = self.extra {
            for (k, v) in extra {
                body[k] = v;
            }
        }
        if let Some(confirm) = self.confirm {
            body["confirm"] = confirm;
        }
        if let Some(key) = self.key {
            body["key"] = json!(key);
        }
        (self.status, body)
    }
}

const SHELLS: &[&str] = &["zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "csh", "nu", "login", "pwsh", "powershell", "cmd"];

fn program_of(block: &BlockSnapshot) -> String {
    let name = block.program_name.trim().trim_start_matches('-');
    let base = name.rsplit(['/', '\\']).next().unwrap_or(name);
    base.trim_end_matches(".exe").to_lowercase()
}

/// The tab's stacked icons, as the app's `iconPaneIDs`: its panes most recently focused first
/// (the window's `recent_focus`, kept by the server from every client's focus, the app's
/// included; else the focused pane), then the others in order, at most five (the page shows as
/// many as its Tab Icon Count).
fn tab_icons(recent: &[String], focused: Option<&BlockSnapshot>, shown: &[&BlockSnapshot]) -> Value {
    let icon = |b: &BlockSnapshot| icons::icon_for(&b.program_name, b.agent.as_deref());
    let mut order: Vec<&BlockSnapshot> = Vec::new();
    let recent = recent.iter().filter_map(|id| shown.iter().copied().find(|b| &b.block_id == id));
    for b in recent.chain(focused).chain(shown.iter().copied()) {
        if order.len() < 5 && !order.iter().any(|o| o.block_id == b.block_id) {
            order.push(b);
        }
    }
    let mut list: Vec<String> = order.into_iter().map(icon).collect();
    if list.is_empty() {
        list.push("terminal".into());
    }
    json!(list)
}

fn phase_name(block: &BlockSnapshot) -> Option<String> {
    let activity = block.activity.as_ref()?;
    serde_json::to_value(activity.phase).ok()?.as_str().map(str::to_string)
}

fn nav_tree(sessions: &[SessionSnapshot], current: &str, launch: Value, prefer_generated: bool) -> Value {
    let (mut cur_session, mut cur_tab) = (String::new(), String::new());
    let records: Vec<Value> = sessions
        .iter()
        .map(|session| {
            let tabs: Vec<Value> = session
                .windows
                .iter()
                .map(|window| {
                    let live: Vec<&BlockSnapshot> = window.blocks.iter().filter(|b| b.exited.is_none()).collect();
                    // Every pane the tab shows, a pane whose program exited included (its header
                    // says "Exited N", as in the app).
                    let shown: Vec<&BlockSnapshot> = window.blocks.iter().collect();
                    if shown.iter().any(|b| b.block_id == current) {
                        cur_session = page_id(&session.session_id);
                        cur_tab = page_id(&window.window_id);
                    }
                    // A live pane first: the phone layout opens a tab at this pane.
                    let focused = live
                        .iter()
                        .find(|b| b.block_id == window.focused_block_id)
                        .or_else(|| live.first())
                        .or_else(|| shown.first())
                        .copied();
                    let panes: Vec<Value> = shown
                        .iter()
                        .map(|b| {
                            let phase = phase_name(b).filter(|p| p != "idle");
                            let mut item = json!({
                                "id": page_id(&b.block_id),
                                "title": block_title(b, prefer_generated),
                                // What Fugue Agents calls it, for the page's Deck mode.
                                "deckTitle": deck_title(b),
                                "path": b.cwd,
                                "program": program_of(b),
                                "icon": icons::icon_for(&b.program_name, b.agent.as_deref()),
                                "working": phase.as_deref() == Some("working"),
                            });
                            if let Some(code) = b.exited {
                                item["exited"] = json!(code);
                            }
                            // Idle that the program reported itself (a record in state 0): the
                            // app's Activity lists it while Include Idle Processes is on.
                            if phase.is_none() && b.exited.is_none() && b.statuses.values().any(|r| r.state == 0) {
                                item["idle"] = json!(true);
                            }
                            if let Some(phase) = &phase {
                                item["activity"] = json!(phase);
                                // Working only on background work (its own turn is over): Deck
                                // mode's composer types into it as into an idle agent.
                                if b.activity.as_ref().and_then(|a| a.working.as_ref()).is_some_and(|w| {
                                    w.sub == fugue_protocol::WorkingSub::BackgroundOnly
                                }) {
                                    item["backgroundOnly"] = json!(true);
                                }
                                if b.activity.as_ref().is_some_and(|a| a.phase.is_attention() && !a.seen) {
                                    item["unseen"] = json!(phase);
                                }
                            }
                            // What the app's Activity view and hover card show: when the phase
                            // began, the agent, what it waits for or failed on, its to-dos.
                            if let Some(a) = b.activity.as_ref().filter(|_| phase.is_some()) {
                                item["since"] = json!(a.since_ms);
                                // "Thinking" counts from here: the whole answer, not its last step.
                                if let Some(since) = a.answering_since_ms {
                                    item["answeringSince"] = json!(since);
                                }
                                let message = a
                                    .blocked
                                    .as_ref()
                                    .map(|d| d.message.as_str())
                                    .or(a.error.as_deref())
                                    .or_else(|| a.working.as_ref().map(|w| w.message.as_str()))
                                    .map(str::trim)
                                    .filter(|m| !m.is_empty());
                                if let Some(message) = message {
                                    item["message"] = json!(message.chars().take(160).collect::<String>());
                                }
                            }
                            if let Some(todos) = b.activity.as_ref().and_then(|a| a.todos.as_ref()).filter(|t| t.total > 0) {
                                item["todos"] = json!({ "done": todos.done, "total": todos.total, "current": todos.current });
                            }
                            if let Some(agent) = b.agent.as_deref() {
                                item["agent"] = json!(agent);
                            }
                            item
                        })
                        .collect();
                    let working = panes.iter().any(|p| p["working"] == json!(true));
                    let label = Some(window.label.trim()).filter(|l| !l.is_empty());
                    let title = label
                        .map(str::to_string)
                        .or_else(|| focused.map(|b| block_title(b, prefer_generated)))
                        .unwrap_or_else(|| "Terminal".to_string());
                    let mut record = json!({
                        "id": page_id(&window.window_id),
                        "title": title,
                        // A tab the user named: the app's sidebar shows the name without a path.
                        "labelled": label.is_some(),
                        "focused": focused.map(|b| page_id(&b.block_id)).unwrap_or_default(),
                        "icons": tab_icons(&window.recent_focus, focused, &shown),
                        "working": working,
                        "panes": panes,
                    });
                    if window.muted {
                        record["muted"] = json!(true);
                    }
                    // Every program in the tab ended: the phone's tab list badges it "Exited N".
                    if live.is_empty() {
                        if let Some(code) = focused.and_then(|b| b.exited) {
                            record["exited"] = json!(code);
                        }
                    }
                    for state in ["blocked", "error", "done"] {
                        if panes.iter().any(|p| p["unseen"] == json!(state)) {
                            record["unseen"] = json!(state);
                            break;
                        }
                    }
                    let live_ids: HashSet<&str> = shown.iter().map(|b| b.block_id.as_str()).collect();
                    if let Some(layout) = encode_layout(&window.layout, &live_ids) {
                        record["layout"] = layout;
                    }
                    if let Some(zoomed) = window.zoomed_block_id.as_deref().filter(|z| live_ids.contains(z)) {
                        record["zoomed"] = json!(page_id(zoomed));
                    }
                    // Floating layers (the app's floating panes): each its own split tree, a frame
                    // in fractions of the floating canvas, and whether it waits in the taskbar.
                    let floating: Vec<Value> = window
                        .floating
                        .iter()
                        .filter_map(|layer| {
                            let layout = encode_layout(&layer.layout, &live_ids)?;
                            Some(json!({
                                "id": page_id(&layer.layer_id),
                                "layout": layout,
                                "x": layer.x, "y": layer.y, "w": layer.width, "h": layer.height,
                                "minimized": layer.minimized,
                            }))
                        })
                        .collect();
                    if !floating.is_empty() {
                        record["floating"] = json!(floating);
                    }
                    if let Some(activity) = &window.activity {
                        if let Some(phase) = serde_json::to_value(activity.phase).ok().and_then(|v| v.as_str().map(str::to_string)) {
                            if phase != "idle" {
                                record["activity"] = json!(phase);
                            }
                        }
                    }
                    record
                })
                .collect();
            let name = if session.label.trim().is_empty() { "Session".to_string() } else { session.label.clone() };
            let mut record = json!({ "id": page_id(&session.session_id), "name": name, "tabs": tabs });
            // The tab the session shows (the switcher goes back to it).
            if let Some(active) = session.active_window_id.as_deref() {
                record["active"] = json!(page_id(active));
            }
            record
        })
        .collect();
    // The page's own terminal may have exited (the tabs above list running ones only): say so,
    // so the page does not take it for closed.
    let exited = sessions
        .iter()
        .flat_map(|s| s.windows.iter())
        .flat_map(|w| w.blocks.iter())
        .find(|b| b.block_id == current)
        .and_then(|b| b.exited);
    json!({
        "current": { "pane": page_id(current), "session": cur_session, "tab": cur_tab, "exited": exited },
        "sessions": records,
        // The shell and the installed coding agents (`agents`).
        "launch": launch,
    })
}

/// The name the app shows for a pane in its tab, sidebar row, hover card and header
/// (`TerminalPane.displayTitle`, the title `TerminalAgentTitleCoordinator` picks): the pane's own
/// name; for an agent the server names, its conversation title, else its product name (always for
/// Claude Code, Codex and TRAE, as `serverFallbackTitle`; for the others when their own title only
/// repeats the program); else the title the program set; else the program's display name
/// (`ProgramIconCatalog.displayName`: "Python" for `python3.12`, `sleep` for `sleep`).
fn block_title(b: &BlockSnapshot, prefer_generated: bool) -> String {
    if let Some(label) = b.label.as_deref().filter(|l| !l.trim().is_empty()) {
        return label.to_string();
    }
    let title = b.title.trim();
    if let Some(agent) = b.agent.as_deref().and_then(icons::agent_program_name) {
        if let Some(named) = b.agent_title.as_deref().map(str::trim).filter(|t| !t.is_empty()) {
            return named.to_string();
        }
        if matches!(agent, "claude" | "codex" | "traex") || placeholder_title(title, agent) || placeholder_title(title, &b.program_name) {
            return icons::display_name(agent);
        }
        return b.title.clone();
    }
    // Prefer generated titles (`TerminalTitleState.showsReported`): a title a shell set (the
    // program is a shell, or the title is a shell prompt) gives way to the program's name.
    let shell_title = is_known_shell(&b.program_name) || looks_like_shell_prompt(title);
    if !placeholder_title(title, &b.program_name) && !(prefer_generated && shell_title) {
        return b.title.clone();
    }
    let program = program_of(b);
    if program.is_empty() { "Terminal".to_string() } else { icons::display_name(&program) }
}

/// The name Fugue Agents gives a pane (`DeckBlockSnapshot.displayName`), which its sidebar rows and
/// header show unless the tab has a name of its own: the pane's own name, the conversation's title,
/// else the title the program set as it is (Codex's thread id as "Codex"; a shell prompt as the
/// program and its folder), else the program's process name.
fn deck_title(b: &BlockSnapshot) -> String {
    if let Some(label) = b.label.as_deref().filter(|l| !l.trim().is_empty()) {
        return label.to_string();
    }
    if let Some(named) = b.agent_title.as_deref().map(str::trim).filter(|t| !t.is_empty()) {
        return named.to_string();
    }
    let title = b.title.trim();
    if starts_with_codex_thread_id(title) {
        let deck_name = |agent: &str| match agent.to_lowercase().as_str() {
            "claude" => Some("Claude Code"),
            "codex" => Some("Codex"),
            "traex" | "trae" => Some("TRAE"),
            "agy" => Some("Antigravity"),
            "cursor" => Some("Cursor"),
            // A program literally named `grok`; Cursor's CLI, which calls itself Grok Build, is `cursor`.
            "grok" => Some("Grok"),
            "gemini" => Some("Gemini"),
            _ => None,
        };
        return b.agent.as_deref().and_then(deck_name).unwrap_or("Codex").to_string();
    }
    if !title.is_empty() {
        if title.contains('@') && title.contains(':') && !b.program_name.is_empty() {
            let dir = std::path::Path::new(&b.cwd).file_name().and_then(|d| d.to_str()).unwrap_or("");
            return if dir.is_empty() { b.program_name.clone() } else { format!("{} · {}", b.program_name, dir) };
        }
        return title.to_string();
    }
    if b.program_name.is_empty() { "shell".to_string() } else { b.program_name.clone() }
}

/// Deck's `codexThreadIDPrefix`: the title starts with a thread id's first three groups
/// (`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}`, case aside).
fn starts_with_codex_thread_id(title: &str) -> bool {
    let bytes = title.as_bytes();
    let hex = |range: std::ops::Range<usize>| bytes.get(range).is_some_and(|g| g.iter().all(u8::is_ascii_hexdigit));
    hex(0..8) && bytes.get(8) == Some(&b'-') && hex(9..13) && bytes.get(13) == Some(&b'-') && hex(14..18)
}

/// A title that names no more than the program (`TerminalPane.isPlaceholderServerTitle`): none,
/// the program's own name (what the server writes when a program starts), or a shell prompt's
/// `user@host:~/dir` over a program that is not a shell.
fn placeholder_title(title: &str, program: &str) -> bool {
    let normalized = fugue_agents::detect::normalized_program;
    title.is_empty() || normalized(title) == normalized(program) || (!is_known_shell(program) && looks_like_shell_prompt(title))
}

/// `TerminalPane.isKnownShell`.
fn is_known_shell(program: &str) -> bool {
    const KNOWN: &[&str] = &["sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "nu", "xonsh", "pwsh", "powershell", "cmd"];
    KNOWN.contains(&fugue_agents::detect::normalized_program(program).as_str())
}

/// `TerminalPane.looksLikeShellPromptTitle`: Windows' shell titles, or `user@host:` followed by a
/// path (`~`, `~/…`, `/…`, `C:…`).
fn looks_like_shell_prompt(title: &str) -> bool {
    let trimmed = title.trim();
    if trimmed.is_empty() {
        return false;
    }
    let lower = trimmed.to_lowercase();
    if ["windows powershell", "administrator: windows powershell", "command prompt", "administrator: command prompt"].contains(&lower.as_str())
        || ["\\powershell.exe", "\\pwsh.exe", "\\cmd.exe"].iter().any(|s| lower.ends_with(s))
    {
        return true;
    }
    let Some((user_host, rest)) = trimmed.split_once(':') else { return false };
    let Some(at) = user_host.find('@') else { return false };
    if user_host.contains(' ') || at == 0 {
        return false;
    }
    let after = rest.trim();
    after == "~" || after.starts_with("~/") || after.starts_with('/') || after.starts_with("~\\") || after.chars().nth(1) == Some(':')
}

fn encode_layout(node: &LayoutNode, live: &HashSet<&str>) -> Option<Value> {
    match node {
        LayoutNode::Terminal { block_id } => live
            .contains(block_id.as_str())
            .then(|| json!({ "type": "terminal", "pane": page_id(block_id) })),
        LayoutNode::Split { split_id, axis, ratio, first, second } => {
            match (encode_layout(first, live), encode_layout(second, live)) {
                (Some(a), Some(b)) => Some(json!({
                    "type": "split",
                    "id": page_id(split_id),
                    "axis": axis,
                    "ratio": ratio,
                    "first": a,
                    "second": b,
                })),
                (a, b) => a.or(b),
            }
        }
    }
}

impl WebTerminalState {
    /// A nav request of a permanent Web Shell page, as its owner sends one: the terminal it opened,
    /// or the failure. For the tests of the crates above.
    #[cfg(feature = "test-support")]
    pub fn owner_nav(&self, current: &str, request: &Value) -> Result<Option<String>, &'static str> {
        let owner = Grant {
            token: "t".into(),
            block_id: current.into(),
            writable: true,
            workspace: true,
            one_time: false,
            permanent: true,
            session_token: None,
            expires_at: i64::MAX,
        };
        let outcome = nav_perform(self, current, &owner, request);
        outcome.error.map_or(Ok(outcome.open), Err)
    }
}

fn nav_perform(state: &WebTerminalState, current: &str, session: &Grant, request: &Value) -> NavOutcome {
    let Some(action) = request.get("action").and_then(Value::as_str) else {
        return NavOutcome::failure("request", StatusCode::BAD_REQUEST);
    };
    // A shell (the plain path) or an installed coding agent (`agents`).
    let agent = match request.get("launch").and_then(Value::as_str) {
        None | Some("shell") => None,
        Some(id) => match state.agent_launcher(id) {
            Some(agent) => Some(agent),
            None => return NavOutcome::failure("launch", StatusCode::BAD_REQUEST),
        },
    };
    let field = |k: &str| request.get(k).and_then(Value::as_str).unwrap_or("");
    let confirmed = request.get("confirm").and_then(Value::as_bool) == Some(true);
    // The page's own Autobalance Splits (its browser's setting), when it sends one.
    let balance = request.get("autobalance").and_then(Value::as_bool);
    let sessions = state.bridge.list_sessions();
    let gone = || NavOutcome::failure("gone", StatusCode::CONFLICT);
    let all_blocks = || sessions.iter().flat_map(|s| s.windows.iter()).flat_map(|w| w.blocks.iter());
    let live_block = |page: &str| all_blocks().find(|b| same_page_id(&b.block_id, page) && b.exited.is_none());
    // New terminals start where the one being viewed is, when it belongs to that session.
    let cwd_in = |session: &SessionSnapshot| -> String {
        session
            .windows
            .iter()
            .flat_map(|w| w.blocks.iter())
            .find(|b| b.block_id == current)
            .map(|b| b.cwd.clone())
            .unwrap_or_else(|| session.cwd.clone())
    };
    let origin = (!session.permanent).then_some(session.block_id.as_str());
    match action {
        // The page focused a pane (in its own view): first in its window's focus order.
        "noteFocus" => match all_blocks().find(|b| same_page_id(&b.block_id, field("pane"))) {
            Some(b) => {
                let _ = state.bridge.note_focus(&b.block_id);
                NavOutcome::ok()
            }
            None => gone(),
        },
        // An exited pane opens too: its page shows the last screen.
        "open" => match all_blocks().find(|b| same_page_id(&b.block_id, field("pane"))) {
            Some(b) => NavOutcome::open(b.block_id.clone()),
            None => gone(),
        },
        // `cwd` (Go to Directory ▸ New Tab): an existing folder, given as an absolute path, where
        // the tab starts instead of the current pane's folder.
        "newTab" => {
            let Some(target) = sessions.iter().find(|s| same_page_id(&s.session_id, field("session"))) else {
                return gone();
            };
            let cwd = match request.get("cwd") {
                None | Some(Value::Null) => cwd_in(target),
                Some(Value::String(dir)) if std::path::Path::new(dir).is_absolute() && std::path::Path::new(dir).is_dir() => dir.clone(),
                Some(_) => return NavOutcome::failure("cwd", StatusCode::BAD_REQUEST),
            };
            if let Some(agent) = &agent {
                let place = json!({ "kind": "new_window", "session_id": target.session_id });
                return match state.launch_agent_terminal(agent, Some(&cwd), place) {
                    Ok(block) => NavOutcome::open(block),
                    Err(_) => NavOutcome::failure("create", StatusCode::CONFLICT),
                };
            }
            match state.bridge.new_tab(&target.session_id, Some(&cwd)) {
                Ok(block) => NavOutcome::open(block.block_id),
                Err(_) => NavOutcome::failure("create", StatusCode::CONFLICT),
            }
        }
        "newSession" => {
            let base = sessions
                .iter()
                .find(|s| s.windows.iter().any(|w| w.blocks.iter().any(|b| b.block_id == current)))
                .or_else(|| sessions.first());
            let cwd = base.map(|s| cwd_in(s));
            // The switcher's Create "name": the new session takes that name.
            let name = request.get("name").and_then(Value::as_str).map(str::trim).filter(|n| !n.is_empty());
            if name.is_some_and(|n| n.chars().count() > 128 || n.chars().any(char::is_control)) {
                return NavOutcome::failure("name", StatusCode::BAD_REQUEST);
            }
            let created = if let Some(agent) = &agent {
                state.launch_agent_terminal(agent, cwd.as_deref(), json!({ "kind": "new_session" })).ok()
            } else {
                state.bridge.create_session(cwd.as_deref()).ok().map(|b| b.block_id)
            };
            let Some(block) = created else {
                return NavOutcome::failure("create", StatusCode::CONFLICT);
            };
            if let Some((name, owner)) = name.zip(state.bridge.get_block(&block)) {
                let _ = state.bridge.set_session_label(&owner.session_id, name);
            }
            NavOutcome::open(block)
        }
        "closeTab" => {
            let Some((owner, window)) = sessions
                .iter()
                .find_map(|s| s.windows.iter().find(|w| same_page_id(&w.window_id, field("tab"))).map(|w| (s, w)))
            else {
                return gone();
            };
            let blocks: Vec<&BlockSnapshot> = window.blocks.iter().collect();
            if !confirmed {
                if let Some(check) = confirm_close(&blocks, 1, origin, false) {
                    return check;
                }
            }
            close_tab(state, owner, window, &blocks, current)
        }
        "closeSession" => {
            let Some(target) = sessions.iter().find(|s| same_page_id(&s.session_id, field("session"))) else {
                return gone();
            };
            let blocks: Vec<&BlockSnapshot> = target.windows.iter().flat_map(|w| w.blocks.iter()).collect();
            // A session holds several tabs: always confirmed, even when nothing runs.
            if !confirmed {
                return confirm_close(&blocks, target.windows.len(), origin, true).unwrap_or_else(gone);
            }
            if state.bridge.destroy_session(&target.session_id).is_err() {
                return gone();
            }
            after_close(state, &blocks, current, None)
        }
        "splitPane" => {
            let Some(anchor) = live_block(field("pane")) else { return gone() };
            // `direction` (the side the new pane goes: right, down, left, up), or the older
            // `axis` (columns: right, rows: down).
            let direction = match field("direction") {
                d @ ("right" | "down" | "left" | "up") => d,
                "" if field("axis") == "rows" => "down",
                "" => "right",
                _ => return NavOutcome::failure("request", StatusCode::BAD_REQUEST),
            };
            if let Some(agent) = &agent {
                let place = json!({ "kind": "split", "block_id": anchor.block_id, "direction": direction });
                return match state.launch_agent_terminal(agent, Some(&anchor.cwd), place) {
                    Ok(block) => {
                        state.autobalance(&anchor.window_id, balance);
                        NavOutcome::focus(block)
                    }
                    Err(_) => NavOutcome::failure("create", StatusCode::CONFLICT),
                };
            }
            match state.bridge.split_block(&anchor.block_id, direction) {
                Ok(block) => {
                    state.autobalance(&anchor.window_id, balance);
                    NavOutcome::focus(block.block_id)
                }
                Err(_) => NavOutcome::failure("create", StatusCode::CONFLICT),
            }
        }
        "closePane" => {
            let page = field("pane");
            let Some((owner, window)) = sessions.iter().find_map(|s| {
                s.windows
                    .iter()
                    .find(|w| w.blocks.iter().any(|b| same_page_id(&b.block_id, page)))
                    .map(|w| (s, w))
            }) else {
                return gone();
            };
            let Some(target) = window.blocks.iter().find(|b| same_page_id(&b.block_id, page)) else { return gone() };
            let live = window.blocks.iter().filter(|b| b.exited.is_none()).count();
            if live <= 1 {
                let blocks: Vec<&BlockSnapshot> = window.blocks.iter().collect();
                if !confirmed {
                    if let Some(check) = confirm_close(&blocks, 1, origin, false) {
                        return check;
                    }
                }
                return close_tab(state, owner, window, &blocks, current);
            }
            if !confirmed {
                if let Some(check) = confirm_close(&[target], 1, origin, false) {
                    return check;
                }
            }
            if state.bridge.close_block(&target.block_id).is_err() {
                return gone();
            }
            state.autobalance(&window.window_id, balance);
            state.end_workspace_sessions_from(&HashSet::from([target.block_id.clone()]));
            let next = state
                .bridge
                .list_sessions()
                .iter()
                .flat_map(|s| s.windows.iter())
                .find(|w| w.window_id == window.window_id)
                .and_then(focused_or_first);
            match next {
                Some(next) if target.block_id == current => NavOutcome::open(next),
                Some(next) => NavOutcome::focus(next),
                None => NavOutcome::ok(),
            }
        }
        // Zoom Pane, as the app's: the window's state, so the app and every page show it.
        // `enabled`: true, false, or absent to toggle. A tab's only pane cannot zoom.
        "zoomPane" => {
            let page = field("pane");
            let Some(window) = window_of_pane(&sessions, page) else { return gone() };
            let Some(target) = window.blocks.iter().find(|b| same_page_id(&b.block_id, page)) else { return gone() };
            let enabled = request.get("enabled").and_then(Value::as_bool);
            let zoomed_now = window.zoomed_block_id.as_deref() == Some(target.block_id.as_str());
            let wants = enabled.unwrap_or(!zoomed_now);
            if wants && window.blocks.len() < 2 {
                return NavOutcome::failure("zoom", StatusCode::CONFLICT);
            }
            match state.bridge.zoom_block(&target.block_id, Some(wants)) {
                Ok(_) => NavOutcome::ok(),
                Err(_) => gone(),
            }
        }
        // A divider dragged in the page: `divider` (the split's id in the tree), `ratio` (the
        // first part's share).
        "resizeDivider" => {
            let Some(ratio) = request.get("ratio").and_then(Value::as_f64).filter(|r| r.is_finite() && *r > 0.0 && *r < 1.0) else {
                return NavOutcome::failure("request", StatusCode::BAD_REQUEST);
            };
            let page = field("divider");
            let Some(split) = sessions
                .iter()
                .flat_map(|s| s.windows.iter())
                .find_map(|w| split_named(&w.layout, page).or_else(|| w.floating.iter().find_map(|l| split_named(&l.layout, page))))
            else {
                return gone();
            };
            match state.bridge.set_split_ratio(&split, ratio) {
                Ok(true) => NavOutcome::ok(),
                _ => gone(),
            }
        }
        // Balance Splits: `tab`, or the tab of `pane`.
        "balance" => {
            let window = sessions
                .iter()
                .flat_map(|s| s.windows.iter())
                .find(|w| !field("tab").is_empty() && same_page_id(&w.window_id, field("tab")))
                .or_else(|| window_of_pane(&sessions, field("pane")));
            let Some(window) = window else { return gone() };
            match state.bridge.balance_window(&window.window_id) {
                Ok(_) => NavOutcome::ok(),
                Err(_) => gone(),
            }
        }
        // Close Other Panes: every pane of `pane`'s tab but it, confirmed like a close.
        "closeOtherPanes" => {
            let page = field("pane");
            let Some(window) = window_of_pane(&sessions, page) else { return gone() };
            let Some(keep) = window.blocks.iter().find(|b| same_page_id(&b.block_id, page)) else { return gone() };
            let others: Vec<&BlockSnapshot> = window.blocks.iter().filter(|b| b.block_id != keep.block_id).collect();
            if others.is_empty() {
                return NavOutcome::ok();
            }
            if !confirmed {
                if let Some(check) = confirm_close(&others, 1, origin, false) {
                    return check;
                }
            }
            for block in &others {
                let _ = state.bridge.close_block(&block.block_id);
            }
            state.end_workspace_sessions_from(&others.iter().map(|b| b.block_id.clone()).collect());
            if others.iter().any(|b| b.block_id == current) {
                NavOutcome::open(keep.block_id.clone())
            } else {
                NavOutcome::focus(keep.block_id.clone())
            }
        }
        // Rename Session / Tab / Pane (the app's 128-character single line). An empty tab or pane
        // name gives the title back to the program; a session keeps a name.
        "renameSession" | "renameTab" | "renamePane" => {
            let Some(name) = request.get("name").and_then(Value::as_str).map(str::trim) else {
                return NavOutcome::failure("request", StatusCode::BAD_REQUEST);
            };
            if name.chars().count() > 128 || name.chars().any(char::is_control) || (action == "renameSession" && name.is_empty()) {
                return NavOutcome::failure("name", StatusCode::BAD_REQUEST);
            }
            let done = match action {
                "renameSession" => sessions
                    .iter()
                    .find(|s| same_page_id(&s.session_id, field("session")))
                    .map(|s| state.bridge.set_session_label(&s.session_id, name)),
                "renameTab" => sessions
                    .iter()
                    .flat_map(|s| s.windows.iter())
                    .find(|w| same_page_id(&w.window_id, field("tab")))
                    .map(|w| state.bridge.set_window_label(&w.window_id, name)),
                _ => all_blocks()
                    .find(|b| same_page_id(&b.block_id, field("pane")))
                    .map(|b| state.bridge.set_block_label(&b.block_id, name)),
            };
            match done {
                Some(Ok(())) => NavOutcome::ok(),
                _ => gone(),
            }
        }
        // Mute Tab / Unmute Tab: `muted`, or absent to toggle.
        "muteTab" => {
            let Some(window) = sessions.iter().flat_map(|s| s.windows.iter()).find(|w| same_page_id(&w.window_id, field("tab"))) else {
                return gone();
            };
            let muted = request.get("muted").and_then(Value::as_bool).unwrap_or(!window.muted);
            match state.bridge.set_window_muted(&window.window_id, muted) {
                Ok(muted) => NavOutcome::with(json!({ "muted": muted })),
                Err(_) => gone(),
            }
        }
        // A tab moved: Move Tab Up / Down and a drag along its session (`index` in the session),
        // Move Tab to ▸ a session and a drop on another session (`session`, `index` there, last
        // when absent), or to a new session (`newSession: true`; its only tab cannot).
        "moveTab" => {
            let Some((owner, window)) = sessions
                .iter()
                .find_map(|s| s.windows.iter().find(|w| same_page_id(&w.window_id, field("tab"))).map(|w| (s, w)))
            else {
                return gone();
            };
            let index = request.get("index").and_then(Value::as_u64).map(|i| i as usize);
            if request.get("newSession").and_then(Value::as_bool) == Some(true) {
                if owner.windows.len() < 2 {
                    return NavOutcome::failure("last", StatusCode::CONFLICT);
                }
                return match state.bridge.move_window(&window.window_id, None, None) {
                    Ok(dest) => NavOutcome::with(json!({ "session": page_id(&dest) })),
                    Err(_) => gone(),
                };
            }
            let to = if field("session").is_empty() {
                owner
            } else {
                match sessions.iter().find(|s| same_page_id(&s.session_id, field("session"))) {
                    Some(s) => s,
                    None => return gone(),
                }
            };
            if to.session_id == owner.session_id {
                let mut order: Vec<String> = owner.windows.iter().map(|w| w.window_id.clone()).filter(|id| *id != window.window_id).collect();
                let at = index.unwrap_or(order.len()).min(order.len());
                order.insert(at, window.window_id.clone());
                return match state.bridge.reorder_windows(&owner.session_id, &order) {
                    Ok(_) => NavOutcome::ok(),
                    Err(_) => gone(),
                };
            }
            match state.bridge.move_window(&window.window_id, Some(&to.session_id), index) {
                Ok(dest) => NavOutcome::with(json!({ "session": page_id(&dest) })),
                Err(_) => gone(),
            }
        }
        // Move Session Up / Down and a session dragged in the sidebar: `index` among the sessions.
        "moveSession" => {
            let Some(target) = sessions.iter().find(|s| same_page_id(&s.session_id, field("session"))) else {
                return gone();
            };
            let Some(index) = request.get("index").and_then(Value::as_u64).map(|i| i as usize) else {
                return NavOutcome::failure("request", StatusCode::BAD_REQUEST);
            };
            let mut order: Vec<String> = sessions.iter().map(|s| s.session_id.clone()).filter(|id| *id != target.session_id).collect();
            order.insert(index.min(order.len()), target.session_id.clone());
            match state.bridge.reorder_sessions(&order) {
                Ok(_) => NavOutcome::ok(),
                Err(_) => gone(),
            }
        }
        // A pane dragged onto another pane of its tab: `edge` left / right / up / down puts it on
        // that side, `swap` (the middle) trades their places.
        "movePane" => {
            let page = field("pane");
            let Some(window) = window_of_pane(&sessions, page) else { return gone() };
            let find = |p: &str| window.blocks.iter().find(|b| same_page_id(&b.block_id, p));
            let (Some(moved), Some(target)) = (find(page), find(field("target"))) else { return gone() };
            if moved.block_id == target.block_id {
                return NavOutcome::failure("request", StatusCode::BAD_REQUEST);
            }
            let result = match field("edge") {
                "swap" | "" => state.bridge.swap_blocks(&moved.block_id, &target.block_id),
                edge @ ("left" | "right" | "up" | "down") => state.bridge.move_block(&moved.block_id, &target.block_id, edge),
                _ => return NavOutcome::failure("request", StatusCode::BAD_REQUEST),
            };
            match result {
                Ok(()) => NavOutcome::focus(moved.block_id.clone()),
                Err(_) => gone(),
            }
        }
        // Copy Web Shell Link: the permanent link that opens at `pane` (owners of the permanent
        // Web Shell only; a page opened from Feishu never sees its token). A path: the page puts
        // its own origin in front.
        "webShellLink" => {
            let web = state.web_shell_state();
            let (true, true, Some(token)) = (session.permanent, web.enabled, web.active_token) else {
                return NavOutcome::failure("unavailable", StatusCode::CONFLICT);
            };
            let pane = all_blocks().find(|b| same_page_id(&b.block_id, field("pane"))).map(|b| page_id(&b.block_id));
            let mut link = format!("/w?token={token}");
            if let Some(pane) = pane {
                link.push_str(&format!("&pane={pane}"));
            }
            NavOutcome::with(json!({ "link": link }))
        }
        // The page's preferences: `changes` maps keys to a value or null (back to the desktop's).
        "setPrefs" => match state.set_web_prefs(request.get("changes").unwrap_or(&Value::Null)) {
            Ok(prefs) => NavOutcome::with(json!({ "prefs": prefs })),
            Err(rejected) => NavOutcome {
                key: Some(rejected.key),
                ..NavOutcome::failure(
                    rejected.error,
                    if rejected.error == "save" { StatusCode::INTERNAL_SERVER_ERROR } else { StatusCode::BAD_REQUEST },
                )
            },
        },
        // Float Pane (⌥⌘↩): a tiled pane into a floating layer, at `frame` ({x, y, w, h} in fractions
        // of the floating canvas, as the page measured where it was) or where it was tiled.
        "floatPane" => {
            let Some(target) = live_block(field("pane")) else { return gone() };
            match state.bridge.float_block(&target.block_id, nav_frame(request.get("frame"))) {
                Ok(layer) => NavOutcome { focus: Some(target.block_id.clone()), ..NavOutcome::with(json!({ "layer": page_id(&layer) })) },
                Err(e) => more::refusal(&e).unwrap_or_else(|| NavOutcome::failure("float", StatusCode::CONFLICT)),
            }
        }
        // Dock Pane: back into the tiled layout (beside the panes it left, else on `direction`'s
        // side of the first pane: the page sends the app's best fit).
        "dockPane" => {
            let Some(target) = all_blocks().find(|b| same_page_id(&b.block_id, field("pane"))) else { return gone() };
            let direction = Some(field("direction")).filter(|d| matches!(*d, "right" | "down" | "left" | "up"));
            match state.bridge.dock_block(&target.block_id, direction) {
                Ok(()) => NavOutcome::focus(target.block_id.clone()),
                Err(e) => more::refusal(&e).unwrap_or_else(|| NavOutcome::failure("dock", StatusCode::CONFLICT)),
            }
        }
        // New Floating Pane: a shell in a new layer, where the page's split right would have put it.
        "newFloatingPane" => {
            let Some(anchor) = live_block(field("pane")) else { return gone() };
            match state.bridge.new_floating_block(&anchor.block_id, nav_frame(request.get("frame"))) {
                Ok(block) => NavOutcome::focus(block.block_id),
                Err(e) => more::refusal(&e).unwrap_or_else(|| NavOutcome::failure("create", StatusCode::CONFLICT)),
            }
        }
        // A layer moved, resized, minimized or restored: `layers: [{id, x?, y?, w?, h?, minimized?}]`.
        "setLayers" => {
            let Some(list) = request.get("layers").and_then(Value::as_array) else {
                return NavOutcome::failure("request", StatusCode::BAD_REQUEST);
            };
            let mut changes = Vec::new();
            for item in list {
                let page = item.get("id").and_then(Value::as_str).unwrap_or("");
                let Some(layer) = sessions
                    .iter()
                    .flat_map(|s| s.windows.iter())
                    .flat_map(|w| w.floating.iter())
                    .find(|l| same_page_id(&l.layer_id, page))
                else {
                    return gone();
                };
                let minimized = item.get("minimized").and_then(Value::as_bool);
                changes.push((layer.layer_id.clone(), nav_frame(Some(item)), minimized));
            }
            match state.bridge.set_layers(&changes) {
                Ok(()) => NavOutcome::ok(),
                Err(e) => more::refusal(&e).unwrap_or_else(gone),
            }
        }
        // Close Other Tabs: every other tab of `tab`'s session, confirmed as closing them would be.
        "closeOtherTabs" => {
            let Some((owner, keep)) = sessions
                .iter()
                .find_map(|s| s.windows.iter().find(|w| same_page_id(&w.window_id, field("tab"))).map(|w| (s, w)))
            else {
                return gone();
            };
            let others: Vec<&fugue_protocol::WindowSnapshot> = owner.windows.iter().filter(|w| w.window_id != keep.window_id).collect();
            if others.is_empty() {
                return NavOutcome::ok();
            }
            let blocks: Vec<&BlockSnapshot> = others.iter().flat_map(|w| w.blocks.iter()).collect();
            if !confirmed {
                if let Some(check) = confirm_close(&blocks, others.len(), origin, false) {
                    return check;
                }
            }
            for w in &others {
                let _ = state.bridge.close_window(&w.window_id);
            }
            state.end_workspace_sessions_from(&blocks.iter().map(|b| b.block_id.clone()).collect());
            if blocks.iter().any(|b| b.block_id == current) {
                return after_close(state, &blocks, current, Some(owner));
            }
            NavOutcome::ok()
        }
        // Move Pane to Tab (`tab`) or Move Pane to New Tab (no `tab`; a tab's only pane cannot).
        "movePaneToTab" => {
            let page = field("pane");
            let Some(window) = window_of_pane(&sessions, page) else { return gone() };
            let Some(moved) = window.blocks.iter().find(|b| same_page_id(&b.block_id, page)) else { return gone() };
            let to = match field("tab") {
                "" => None,
                tab => match sessions.iter().flat_map(|s| s.windows.iter()).find(|w| same_page_id(&w.window_id, tab)) {
                    Some(w) if w.window_id != window.window_id => Some(w.window_id.clone()),
                    Some(_) => return NavOutcome::failure("request", StatusCode::BAD_REQUEST),
                    None => return gone(),
                },
            };
            if to.is_none() && window.blocks.len() < 2 {
                return NavOutcome::failure("last", StatusCode::CONFLICT);
            }
            match state.bridge.move_block_to_window(&moved.block_id, to.as_deref()) {
                Ok(dest) => NavOutcome::with(json!({ "tab": page_id(&dest), "pane": page_id(&moved.block_id) })),
                Err(e) => more::refusal(&e).unwrap_or_else(gone),
            }
        }
        // Relay to Agent (⌥⌘R): the handoff packet the app builds, built here from the pane's
        // terminal, its agent's transcript and the folder's git state, then handed to `target` in
        // a split, a new tab or a sibling pane (`sibling`).
        "relay" => match relay::perform(state, request) {
            Ok(outcome) => outcome,
            Err(error) => NavOutcome::failure(error, StatusCode::CONFLICT),
        },
        // Return Findings to the pane's relay partner, and Compare Claude Code & Codex
        // Side-by-Side (`relay`).
        "relayReturn" => match relay::perform_return(state, request) {
            Ok(outcome) => outcome,
            Err(error) => NavOutcome::failure(error, StatusCode::CONFLICT),
        },
        "relayCompare" => match relay::perform_compare(state, request) {
            Ok(outcome) => outcome,
            Err(error) => NavOutcome::failure(error, StatusCode::CONFLICT),
        },
        // Go to Directory and Insert Path: the folders (and files) in `path` (`~` is home)
        // starting with `prefix`.
        "listDirs" => match state.bridge.list_dirs(field("path"), field("prefix")) {
            Ok(Value::Object(listing)) => NavOutcome::with(Value::Object(listing)),
            _ => NavOutcome::failure("path", StatusCode::BAD_REQUEST),
        },
        _ => NavOutcome::failure("action", StatusCode::BAD_REQUEST),
    }
}

/// A floating frame from the page, `{x, y, w, h}` in fractions of the floating canvas.
fn nav_frame(v: Option<&Value>) -> Option<(f64, f64, f64, f64)> {
    let v = v?;
    let f = |k: &str| v.get(k).and_then(Value::as_f64).filter(|n| n.is_finite());
    Some((f("x")?, f("y")?, f("w")?, f("h")?))
}

/// The window (tab) that holds the pane the page calls `page`.
fn window_of_pane<'a>(sessions: &'a [SessionSnapshot], page: &str) -> Option<&'a fugue_protocol::WindowSnapshot> {
    if page.trim().is_empty() {
        return None;
    }
    sessions
        .iter()
        .flat_map(|s| s.windows.iter())
        .find(|w| w.blocks.iter().any(|b| same_page_id(&b.block_id, page)))
}

/// The id of the split the page calls `page`, if `layout` has it.
fn split_named(layout: &LayoutNode, page: &str) -> Option<String> {
    match layout {
        LayoutNode::Terminal { .. } => None,
        LayoutNode::Split { split_id, first, second, .. } => {
            if !page.trim().is_empty() && same_page_id(split_id, page) {
                Some(split_id.clone())
            } else {
                split_named(first, page).or_else(|| split_named(second, page))
            }
        }
    }
}

/// Asks the page to confirm when the target runs anything besides an idle shell or holds the
/// terminal a Feishu workspace session was opened from; `None` lets the close go ahead.
fn confirm_close(blocks: &[&BlockSnapshot], tabs: usize, origin: Option<&str>, always: bool) -> Option<NavOutcome> {
    let programs: Vec<Value> = blocks
        .iter()
        .filter(|b| b.exited.is_none())
        .filter_map(|b| {
            let activity = b.activity.as_ref();
            let state = match activity.map(|a| a.phase) {
                Some(fugue_protocol::Phase::Blocked) => "blocked",
                Some(fugue_protocol::Phase::Working) => "working",
                Some(p) if p.is_attention() && !activity.is_some_and(|a| a.seen) => "unseen",
                _ if SHELLS.contains(&program_of(b).as_str()) || program_of(b).is_empty() => return None,
                _ => "running",
            };
            Some(json!({ "name": program_of(b), "state": state }))
        })
        .collect();
    let ends_web_session = origin.is_some_and(|o| blocks.iter().any(|b| b.block_id == o));
    if programs.is_empty() && !ends_web_session && !always {
        return None;
    }
    Some(NavOutcome {
        error: Some("confirm"),
        status: StatusCode::CONFLICT,
        confirm: Some(json!({ "programs": programs, "tabs": tabs, "endsWebSession": ends_web_session })),
        ..NavOutcome::ok()
    })
}

/// After closing `blocks`: Feishu workspace sessions opened from them end, and a page that
/// showed one of them goes to another terminal (of `prefer`'s session first).
/// Closes a tab as the app's `closeTab` does: a session's last tab ends the session
/// (`closeSession`), which may be the last one: the app's window then closes, and this page shows
/// its terminal closed (the permanent link's `/w` starts a new session, as the app's Dock icon
/// opens a new window).
fn close_tab(state: &WebTerminalState, owner: &SessionSnapshot, window: &fugue_protocol::WindowSnapshot, blocks: &[&BlockSnapshot], current: &str) -> NavOutcome {
    let closed = if owner.windows.len() <= 1 {
        state.bridge.destroy_session(&owner.session_id)
    } else {
        state.bridge.close_window(&window.window_id)
    };
    if closed.is_err() {
        return NavOutcome::failure("gone", StatusCode::CONFLICT);
    }
    after_close(state, blocks, current, Some(owner))
}

fn after_close(state: &WebTerminalState, blocks: &[&BlockSnapshot], current: &str, prefer: Option<&SessionSnapshot>) -> NavOutcome {
    let closed: HashSet<String> = blocks.iter().map(|b| b.block_id.clone()).collect();
    state.end_workspace_sessions_from(&closed);
    if !closed.contains(current) {
        return NavOutcome::ok();
    }
    let sessions = state.bridge.list_sessions();
    let preferred = prefer.and_then(|p| sessions.iter().find(|s| s.session_id == p.session_id));
    let next = preferred
        .into_iter()
        .chain(sessions.iter())
        .find_map(|s| {
            let window = s
                .active_window_id
                .as_ref()
                .and_then(|id| s.windows.iter().find(|w| &w.window_id == id))
                .or_else(|| s.windows.first())?;
            focused_or_first(window)
        });
    match next {
        Some(next) => NavOutcome::open(next),
        None => NavOutcome::ok(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;


    /// The served page is `index.html.gz`; its reviewable source is `apps/web/index.html`.
    /// The page as `scripts/build-web-shell.sh` ships it: the source without its whole-line
    /// comments (a line that is only a `//` comment inside <script>, or only a `/* … */` comment
    /// inside <style>); section markers (`// ── …`) stay.
    fn served_page(source: &str) -> String {
        let mut mode: Option<&str> = None;
        let mut out: Vec<&str> = Vec::new();
        for line in source.split('\n') {
            let text = line.trim();
            if text.starts_with("<script") {
                mode = Some("js");
            } else if text.starts_with("<style") {
                mode = Some("css");
            }
            if mode == Some("js") && text.starts_with("//") && !text.starts_with("// ──") {
                continue;
            }
            if mode == Some("css") && text.starts_with("/*") && text.ends_with("*/") {
                continue;
            }
            out.push(line);
            if text.contains("</script>") || text.contains("</style>") {
                mode = None;
            }
        }
        out.join("\n")
    }

    #[test]
    fn page_gz_matches_its_source() {
        let source = served_page(include_str!("../../../../apps/web/index.html"));
        let page = String::from_utf8(gunzip(TEMPLATE_GZ).expect("index.html.gz unzips")).expect("utf-8 page");
        assert!(
            page == source,
            "shared/resources/WebTerminalAssets/index.html.gz differs from apps/web/index.html: run `sh scripts/build-web-shell.sh`"
        );
    }

    /// The palette as `scripts/build-web-shell.sh` ships it: `served_page`'s `//` rule over the
    /// whole file.
    fn served_palette(source: &str) -> String {
        source
            .split('\n')
            .filter(|line| {
                let text = line.trim();
                !(text.starts_with("//") && !text.starts_with("// ──"))
            })
            .collect::<Vec<_>>()
            .join("\n")
    }

    #[test]
    fn palette_gz_matches_its_source() {
        let source = served_palette(include_str!("../../../../apps/web/palette.js"));
        let served = String::from_utf8(gunzip(PALETTE_GZ).expect("fugue-palette.js.gz unzips")).expect("utf-8 palette");
        assert!(
            served == source,
            "shared/resources/WebTerminalAssets/fugue-palette.js.gz differs from apps/web/palette.js: run `sh scripts/build-web-shell.sh`"
        );
    }

    /// A server the app never attached to still lists the app's themes, and serves each program's
    /// tile; a catalog the app handed over wins.
    #[tokio::test]
    async fn the_page_has_the_apps_themes_and_program_icons_without_the_app() {
        let page = |appearance: Option<&WebShellAppearance>| {
            render_terminal_page(&PageParams {
                title: "t".into(),
                writable: true,
                mobile_mode: "buffer",
                ws_query: "?token=abc",
                nav_token: Some("abc"),
                permanent: true,
                prefix: "",
                zh: false,
                appearance,
                prefs: &json!({ "rev": 0, "desktop": {}, "web": {} }),
                first_tree: None,
            address: None,
            })
        };
        let themes_of = |html: &str| -> Vec<Value> {
            let start = html.find("var __THEMES__=").unwrap() + "var __THEMES__=".len();
            let end = start + html[start..].find(";\n").unwrap();
            serde_json::from_str::<Value>(&html[start..end]).unwrap().as_array().unwrap().clone()
        };
        let builtin = themes_of(&page(None));
        assert!(builtin.len() > 10, "{} themes", builtin.len());
        assert_eq!(builtin[0]["id"], "merino-dark");
        assert!(builtin.iter().any(|t| t["id"] == "merino-light" && t["a"] == "l"));
        assert_eq!(builtin[0]["c"].as_array().map(Vec::len), Some(15));
        let empty = WebShellAppearance { themes: json!([]), desktop_theme_id: "merino-dark".into(), defaults: Map::new() };
        assert_eq!(themes_of(&page(Some(&empty))).len(), builtin.len(), "an empty catalog from the app keeps the server's");
        let own = WebShellAppearance { themes: json!([{ "id": "t1" }]), desktop_theme_id: "t1".into(), defaults: Map::new() };
        assert_eq!(themes_of(&page(Some(&own))), vec![json!({ "id": "t1" })]);

        let mut params = HashMap::new();
        params.insert("name".to_string(), "icon-codex-d.png".to_string());
        let resp = serve_asset(Path(params), RawQuery(None), HeaderMap::new()).await;
        assert_eq!(resp.status(), StatusCode::OK);
        assert_eq!(resp.headers()[header::CONTENT_TYPE], "image/svg+xml");
        let body = axum::body::to_bytes(resp.into_body(), usize::MAX).await.unwrap();
        assert_eq!(std::str::from_utf8(&body).unwrap(), icons::tile_svg("codex", true));
    }

    /// The page's icons are the Fugue app icon: the tab's (light and dark in one SVG, its data:
    /// pictures allowed by its own CSP), the home screen's, and the manifest's, each served with
    /// its type; the manifest names them under the mount prefix.
    #[tokio::test]
    async fn the_page_icons_are_the_fugue_app_icon() {
        for (name, ty) in [
            ("favicon.svg", "image/svg+xml"),
            ("touch-icon.png", "image/png"),
            ("fugue-192.png", "image/png"),
            ("fugue-512.png", "image/png"),
            ("fugue-maskable-512.png", "image/png"),
        ] {
            let params = HashMap::from([("name".to_string(), name.to_string())]);
            let resp = serve_asset(Path(params), RawQuery(None), HeaderMap::new()).await;
            assert_eq!(resp.status(), StatusCode::OK, "{name}");
            assert_eq!(resp.headers()[header::CONTENT_TYPE], ty, "{name}");
            let csp = resp.headers()[header::CONTENT_SECURITY_POLICY].to_str().unwrap().to_string();
            let body = axum::body::to_bytes(resp.into_body(), usize::MAX).await.unwrap();
            if name.ends_with(".png") {
                assert!(body.starts_with(b"\x89PNG"), "{name}");
            } else {
                let svg = std::str::from_utf8(&body).unwrap();
                assert_eq!(svg.matches("href=\"data:image/png;base64,").count(), 2, "light and dark");
                assert!(svg.contains("prefers-color-scheme:dark"));
                assert!(csp.contains("img-src data:") && csp.contains("style-src 'unsafe-inline'"), "{csp}");
            }
        }
        assert!(FAVICON_DATA_URI.starts_with("data:image/png;base64,iVBOR"), "the error pages' inline PNG");
        let resp = serve_manifest(OriginalUri("/t/mac-1/manifest.json".parse().unwrap())).await;
        let body = axum::body::to_bytes(resp.into_body(), usize::MAX).await.unwrap();
        let manifest: Value = serde_json::from_slice(&body).unwrap();
        let icons = manifest["icons"].as_array().unwrap();
        assert_eq!(icons.len(), 3);
        assert_eq!(icons[0]["src"], "/t/mac-1/_assets/fugue-192.png");
        assert!(icons.iter().any(|i| i["purpose"] == "maskable" && i["sizes"] == "512x512"));
    }

    /// A burst of output pieces is one message; a pause ends it, and so does a frame that is not
    /// output (handed back, in order); a program that never pauses is sent every `OUTPUT_HOLD`.
    /// (Paused clock: timers fire in order, whatever the machine's load.)
    #[tokio::test(start_paused = true)]
    async fn a_burst_of_output_is_gathered_into_one_message() {
        let (tx, mut rx) = mpsc::channel::<Frame>(64);
        for k in 0..20u8 {
            tx.send(Frame::pty_output(1, k as u64, &[b'a' + k; 1024])).await.unwrap();
        }
        tx.send(Frame::new(FrameKind::BlockMeta, 1, b"{}".as_slice())).await.unwrap();
        tx.send(Frame::pty_output(1, 99, b"after")).await.unwrap();
        let mut out = Vec::new();
        let held = gather_output(&mut rx, &mut out).await;
        assert_eq!(out.len(), 20 * 1024);
        assert_eq!((out[0], out[out.len() - 1]), (b'a', b'a' + 19));
        assert_eq!(held.map(|f| f.kind), Some(FrameKind::BlockMeta));
        let mut rest = Vec::new();
        assert!(gather_output(&mut rx, &mut rest).await.is_none());
        assert_eq!(rest, b"after");

        // Pieces a moment apart, as a terminal reads one write: one message; then a pause.
        let feeder = tx.clone();
        tokio::spawn(async move {
            for k in 0..6 {
                tokio::time::sleep(if k == 4 { OUTPUT_GAP * 2 } else { OUTPUT_GAP / 2 }).await;
                feeder.send(Frame::pty_output(1, 0, b"piece")).await.unwrap();
            }
        });
        let mut burst = b"piece".to_vec();
        gather_output(&mut rx, &mut burst).await;
        assert_eq!(burst, b"piece".repeat(5));
        let next = rx.recv().await.unwrap();
        assert_eq!(next.unpack_pty_output().unwrap().1, b"piece");

        // A program that writes without pause: sent after OUTPUT_HOLD.
        let feeder = tx.clone();
        tokio::spawn(async move {
            while feeder.send(Frame::pty_output(1, 0, b"x")).await.is_ok() {
                tokio::time::sleep(OUTPUT_GAP / 4).await;
            }
        });
        let started = tokio::time::Instant::now();
        let mut endless = Vec::new();
        gather_output(&mut rx, &mut endless).await;
        assert_eq!(started.elapsed(), OUTPUT_HOLD);
        assert!(endless.len() > 10, "{}", endless.len());
    }

    #[tokio::test]
    async fn the_palette_is_served_with_the_integrity_the_page_names() {
        use base64::Engine;
        use sha2::{Digest, Sha384};
        let html = render_terminal_page(&PageParams {
            title: "t".into(),
            writable: true,
            mobile_mode: "buffer",
            ws_query: "?token=abc",
            nav_token: Some("abc"),
            permanent: true,
            prefix: "",
            zh: false,
            appearance: None,
            prefs: &json!({ "rev": 0, "desktop": {}, "web": {} }),
            first_tree: None,
            address: None,
        });
        let sri = palette_integrity();
        assert!(sri.starts_with("sha384-"), "{sri}");
        assert!(html.contains(&format!("var _WB_PALETTE_SRI=\"{sri}\";")), "the page names the palette's SRI");

        let resp = serve_palette(&HeaderMap::new(), None);
        assert_eq!(resp.status(), StatusCode::OK);
        assert_eq!(resp.headers()[header::CONTENT_TYPE], "application/javascript; charset=utf-8");
        assert_eq!(resp.headers()[header::CACHE_CONTROL], "no-cache", "revalidated on every use");
        let etag = resp.headers()[header::ETAG].to_str().unwrap().to_string();
        assert!(etag.starts_with("\"palette-") && etag.len() == "\"palette-\"".len() + 16, "{etag}");
        let body = axum::body::to_bytes(resp.into_body(), usize::MAX).await.unwrap();
        let digest = format!("sha384-{}", base64::engine::general_purpose::STANDARD.encode(Sha384::digest(&body)));
        assert_eq!(digest, sri, "the served bytes are the ones the SRI names");

        let mut gz = HeaderMap::new();
        gz.insert(header::ACCEPT_ENCODING, "gzip, br".parse().unwrap());
        let resp = serve_palette(&gz, None);
        assert_eq!(resp.headers()[header::CONTENT_ENCODING], "gzip");
        let body = axum::body::to_bytes(resp.into_body(), usize::MAX).await.unwrap();
        assert_eq!(&body[..], PALETTE_GZ);

        let mut cached = HeaderMap::new();
        cached.insert(header::IF_NONE_MATCH, etag.parse().unwrap());
        assert_eq!(serve_palette(&cached, None).status(), StatusCode::NOT_MODIFIED);

        // Asked for by its version, as the page does (its SRI's letters and digits), it is kept.
        let own = format!("v={}", asset_version(&sri));
        assert!(own.starts_with("v=sha384") && own.len() > 60, "{own}");
        let cache = |query: &str| serve_palette(&HeaderMap::new(), Some(query)).headers()[header::CACHE_CONTROL].to_str().unwrap().to_string();
        assert_eq!(cache(&own), IMMUTABLE);
        assert_eq!(cache("v=sha384older"), "no-cache", "a page from before an upgrade");
        assert!(html.contains("'/fugue-palette.js?v='+_WB_PALETTE_SRI.replace(/\\W/g,'')"));
    }

    /// A long answer goes compressed to a page that takes it, and unpacks to the same JSON.
    #[test]
    fn long_answers_go_compressed() {
        let answer = json!({ "ok": true, "transcript": { "turns": vec![json!({ "id": "a1", "text": "It builds. 可以了" }); 200] } });
        let (packed, gzipped) = nav_body(&answer, true);
        assert!(gzipped && packed.len() * 10 < answer.to_string().len());
        assert_eq!(serde_json::from_slice::<Value>(&gunzip(&packed).unwrap()).unwrap(), answer);
        assert_eq!(nav_body(&answer, false), (answer.to_string().into_bytes(), false));
        assert_eq!(nav_body(&json!({ "ok": true }), true), (br#"{"ok":true}"#.to_vec(), false), "one packet either way");
    }

    struct PrefsBridge;

    impl ServerBridge for PrefsBridge {
        fn list_sessions(&self) -> Vec<SessionSnapshot> {
            Vec::new()
        }
        fn get_block(&self, _: &str) -> Option<BlockSnapshot> {
            None
        }
        fn create_block(&self, _: Option<&str>, _: Option<&str>, _: Option<Vec<String>>, _: Option<String>) -> anyhow::Result<BlockSnapshot> {
            anyhow::bail!("not here")
        }
        fn write_block(&self, _: &str, _: &[u8]) -> anyhow::Result<()> {
            Ok(())
        }
        fn resize_block(&self, _: &str, _: u16, _: u16) -> anyhow::Result<()> {
            Ok(())
        }
        fn capture_plain(&self, _: &str, _: bool) -> anyhow::Result<String> {
            Ok(String::new())
        }
        fn capture_viewport(&self, _: &str, _: bool) -> anyhow::Result<String> {
            Ok(String::new())
        }
        fn capture_vt(&self, _: &str) -> anyhow::Result<Vec<u8>> {
            Ok(Vec::new())
        }
        fn subscribe_raw_output(&self, _: &str) -> anyhow::Result<tokio::sync::broadcast::Receiver<Vec<u8>>> {
            anyhow::bail!("not here")
        }
    }

    fn prefs_dir() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("fugue-web-prefs-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// An open page (owner or not): what it is sent.
    fn open_page(state: &WebTerminalState, workspace: bool) -> mpsc::UnboundedReceiver<ConnCommand> {
        let (tx, rx) = mpsc::unbounded_channel();
        let id = state.next_conn.fetch_add(1, Ordering::Relaxed);
        state.conns.lock().insert(
            id,
            LiveConn { block_id: "block:A".into(), token: "t".into(), permanent: false, writable: workspace, workspace, sub_id: id, tx },
        );
        rx
    }

    fn controls(rx: &mut mpsc::UnboundedReceiver<ConnCommand>) -> Vec<Value> {
        let mut out = Vec::new();
        while let Ok(command) = rx.try_recv() {
            if let ConnCommand::Control(text) = command {
                out.push(serde_json::from_str(&text).unwrap());
            }
        }
        out
    }

    /// A writable page connected to `block:A` in `mode`: its id and what it is sent.
    fn grid_page(state: &WebTerminalState, mode: GridMode, others: bool) -> (u64, mpsc::UnboundedReceiver<ConnCommand>) {
        let (tx, rx) = mpsc::unbounded_channel();
        let id = state.next_conn.fetch_add(1, Ordering::Relaxed);
        state.conns.lock().insert(
            id,
            LiveConn { block_id: "block:A".into(), token: "t".into(), permanent: false, writable: true, workspace: true, sub_id: id, tx },
        );
        state.grid_connect("block:A", id, mode, others);
        (id, rx)
    }

    fn grid_types(rx: &mut mpsc::UnboundedReceiver<ConnCommand>) -> Vec<String> {
        controls(rx).iter().map(|c| c["type"].as_str().unwrap_or_default().to_string()).collect()
    }

    /// Showing or focusing a terminal on a page (`grid_take`) gives the page the grid, as the app's
    /// window used last takes the PTY size: the page that held it is pinned, a page whose user
    /// picked Follow keeps following, and a read-only page changes nothing.
    #[test]
    fn grid_take_claims_the_grid_but_not_for_a_follower() {
        let state = WebTerminalState::new(Arc::new(PrefsBridge));
        let take = r#"{"type":"grid_take"}"#;
        let mut window = (Instant::now(), 0u32);
        let (first, mut first_rx) = grid_page(&state, GridMode::Auto, false);
        assert!(state.grid_is_owner("block:A", first));
        let (second, mut second_rx) = grid_page(&state, GridMode::Auto, true);
        assert!(!state.grid_is_owner("block:A", second), "a page that only opened does not take the grid");
        grid_types(&mut first_rx);

        handle_client_message(&state, "block:A", second, true, take, &mut window);
        assert!(state.grid_is_owner("block:A", second));
        assert_eq!(grid_types(&mut second_rx), vec!["grid_owner"]);
        let pins = controls(&mut first_rx);
        assert_eq!(pins.len(), 1);
        assert_eq!((pins[0]["type"].as_str(), pins[0]["cols"].as_u64(), pins[0]["rows"].as_u64()), (Some("grid_pin"), Some(80), Some(24)));

        // Taken again while it holds the grid: nothing to tell anyone.
        handle_client_message(&state, "block:A", second, true, take, &mut window);
        assert!(grid_types(&mut second_rx).is_empty());
        assert!(grid_types(&mut first_rx).is_empty());

        // The app resized the PTY (a size no page asked for): it has the grid; a take gets it back.
        state.grid_note_size("block:A", 90, 30);
        assert!(!state.grid_is_owner("block:A", second));
        handle_client_message(&state, "block:A", second, true, take, &mut window);
        assert!(state.grid_is_owner("block:A", second));
        assert_eq!(grid_types(&mut second_rx), vec!["grid_owner"]);
        assert!(grid_types(&mut first_rx).is_empty(), "no page held it: nobody is pinned");

        // A page that picked Follow keeps following.
        let (follower, mut follower_rx) = grid_page(&state, GridMode::Follow, true);
        grid_types(&mut follower_rx);
        handle_client_message(&state, "block:A", follower, true, take, &mut window);
        assert!(state.grid_is_owner("block:A", second));
        assert!(grid_types(&mut follower_rx).is_empty());
        assert!(grid_types(&mut second_rx).is_empty());

        // A read-only page cannot take it.
        handle_client_message(&state, "block:A", first, false, take, &mut window);
        assert!(state.grid_is_owner("block:A", second));

        // Follow, then Auto-fit, then a take: the explicit claim ended following.
        handle_client_message(&state, "block:A", follower, true, r#"{"type":"grid_mode","mode":"owner"}"#, &mut window);
        assert!(state.grid_is_owner("block:A", follower));
        assert_eq!(grid_types(&mut second_rx), vec!["grid_pin"]);
        handle_client_message(&state, "block:A", second, true, take, &mut window);
        assert!(state.grid_is_owner("block:A", second));
        assert_eq!(grid_types(&mut follower_rx), vec!["grid_owner", "grid_pin"]);
    }

    #[test]
    fn the_prefs_schema_takes_what_the_page_has_and_nothing_else() {
        use web_shell::valid_pref;
        for (key, value) in [
            ("colorScheme", json!("dark")),
            ("lightTheme", json!("lavender-postcard")),
            ("darkTheme", json!("Merino_dark.2")),
            ("fontFamily", json!("JetBrains Mono")),
            ("fontSize", json!(8)),
            ("fontSize", json!(64.0)),
            ("lineHeight", json!(-25)),
            ("charSpacing", json!(12.5)),
            ("charSpacingUnit", json!("%")),
            ("paddingX", json!(0)),
            ("paddingY", json!(48)),
            ("cursorStyle", json!("underline")),
            ("cursorBlink", json!("custom")),
            ("blinkMs", json!(2000)),
            ("blinkMs", json!(500.0)),
            ("tabStyle", json!("left")),
            ("paneStyle", json!("compact")),
            ("paneHeaders", json!(false)),
            ("confirmPaste", json!(true)),
            ("activityInTabs", json!(true)),
            ("animation", json!("off")),
            ("language", json!("zh-Hans")),
            ("status.working.enabled", json!(false)),
            ("status.done.badge", json!(true)),
            ("status.done.sound", json!(true)),
            ("status.blocked.soundChoice", json!("attention")),
            ("playSounds", json!(false)),
            ("shortcuts", json!({ "zoomPane": "⌥⌘Z", "find": "" })),
            ("lineHeight", json!(-50)),
            ("lineHeight", json!(200)),
            ("interfaceStyle", json!("glass")),
            ("tint", json!(false)),
            ("selectionFg", json!("cellBackground")),
            ("selectionBg", json!("cellForeground")),
            ("copyOnSelect", json!(true)),
            ("ligatures", json!(false)),
            ("boldItalic", json!("ifFontHasThem")),
            ("forceCursor", json!(true)),
            ("optionKey", json!("leftSendsAlt")),
            ("autobalance", json!(false)),
            ("focusFollowsMouse", json!(true)),
            ("activeBorder", json!(true)),
            ("activeBorderColor", json!("custom")),
            ("activeBorderHex", json!("#4c8bF5")),
            ("activeBorderOpacity", json!(0.15)),
            ("activeBorderAnimation", json!("move")),
            ("textContrast", json!(false)),
            ("tabIconCount", json!(0)),
            ("tabIconCount", json!(5)),
            ("tabIconColor", json!("activePanes")),
            ("sidebarTextSize", json!(15)),
            ("inactiveFade", json!("content")),
            ("fadeInactiveWindows", json!(false)),
            ("smoothScrolling", json!(true)),
            ("tabButton.commandPalette", json!(false)),
            ("paneButton.minimizeFloating", json!(false)),
        ] {
            assert!(valid_pref(key, &value), "{key} = {value}");
        }
        for (key, value) in [
            ("colorScheme", json!("sepia")),
            ("colorScheme", json!(1)),
            ("lightTheme", json!("")),
            ("lightTheme", json!("a/b")),
            ("darkTheme", json!("x".repeat(65))),
            ("fontFamily", json!("Menlo; color:red")),
            ("fontFamily", json!("a\"b")),
            ("fontFamily", json!("<b>")),
            ("fontFamily", json!("tab\there")),
            ("fontFamily", json!("  ")),
            ("fontFamily", json!("f".repeat(65))),
            ("fontSize", json!(7.9)),
            ("fontSize", json!(65)),
            ("fontSize", json!("12")),
            // Not finite: JSON has no such numbers, serde_json makes them null.
            ("fontSize", json!(f64::INFINITY)),
            ("lineHeight", json!(201)),
            ("lineHeight", json!(-51)),
            ("interfaceStyle", json!("liquid")),
            ("selectionFg", json!("red")),
            ("boldItalic", json!(true)),
            ("optionKey", json!("meta")),
            ("activeBorderHex", json!("4C8BF5")),
            ("activeBorderHex", json!("#4C8BF")),
            ("activeBorderHex", json!("#GGGGGG")),
            ("activeBorderOpacity", json!(0.1)),
            ("tabIconCount", json!(6)),
            ("tabIconCount", json!(2.5)),
            ("sidebarTextSize", json!(16)),
            ("inactiveFade", json!("all")),
            ("tabButton.sidebar", json!(false)),
            ("paneButton.closePane", json!("no")),
            ("paneButton", json!(true)),
            ("charSpacing", json!(-51)),
            ("charSpacingUnit", json!("em")),
            ("paddingX", json!(-1)),
            ("paddingY", json!(49)),
            ("cursorStyle", json!("beam")),
            ("cursorBlink", json!("on")),
            ("blinkMs", json!(0)),
            ("blinkMs", json!(2001)),
            ("blinkMs", json!(10.5)),
            ("tabStyle", json!("below")),
            ("paneStyle", json!("roomy")),
            ("paneHeaders", json!("true")),
            ("animation", json!("bouncy")),
            ("language", json!("fr")),
            ("status.idle.enabled", json!(true)),
            ("status.done.sound", json!("yes")),
            ("status.done.soundChoice", json!("beep")),
            ("playSounds", json!(1)),
            ("shortcuts", json!({ "zoomPane": 5 })),
            ("shortcuts", json!({ "bad id": "⌘K" })),
            ("shortcuts", json!(["⌘K"])),
            ("status.done", json!(true)),
            ("status.done.badge", json!(1)),
            ("unknownKey", json!(true)),
        ] {
            assert!(!valid_pref(key, &value), "{key} = {value} must be refused");
        }
    }

    #[test]
    fn the_page_loads_its_palette_early_for_a_look_preference_or_terminal_notifications() {
        let dir = prefs_dir();
        let state = WebTerminalState::with_state_dir(Arc::new(PrefsBridge), dir.clone());
        assert_eq!(state.web_prefs()["early"], "notify", "Terminal Notifications is on by default");
        // The app's defaults, pushed by the Mac app, need nothing the page cannot draw itself.
        let defaults = json!({
            "tint": true, "tabIconCount": 3, "inactiveFade": "surfaceAndContent", "activeBorderHex": "#007AFF",
            "lineHeight": 10, "cursorBlink": "off", "tabButton.newTab": true,
        });
        state.set_web_shell_appearance(json!([]), "", Some(&defaults)).unwrap();
        assert_eq!(state.web_prefs()["early"], "notify", "{}", state.web_prefs());
        for change in [
            json!({ "tint": false }),
            json!({ "lineHeight": -20 }),
            json!({ "cursorBlink": "fast" }),
            json!({ "paneButton.closePane": false }),
            json!({ "activeBorder": true }),
            json!({ "fontFamily": "Fira Code" }),
        ] {
            let after = state.set_web_prefs(&change).unwrap();
            assert_eq!(after["early"], true, "{change}");
            let cleared: Map<String, Value> = change.as_object().unwrap().keys().map(|k| (k.clone(), Value::Null)).collect();
            assert_eq!(state.set_web_prefs(&Value::Object(cleared)).unwrap()["early"], "notify", "{change}");
        }
        assert_eq!(state.set_web_prefs(&json!({ "fontFamily": "Fira Code", "ligatures": false })).unwrap()["early"], "notify");
        let behaviours = json!({ "fadeInactiveWindows": false, "autobalance": false, "focusFollowsMouse": true, "copyOnSelect": true, "smoothScrolling": true });
        assert_eq!(state.set_web_prefs(&behaviours).unwrap()["early"], "notify", "behaviours wait for the idle load");
        // Terminal Notifications off (on the web, or from the app): nothing to show early.
        assert!(state.set_web_prefs(&json!({ "terminalNotifications": false })).unwrap().get("early").is_none());
        assert_eq!(state.set_web_prefs(&json!({ "terminalNotifications": null })).unwrap()["early"], "notify");
        let off = json!({ "tint": true, "terminalNotifications": false });
        state.set_web_shell_appearance(json!([]), "", Some(&off)).unwrap();
        assert!(state.web_prefs().get("early").is_none(), "{}", state.web_prefs());
        // A look preference that needs the file wins: `true`.
        assert_eq!(state.set_web_prefs(&json!({ "tint": false })).unwrap()["early"], true);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// fugue-palette.js's LOOK_DEFAULTS is the server's look_pref_default, key for key.
    #[test]
    fn the_look_defaults_are_the_palettes() {
        let source = include_str!("../../../../apps/web/palette.js");
        let start = source.find("var LOOK_DEFAULTS=").expect("LOOK_DEFAULTS") + "var LOOK_DEFAULTS=".len();
        let end = start + source[start..].find(";\n").unwrap();
        let table: Map<String, Value> = serde_json::from_str(&source[start..end]).unwrap();
        for (key, value) in &table {
            assert_eq!(web_shell::look_pref_default(key).as_ref(), Some(value), "{key}");
            assert!(web_shell::valid_pref(key, value), "{key}");
        }
        for (key, _) in web_shell::PREF_SCHEMA.iter().skip_while(|(k, _)| *k != "interfaceStyle") {
            assert!(table.contains_key(*key), "{key} has no default in palette.js");
        }
        assert_eq!(table.keys().filter(|k| k.starts_with("tabButton.")).count(), web_shell::TAB_BUTTONS.len());
        assert_eq!(table.keys().filter(|k| k.starts_with("paneButton.")).count(), web_shell::PANE_BUTTONS.len());
        assert!(source.contains("/^(Menlo|Monaco|Courier New|SF Mono)$/"), "the same ligature-free fonts");
    }

    #[test]
    fn web_prefs_change_all_or_nothing_clear_with_null_and_reach_every_page() {
        let dir = prefs_dir();
        let state = WebTerminalState::with_state_dir(Arc::new(PrefsBridge), dir.clone());
        assert_eq!(state.web_prefs(), json!({ "rev": 0, "early": "notify", "desktop": {}, "web": {} }));
        let mut owner = open_page(&state, true);
        let mut viewer = open_page(&state, false);

        let after = state.set_web_prefs(&json!({ "fontSize": 15, "cursorStyle": "bar" })).unwrap();
        assert_eq!(after, json!({ "rev": 1, "early": "notify", "desktop": {}, "web": { "fontSize": 15, "cursorStyle": "bar" } }));
        let expected = json!({ "fugue": "wt.control", "type": "prefs", "rev": 1, "early": "notify", "desktop": {}, "web": { "fontSize": 15, "cursorStyle": "bar" } });
        assert_eq!(controls(&mut owner), vec![expected.clone()]);
        assert_eq!(controls(&mut viewer), vec![expected], "read-only pages draw with the prefs too");

        // One bad value rejects every change.
        let rejected = state.set_web_prefs(&json!({ "fontSize": 20, "cursorStyle": "beam" })).unwrap_err();
        assert_eq!(rejected, PrefsRejected { error: "invalid", key: "cursorStyle".into() });
        let rejected = state.set_web_prefs(&json!({ "nope": null })).unwrap_err();
        assert_eq!(rejected.key, "nope", "an unknown key is refused even to clear");
        assert_eq!(state.set_web_prefs(&json!("fontSize")).unwrap_err().key, "");
        assert_eq!(state.web_prefs()["rev"], 1);
        assert_eq!(state.web_prefs()["web"]["fontSize"], 15);
        assert!(controls(&mut owner).is_empty());

        // The same values again change nothing: no rev, no message.
        assert_eq!(state.set_web_prefs(&json!({ "fontSize": 15 })).unwrap()["rev"], 1);
        assert_eq!(state.set_web_prefs(&json!({})).unwrap()["rev"], 1);
        assert!(controls(&mut owner).is_empty());

        // Null takes the web value away.
        let cleared = state.set_web_prefs(&json!({ "fontSize": null, "status.done.badge": false })).unwrap();
        assert_eq!(cleared, json!({ "rev": 2, "early": "notify", "desktop": {}, "web": { "cursorStyle": "bar", "status.done.badge": false } }));
        assert_eq!(controls(&mut viewer).len(), 1);
        assert_eq!(state.set_web_prefs(&json!({ "fontSize": null })).unwrap()["rev"], 2, "clearing an unset key changes nothing");

        // Kept in web-shell.json.
        let reloaded = WebTerminalState::with_state_dir(Arc::new(PrefsBridge), dir.clone());
        assert_eq!(reloaded.web_prefs(), cleared);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The pairing link's sessions are signed with the server's own token: Web Shell's switch and
    /// link do not end them, a server restart does not either, a new server token does.
    #[test]
    fn a_pairing_session_lives_as_long_as_the_servers_token() {
        let dir = prefs_dir();
        let now = Utc::now().timestamp();
        let state = WebTerminalState::with_state_dir(Arc::new(PrefsBridge), dir.clone());
        state.set_server_token(Some("server-token"));
        let paired = state.issue_or_reuse_permanent_session(None, Some("server-token".into())).unwrap();
        assert!(state.live_permanent_session(&paired).is_some(), "Web Shell is off");
        assert_eq!(state.issue_or_reuse_permanent_session(Some(&paired), None).as_ref(), Some(&paired));

        state.set_web_shell_enabled(true).unwrap();
        let linked = state.issue_or_reuse_permanent_session(None, state.active_permanent_token()).unwrap();
        let ticket = state.issue_nav_ticket("block:A", &state.live_permanent_session(&linked).unwrap()).unwrap();
        let page = |token: &str| {
            let (tx, rx) = mpsc::unbounded_channel();
            let id = state.next_conn.fetch_add(1, Ordering::Relaxed);
            let conn = LiveConn { block_id: "block:A".into(), token: token.into(), permanent: true, writable: true, workspace: true, sub_id: id, tx };
            state.conns.lock().insert(id, conn);
            rx
        };
        let closed = |rx: &mut mpsc::UnboundedReceiver<ConnCommand>| matches!(rx.try_recv(), Ok(ConnCommand::Close(CLOSE_POLICY)));
        let (mut paired_page, mut linked_page) = (page(&paired), page(&linked));
        state.set_web_shell_enabled(false).unwrap();
        assert!(closed(&mut linked_page) && !closed(&mut paired_page));
        assert!(state.live_permanent_session(&linked).is_none() && state.peek_ticket(&ticket, "block:A").is_none());
        assert!(state.live_permanent_session(&paired).is_some());

        // A browser that has only the ended session gets none; the pairing link gives a new one.
        assert!(state.issue_or_reuse_permanent_session(Some(&linked), None).is_none());
        assert!(state.issue_or_reuse_permanent_session(Some(&linked), Some("server-token".into())).is_some());

        let restarted = WebTerminalState::with_state_dir(Arc::new(PrefsBridge), dir.clone());
        assert!(restarted.live_permanent_session(&paired).is_none(), "before the server has its token");
        restarted.set_server_token(Some("server-token"));
        assert!(restarted.live_permanent_session(&paired).is_some());

        // An old session is renewed under the same token.
        let old = web_shell::make_session_token("server-token", now - web_shell::SESSION_REFRESH_AGE_SECS - 1);
        let renewed = state.issue_or_reuse_permanent_session(Some(&old), None).unwrap();
        assert_ne!(renewed, old);
        assert_eq!(state.signature(&renewed, now).unwrap().0, "server-token");

        state.set_server_token(Some("another-token"));
        assert!(closed(&mut paired_page) && state.live_permanent_session(&paired).is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Prefer generated titles names the panes on the server: owner pages read their tree again
    /// when its value changes, from either layer.
    #[test]
    fn prefer_generated_titles_renames_panes_on_every_owner_page() {
        let dir = prefs_dir();
        let state = WebTerminalState::with_state_dir(Arc::new(PrefsBridge), dir.clone());
        let mut owner = open_page(&state, true);
        assert!(state.prefers_generated_titles(), "on by default, as in the app");
        let types = |page: &mut mpsc::UnboundedReceiver<ConnCommand>| controls(page).iter().map(|c| c["type"].as_str().unwrap_or("").to_string()).collect::<Vec<_>>();
        state.set_web_prefs(&json!({ "preferGeneratedTitles": false })).unwrap();
        assert!(!state.prefers_generated_titles());
        assert_eq!(types(&mut owner), vec!["prefs", "nav"]);
        state.set_web_prefs(&json!({ "fontSize": 14 })).unwrap();
        assert_eq!(types(&mut owner), vec!["prefs"], "other prefs leave the titles alone");
        state.set_web_prefs(&json!({ "preferGeneratedTitles": null })).unwrap();
        assert_eq!(types(&mut owner), vec!["prefs", "nav"]);
        state.set_web_shell_appearance(json!([]), "", Some(&json!({ "preferGeneratedTitles": false }))).unwrap();
        assert!(!state.prefers_generated_titles(), "the Mac's setting");
        assert_eq!(types(&mut owner), vec!["theme", "prefs", "nav"], "the first appearance names the theme too");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_desktops_defaults_are_filtered_kept_and_overridden_by_the_web() {
        let dir = prefs_dir();
        let state = WebTerminalState::with_state_dir(Arc::new(PrefsBridge), dir.clone());
        let mut page = open_page(&state, false);
        let defaults = json!({ "colorScheme": "dark", "fontSize": 13, "paneStyle": "roomy", "unknown": 1, "status.working.tabs": true });
        state.set_web_shell_appearance(json!([]), "merino-dark", Some(&defaults)).unwrap();
        let prefs = state.web_prefs();
        assert_eq!(prefs, json!({ "rev": 1, "early": "notify", "desktop": { "colorScheme": "dark", "fontSize": 13, "status.working.tabs": true }, "web": {} }));
        let sent = controls(&mut page);
        assert_eq!(sent.len(), 2, "{sent:?}");
        assert_eq!(sent[0]["type"], "theme");
        assert_eq!(sent[1]["type"], "prefs");
        assert_eq!(sent[1]["desktop"], prefs["desktop"]);

        // The same defaults, or none at all, change nothing.
        state.set_web_shell_appearance(json!([]), "merino-dark", Some(&defaults)).unwrap();
        state.set_web_shell_appearance(json!([]), "merino-dark", None).unwrap();
        assert_eq!(state.web_prefs()["rev"], 1);
        assert!(controls(&mut page).is_empty());

        // A web value wins; the desktop's stays underneath.
        state.set_web_prefs(&json!({ "fontSize": 18 })).unwrap();
        state.set_web_shell_appearance(json!([]), "merino-light", Some(&json!({ "colorScheme": "light", "fontSize": 13 }))).unwrap();
        let prefs = state.web_prefs();
        assert_eq!(prefs, json!({ "rev": 3, "early": "notify", "desktop": { "colorScheme": "light", "fontSize": 13 }, "web": { "fontSize": 18 } }));
        let saved: Value = serde_json::from_slice(&std::fs::read(dir.join("web-shell.json")).unwrap()).unwrap();
        assert_eq!(saved["appearance"]["defaults"], prefs["desktop"]);
        assert_eq!(saved["prefs"], json!({ "rev": 3, "values": { "fontSize": 18 } }));
        assert_eq!(WebTerminalState::with_state_dir(Arc::new(PrefsBridge), dir.clone()).web_prefs(), prefs);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The tree an owner page starts from is in it, as text nothing in a title can end; a page
    /// without one says so. A page answered at the link's address goes on under its terminal's.
    #[test]
    fn the_page_embeds_its_first_tree_and_its_address() {
        let prefs = json!({ "rev": 0, "desktop": {}, "web": {} });
        let page = |first_tree: Option<&Value>, address: Option<&str>| {
            render_terminal_page(&PageParams {
                title: "t".into(),
                writable: true,
                mobile_mode: "buffer",
                ws_query: "?token=abc",
                nav_token: Some("abc"),
                permanent: true,
                prefix: "/t/mac-1",
                zh: false,
                appearance: None,
                prefs: &prefs,
                first_tree,
                address,
            })
        };
        let first = json!({ "generated": true, "tree": { "sessions": [{ "name": "</script><b>__NAV_TOKEN__" }] } });
        let html = page(Some(&first), Some("/t/mac-1/s/abc"));
        let start = html.find("var __TREE__=").expect("tree slot") + "var __TREE__=".len();
        let literal = &html[start..start + html[start..].find(";\n").unwrap()];
        assert!(!literal.contains("</script>") && literal.contains("__NAV_TOKEN__"), "{literal}");
        assert_eq!(serde_json::from_str::<Value>(literal).unwrap(), first);
        assert!(html.contains("<head><script>history.replaceState(null,\"\",\"/t/mac-1/s/abc\");</script>"));
        let html = page(None, None);
        assert!(html.contains("var __TREE__=null;") && !html.contains("<head><script>"));
    }

    #[test]
    fn the_page_embeds_its_prefs_and_follows_their_language() {
        let prefs = json!({ "rev": 4, "desktop": { "language": "zh-Hans" }, "web": { "fontFamily": "</script><b>" } });
        let html = render_terminal_page(&PageParams {
            title: "t".into(),
            writable: false,
            mobile_mode: "buffer",
            ws_query: "?viewToken=abc",
            nav_token: None,
            permanent: false,
            prefix: "",
            zh: true,
            appearance: None,
            prefs: &prefs,
            first_tree: None,
            address: None,
        });
        let start = html.find("var __PREFS__=").expect("prefs slot") + "var __PREFS__=".len();
        let literal = &html[start..start + html[start..].find(";\n").unwrap()];
        assert!(!literal.contains("</script>"), "nothing in it closes the script: {literal}");
        assert_eq!(serde_json::from_str::<Value>(literal).unwrap(), prefs);
        assert!(html.contains("<html lang=\"zh-CN\""));

        assert_eq!(prefs_language(&prefs), Some(true), "the desktop's language");
        assert_eq!(prefs_language(&json!({ "desktop": { "language": "zh-Hans" }, "web": { "language": "en" } })), Some(false), "the web's wins");
        assert_eq!(prefs_language(&json!({ "desktop": { "language": "zh-Hans" }, "web": { "language": "system" } })), None, "system follows the browser");
        assert_eq!(prefs_language(&json!({ "rev": 0, "desktop": {}, "web": {} })), None);
    }

    /// The page keeps its settings in the browser: its Language comes as the `fugue_wt_lang`
    /// cookie and wins over the preferences, which still decide for a browser without one.
    #[test]
    fn the_browsers_own_language_wins_over_the_preferences() {
        let prefs = json!({ "rev": 1, "desktop": { "language": "zh-Hans" }, "web": {} });
        let headers = |cookie: Option<&str>, accept: &str| {
            let mut h = HeaderMap::new();
            h.insert(header::ACCEPT_LANGUAGE, accept.parse().unwrap());
            if let Some(c) = cookie {
                h.insert(header::COOKIE, c.parse().unwrap());
            }
            h
        };
        assert!(page_language(&prefs, &headers(None, "en-US")), "no cookie: the Mac's language");
        assert!(!page_language(&prefs, &headers(Some("fugue_wt_ws=abc; fugue_wt_lang=en"), "zh-CN")), "the browser's English");
        assert!(page_language(&json!({ "desktop": {}, "web": { "language": "en" } }), &headers(Some("fugue_wt_lang=zh-Hans"), "en")), "the browser's Chinese");
        assert!(!page_language(&prefs, &headers(Some("fugue_wt_lang=system"), "en-GB,zh;q=0.5")), "system: the browser's languages");
        assert!(page_language(&prefs, &headers(Some("fugue_wt_lang=klingon"), "en")), "an unknown value is no choice");
        assert!(!page_language(&json!({ "rev": 0, "desktop": {}, "web": {} }), &headers(None, "en")));
    }

    #[test]
    fn query_flags_are_zero_or_one() {
        assert_eq!(query_flag(Some("generated=0"), "generated"), Some(false));
        assert_eq!(query_flag(Some("a=1&generated=1"), "generated"), Some(true));
        assert_eq!(query_flag(Some("generated=yes"), "generated"), None);
        assert_eq!(query_flag(Some("generatedx=1"), "generated"), None);
        assert_eq!(query_flag(None, "generated"), None);
    }

    struct BalanceBridge(AtomicU64);

    impl ServerBridge for BalanceBridge {
        fn list_sessions(&self) -> Vec<SessionSnapshot> {
            Vec::new()
        }
        fn get_block(&self, _: &str) -> Option<BlockSnapshot> {
            None
        }
        fn create_block(&self, _: Option<&str>, _: Option<&str>, _: Option<Vec<String>>, _: Option<String>) -> anyhow::Result<BlockSnapshot> {
            anyhow::bail!("not here")
        }
        fn write_block(&self, _: &str, _: &[u8]) -> anyhow::Result<()> {
            Ok(())
        }
        fn resize_block(&self, _: &str, _: u16, _: u16) -> anyhow::Result<()> {
            Ok(())
        }
        fn capture_plain(&self, _: &str, _: bool) -> anyhow::Result<String> {
            Ok(String::new())
        }
        fn capture_viewport(&self, _: &str, _: bool) -> anyhow::Result<String> {
            Ok(String::new())
        }
        fn capture_vt(&self, _: &str) -> anyhow::Result<Vec<u8>> {
            Ok(Vec::new())
        }
        fn subscribe_raw_output(&self, _: &str) -> anyhow::Result<tokio::sync::broadcast::Receiver<Vec<u8>>> {
            anyhow::bail!("not here")
        }
        fn balance_window(&self, _: &str) -> anyhow::Result<bool> {
            self.0.fetch_add(1, Ordering::Relaxed);
            Ok(true)
        }
    }

    /// Autobalance Splits: the page's own setting, sent with its split or close, over the
    /// preferences' (which decide when the page sends none, as an older page does).
    #[test]
    fn a_pages_own_autobalance_wins_over_the_preferences() {
        let dir = prefs_dir();
        let bridge = Arc::new(BalanceBridge(AtomicU64::new(0)));
        let state = WebTerminalState::with_state_dir(bridge.clone(), dir.clone());
        let balanced = || bridge.0.load(Ordering::Relaxed);
        state.autobalance("window:1", None);
        assert_eq!(balanced(), 1, "on by default");
        state.autobalance("window:1", Some(false));
        assert_eq!(balanced(), 1, "the page's off");
        state.set_web_prefs(&json!({ "autobalance": false })).unwrap();
        state.autobalance("window:1", None);
        assert_eq!(balanced(), 1, "the preferences' off");
        state.autobalance("window:1", Some(true));
        assert_eq!(balanced(), 2, "the page's on");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn mount_prefix_is_the_tunnel_path() {
        assert_eq!(mount_prefix("/w"), "");
        assert_eq!(mount_prefix("/s/abc"), "");
        assert_eq!(mount_prefix("/t/mac-1/w"), "/t/mac-1");
        assert_eq!(mount_prefix("/t/mac-1/s/abc/nav"), "/t/mac-1");
        assert_eq!(mount_prefix("/t/bad%20id/w"), "");
    }

    /// `/w` (and the page after a close) never lands on an exited terminal: with the focused one
    /// exited it takes a running one, and a window where all have exited gives none, so `/w` goes
    /// on to another window or a new session instead of back to the exited page.
    #[test]
    fn focused_or_first_skips_exited_terminals() {
        let block = |id: &str, exited: Option<i32>| {
            BlockSnapshot {
                block_id: id.into(),
                window_id: "window:W".into(),
                session_id: "session:S".into(),
                title: String::new(),
                label: None,
                program_name: "zsh".into(),
                cwd: "/".into(),
                cols: 80,
                rows: 24,
                cell_width: 9,
                cell_height: 18,
                pid: 1,
                foreground_group: 1,
                starting: false,
                exited,
                output_seq: 0,
                statuses: Default::default(),
                activity: None,
                agent: None,
                agent_title: None,
                agent_command: None,
                own_account: false,
            }
        };
        let window = |focused: &str, blocks: Vec<BlockSnapshot>| fugue_protocol::WindowSnapshot {
            window_id: "window:W".into(),
            session_id: "session:S".into(),
            label: String::new(),
            focused_block_id: focused.into(),
            layout: fugue_protocol::LayoutNode::Terminal { block_id: "block:A".into() },
            floating: Vec::new(),
            zoomed_block_id: None,
            blocks,
            activity: None,
            muted: false,
            recent_focus: Vec::new(),
        };
        let both = window("block:A", vec![block("block:A", Some(1)), block("block:B", None)]);
        assert_eq!(focused_or_first(&both).as_deref(), Some("block:B"));
        let live = window("block:B", vec![block("block:A", None), block("block:B", None)]);
        assert_eq!(focused_or_first(&live).as_deref(), Some("block:B"));
        let done = window("block:A", vec![block("block:A", Some(0))]);
        assert_eq!(focused_or_first(&done), None);
    }

    /// The names the page shows are the app's: an agent's conversation title or product name, a
    /// program's own title, else the program's display name; never the bare process name the
    /// server writes as the title when a program starts.
    /// A tab's stacked icons: its panes most recently focused first (the server's focus order,
    /// the app's focus included), then the others in order, at most five.
    #[test]
    fn stacked_icons_follow_the_focus_order() {
        let pane = |id: &str, program: &str| BlockSnapshot {
            block_id: id.into(),
            window_id: "window:W".into(),
            session_id: "session:S".into(),
            title: program.into(),
            label: None,
            program_name: program.into(),
            cwd: "/".into(),
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 18,
            pid: 1,
            foreground_group: 1,
            starting: false,
            exited: None,
            output_seq: 0,
            statuses: Default::default(),
            activity: None,
            agent: None,
            agent_title: None,
            agent_command: None,
            own_account: false,
        };
        let (a, b, c) = (pane("block:A", "codex"), pane("block:B", "python3"), pane("block:C", "zsh"));
        let shown = [&a, &b, &c];
        let ids = |list: &[&str]| list.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(tab_icons(&ids(&["block:C", "block:A"]), Some(&a), &shown), json!(["terminal", "codex", "python"]));
        // An older server (no order): the focused pane, then the others.
        assert_eq!(tab_icons(&[], Some(&b), &shown), json!(["python", "codex", "terminal"]));
        // A pane the window no longer has is skipped.
        assert_eq!(tab_icons(&ids(&["block:X", "block:B"]), Some(&a), &shown), json!(["python", "codex", "terminal"]));
    }

    #[test]
    fn panes_are_named_as_the_app_names_them() {
        let pane = |program: &str, title: &str, agent: Option<&str>, agent_title: Option<&str>| BlockSnapshot {
            block_id: "block:A".into(),
            window_id: "window:W".into(),
            session_id: "session:S".into(),
            title: title.into(),
            label: None,
            program_name: program.into(),
            cwd: "/".into(),
            cols: 80,
            rows: 24,
            cell_width: 9,
            cell_height: 18,
            pid: 1,
            foreground_group: 1,
            starting: false,
            exited: None,
            output_seq: 0,
            statuses: Default::default(),
            activity: None,
            agent: agent.map(str::to_string),
            agent_title: agent_title.map(str::to_string),
            agent_command: None,
            own_account: false,
        };
        let block_title_on = |b: &BlockSnapshot| block_title(b, true);
        // `sleep` started through a link named claude: the agent's product name, not "sleep".
        assert_eq!(block_title_on(&pane("sleep", "sleep", Some("claude"), None)), "Claude Code");
        assert_eq!(block_title_on(&pane("2.1.339", "✳ Claude Code", Some("claude"), None)), "Claude Code");
        assert_eq!(block_title_on(&pane("codex", "codex", Some("codex"), None)), "Codex");
        assert_eq!(block_title_on(&pane("traex", "", Some("traex"), None)), "TRAE");
        assert_eq!(block_title_on(&pane("claude", "claude", Some("claude"), Some("Fix the parser"))), "Fix the parser");
        // Other agents: their own title, or their product name when it only repeats the program.
        assert_eq!(block_title_on(&pane("agy", "agy", Some("agy"), None)), "Antigravity");
        assert_eq!(block_title_on(&pane("node", "node", Some("cursor"), None)), "Cursor");
        assert_eq!(block_title_on(&pane("agy", "Refactor tabs", Some("agy"), None)), "Refactor tabs");
        // Programs: the display name for the process name, the program's own title otherwise.
        assert_eq!(block_title_on(&pane("python3.12", "python3.12", None, None)), "Python");
        assert_eq!(block_title_on(&pane("java", "", None, None)), "Java");
        assert_eq!(block_title_on(&pane("sleep", "sleep", None, None)), "sleep");
        assert_eq!(block_title_on(&pane("vim", "notes.md - VIM", None, None)), "notes.md - VIM");
        assert_eq!(block_title_on(&pane("python3", "me@box:~/src", None, None)), "Python");
        // Prefer generated titles (on by default): a shell's own title gives way to its name.
        assert_eq!(block_title_on(&pane("zsh", "me@box:~/src", None, None)), "zsh");
        assert_eq!(block_title_on(&pane("zsh", "make -j8", None, None)), "zsh");
        assert_eq!(block_title(&pane("zsh", "me@box:~/src", None, None), false), "me@box:~/src");
        assert_eq!(block_title(&pane("zsh", "make -j8", None, None), false), "make -j8");
        assert_eq!(block_title(&pane("vim", "notes.md - VIM", None, None), false), "notes.md - VIM");
        assert_eq!(block_title(&pane("python3", "me@box:~/src", None, None), false), "Python");
        assert_eq!(block_title_on(&pane("zsh", "zsh", None, None)), "zsh");
        assert_eq!(block_title_on(&pane("", "", None, None)), "Terminal");
        let mut named = pane("sleep", "sleep", Some("claude"), None);
        named.label = Some("build".into());
        assert_eq!(block_title_on(&named), "build");
        // Fugue Agents' names (`DeckBlockSnapshot.displayName`): the program's own title as it is.
        assert_eq!(deck_title(&pane("codex", "codex", Some("codex"), None)), "codex");
        assert_eq!(deck_title(&pane("cursor-agent", "cursor-agent", Some("cursor"), None)), "cursor-agent");
        assert_eq!(deck_title(&pane("2.1.339", "✳ Claude Code", Some("claude"), None)), "✳ Claude Code");
        assert_eq!(deck_title(&pane("claude", "claude", Some("claude"), Some("Fix the parser"))), "Fix the parser");
        assert_eq!(deck_title(&pane("codex", "01a24ff1-7b39-78d3-a1…", Some("codex"), None)), "Codex");
        assert_eq!(deck_title(&pane("node", "01A24FF1-7B39-78D3", None, None)), "Codex");
        let mut prompt = pane("zsh", "me@box:~/src", None, None);
        prompt.cwd = "/home/me/src".into();
        assert_eq!(deck_title(&prompt), "zsh · src");
        assert_eq!(deck_title(&pane("sleep", "", None, None)), "sleep");
        assert_eq!(deck_title(&pane("", "", None, None)), "shell");
        assert_eq!(deck_title(&named), "build");
        assert!(looks_like_shell_prompt("me@box:/tmp") && looks_like_shell_prompt("Administrator: Windows PowerShell"));
        assert!(!looks_like_shell_prompt("@box:~") && !looks_like_shell_prompt("a b@box:~") && !looks_like_shell_prompt("me@box: running"));
    }

    #[test]
    fn page_ids_are_the_mac_apps_pane_ids() {
        assert_eq!(page_id("block:ABCDEF01-2345-6789-ABCD-EF0123456789"), "abcdef01-2345-6789-abcd-ef0123456789");
        assert!(same_page_id("window:AB-CD", "ab-cd"));
    }

    /// What the agent or the system said of a refused request reaches the page.
    #[test]
    fn a_refusal_carries_what_was_found() {
        let outcome = NavOutcome { extra: Some(json!({ "detail": "no such request" })), ..NavOutcome::failure("app_server", StatusCode::CONFLICT) };
        assert_eq!(outcome.refusal("app_server"), (StatusCode::CONFLICT, json!({ "ok": false, "error": "app_server", "detail": "no such request" })));
        let outcome = NavOutcome { key: Some("theme".into()), ..NavOutcome::failure("invalid", StatusCode::BAD_REQUEST) };
        assert_eq!(outcome.refusal("invalid").1, json!({ "ok": false, "error": "invalid", "key": "theme" }));
    }

    #[test]
    fn a_ping_is_told_from_other_messages_and_answered_with_pong() {
        assert!(is_ping(r#"{"type":"ping"}"#));
        assert!(is_ping(r#"{ "type": "ping", "t": 1 }"#));
        assert!(!is_ping(r#"{"type":"input","data":"ping"}"#));
        assert!(!is_ping("ping"));
        assert!(!is_ping(&format!(r#"{{"type":"ping","pad":"{}"}}"#, "x".repeat(80))));
        let pong: Value = serde_json::from_str(&control_pong()).unwrap();
        assert_eq!(pong, json!({ "fugue": "wt.control", "type": "pong" }));
    }

    #[test]
    fn terminal_reports_are_told_from_typing() {
        assert!(is_automated_terminal_report("\x1b[?1;2c"));
        assert!(is_automated_terminal_report("\x1b[12;40R\x1b[0n"));
        assert!(is_automated_terminal_report("\x1b]11;rgb:1a1a/1b1b/2626\x07"));
        assert!(is_automated_terminal_report("\x1bP1$r0m\x1b\\"));
        assert!(is_automated_terminal_report("\x1b[?2004;1$y"));
        assert!(!is_automated_terminal_report("ls\r"));
        // Shift+F3 is a key.
        assert!(!is_automated_terminal_report("\x1b[1;2R"));
        assert!(is_focus_report_only("\x1b[I\x1b[O"));
        assert!(!is_focus_report_only("\x1b[Ix"));
        assert!(!should_claim_grid("\x1b[I"));
        assert!(!should_claim_grid("\x1b[<35;10;5M"));
        assert!(should_claim_grid("a"));
        assert!(should_claim_grid("\x1b[<0;10;5M"));
    }

    #[test]
    fn wheel_sequences_are_whitelisted() {
        assert!(is_valid_sgr_wheel_sequence("\x1b[<64;10;5M"));
        assert!(is_valid_sgr_wheel_sequence("\x1b[<65;1;1M\x1b[<65;1;1M"));
        assert!(!is_valid_sgr_wheel_sequence("\x1b[<64;0;5M"));
        assert!(!is_valid_sgr_wheel_sequence("\x1b[<64;10;5Mrm -rf"));
        assert!(!is_valid_sgr_wheel_sequence(&"\x1b[<64;1;1M".repeat(7)));
        assert!(!is_valid_sgr_wheel_sequence(""));
    }

    #[test]
    fn origin_must_name_the_host_asked() {
        let mut h = HeaderMap::new();
        assert!(same_origin(&h), "no Origin: not a browser's cross-site request");
        h.insert(header::HOST, "relay.example:8765".parse().unwrap());
        h.insert(header::ORIGIN, "http://relay.example:8765".parse().unwrap());
        assert!(same_origin(&h));
        h.insert(header::ORIGIN, "https://evil.example".parse().unwrap());
        assert!(!same_origin(&h));
        h.insert(header::HOST, "relay.example".parse().unwrap());
        h.insert(header::ORIGIN, "https://relay.example".parse().unwrap());
        assert!(same_origin(&h));
    }

    #[test]
    fn the_page_is_the_mac_apps_with_offline_assets() {
        let html = render_terminal_page(&PageParams {
            title: "<b>__NAV_TOKEN__</b>".into(),
            writable: true,
            mobile_mode: "buffer",
            ws_query: "?token=abc",
            nav_token: Some("abc"),
            permanent: true,
            prefix: "/t/mac-1",
            zh: false,
            appearance: None,
            prefs: &json!({ "rev": 0, "desktop": {}, "web": {} }),
            first_tree: None,
            address: None,
        });
        assert!(!html.contains("cdn.jsdelivr"), "no CDN");
        assert!(html.contains("/t/mac-1/_assets/xterm.min.js"));
        assert!(html.contains(integrity("xterm.min.js")));
        // The terminal's icons: the app's symbols font, served beside the other assets (fonts.rs).
        let style = page_parts().iter().find(|p| p.content_type.starts_with("text/css")).unwrap();
        assert!(html.contains(&format!("<link rel=\"stylesheet\" href=\"/t/mac-1/_assets/{}?v=", style.name)));
        assert!(std::str::from_utf8(&style.asset.plain).unwrap().contains(&format!("src:url({})", fonts::FONT_NAME)), "beside the style");
        assert!(html.contains("<link rel=\"manifest\" href=\"/t/mac-1/manifest.json\">"));
        // The page's icon is the Fugue app icon, served beside the other assets.
        assert!(html.contains("<link rel=\"icon\" type=\"image/svg+xml\" href=\"/t/mac-1/_assets/favicon.svg\">"));
        assert!(html.contains("<link rel=\"apple-touch-icon\" href=\"/t/mac-1/_assets/touch-icon.png\">"));
        assert!(html.contains("&lt;b&gt;__NAV_TOKEN__&lt;/b&gt;"), "the title is escaped and not substituted");
        assert!(html.contains("var NAV=\"abc\""));
        assert!(html.contains("scan the code again or open the latest link"), "Web Shell wording");
        for placeholder in PLACEHOLDERS {
            if *placeholder != "__NAV_TOKEN__" {
                assert!(!html.contains(placeholder), "{placeholder} left in the page");
            }
        }
        for asset in ASSETS {
            assert!(gunzip(asset.gz).is_some_and(|b| !b.is_empty()), "{}", asset.name);
        }
    }
}
