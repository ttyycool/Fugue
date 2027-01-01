//! The permanent Web Shell: one link (`<base>/w?token=<permanent token>`) that opens any of the
//! server's terminals in a browser, for as long as the owner keeps it.
//!
//! - The permanent token and the on/off switch live in `web-shell.json` in the server's
//!   persistent directory (mode 0600, replaced atomically), so the link survives restarts.
//! - Opening the link trades the permanent token for a *session token*, kept in the
//!   `fugue_wt_ws` cookie (scoped to the mount prefix) and handed to the page for its WebSocket
//!   and pane picker. A session token is `<nonce>.<issuedAt>.<mac>`, with `mac` an HMAC-SHA256
//!   keyed by the permanent token. It carries its own proof: a browser's session survives a
//!   server restart, and rotating the permanent token (or turning Web Shell off) rejects every
//!   session it signed at once. The pairing link's sessions are the same, signed with the
//!   server's own token. The format is the one the Mac app's own web terminal used, so a session it
//!   issued still verifies after its token was handed over to the server.
//! - A session lives 30 days from issue; a `/w` visit with a session older than a day gets a
//!   fresh one (and cookie), so a browser that keeps coming back keeps a sliding 30 days.
//! - The page's preferences live here too, in two layers of dotted keys (see [`pref_kind`]): the
//!   Mac app's own settings (`appearance.defaults`, pushed with `webshell.set_appearance`) and
//!   the values changed from a browser (`prefs`), which win over the desktop's.

use fugue_conversations::private_file;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};

pub const STATE_FILE: &str = "web-shell.json";
pub const COOKIE_NAME: &str = "fugue_wt_ws";
/// A session's lifetime from issue (also the cookie's `Max-Age`).
pub const SESSION_LIFETIME_SECS: i64 = 30 * 24 * 3600;
/// How old a session may be before a `/w` visit swaps it for a fresh one.
pub const SESSION_REFRESH_AGE_SECS: i64 = 24 * 3600;
/// A token from the future means the clock went back: allow a little skew only.
const CLOCK_SKEW_SECS: i64 = 300;

/// What `web-shell.json` holds.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct WebShellSettings {
    #[serde(default)]
    pub enabled: bool,
    /// The permanent token; empty until Web Shell is first turned on (or the app hands its own
    /// over). Kept while Web Shell is off, so turning it back on revives the same link.
    #[serde(default)]
    pub token: String,
    /// How the Mac app draws its terminals, for the page: its theme catalog and the theme in
    /// use (`webshell.set_appearance`). The server has no themes of its own.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub appearance: Option<WebShellAppearance>,
    /// The page's preferences changed from a browser (the `web` layer).
    #[serde(default, skip_serializing_if = "WebPrefs::is_unset")]
    pub prefs: WebPrefs,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct WebShellAppearance {
    #[serde(default)]
    pub themes: Value,
    #[serde(default)]
    pub desktop_theme_id: String,
    /// The Mac app's own settings as page preferences (the `desktop` layer): dotted key -> value,
    /// valid keys only.
    #[serde(default, skip_serializing_if = "Map::is_empty")]
    pub defaults: Map<String, Value>,
}

/// Preferences set from a browser, over the desktop's. `rev` goes up with every change of either
/// layer, so a page can tell a newer state from an older one.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct WebPrefs {
    #[serde(default)]
    pub rev: u64,
    #[serde(default)]
    pub values: Map<String, Value>,
}

impl WebPrefs {
    fn is_unset(&self) -> bool {
        self.rev == 0 && self.values.is_empty()
    }
}

/// What a preference may hold.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum PrefKind {
    /// One of these strings.
    Choice(&'static [&'static str]),
    /// A theme id: 1..64 of `[A-Za-z0-9._-]`.
    ThemeId,
    /// A font family name: 1..64 printable characters, none that could break out of CSS or HTML.
    FontFamily,
    /// A finite number in this range.
    Number(f64, f64),
    /// A whole number in this range.
    Integer(i64, i64),
    Bool,
    /// A colour as `#RRGGBB`.
    Color,
    /// Change Shortcut's bindings: an object of command id (`[A-Za-z0-9._-]`, 1..64) to a
    /// shortcut in the app's notation (at most 32 characters; empty: none), at most 256 entries.
    Shortcuts,
}

/// The page's preferences and what each may hold. `status.<state>.<field>` keys are in
/// [`pref_kind`].
pub const PREF_SCHEMA: &[(&str, PrefKind)] = &[
    ("colorScheme", PrefKind::Choice(&["auto", "light", "dark"])),
    ("lightTheme", PrefKind::ThemeId),
    ("darkTheme", PrefKind::ThemeId),
    ("fontFamily", PrefKind::FontFamily),
    ("fontSize", PrefKind::Number(8.0, 64.0)),
    // Percent: the app's typography range (its palette takes -25..100, Settings -50..200).
    ("lineHeight", PrefKind::Number(-50.0, 200.0)),
    ("charSpacing", PrefKind::Number(-50.0, 100.0)),
    ("charSpacingUnit", PrefKind::Choice(&["px", "%"])),
    ("paddingX", PrefKind::Number(0.0, 48.0)),
    ("paddingY", PrefKind::Number(0.0, 48.0)),
    ("cursorStyle", PrefKind::Choice(&["block", "bar", "underline"])),
    ("cursorBlink", PrefKind::Choice(&["off", "fast", "normal", "slow", "custom"])),
    ("blinkMs", PrefKind::Integer(1, 2000)),
    ("tabStyle", PrefKind::Choice(&["above", "left", "right"])),
    ("paneStyle", PrefKind::Choice(&["comfortable", "compact"])),
    ("paneHeaders", PrefKind::Bool),
    ("confirmPaste", PrefKind::Bool),
    ("activityInTabs", PrefKind::Bool),
    ("animation", PrefKind::Choice(&["snappy", "natural", "off"])),
    ("language", PrefKind::Choice(&["system", "en", "zh-Hans"])),
    // Enable / Disable Activity Sounds (the app's `notifications.playSounds`).
    ("playSounds", PrefKind::Bool),
    // Change Shortcut (web-local bindings; the browser's own keys are refused by the page).
    ("shortcuts", PrefKind::Shortcuts),
    // Relay to Agent's default target and handoff role (the app's `agentRelayPreferences`).
    ("relayTarget", PrefKind::Choice(&["claude", "codex", "traex", "antigravity", "cursor"])),
    ("relayRole", PrefKind::Choice(&["continueTask", "implementPlan", "reviewAndTest", "debugFailure"])),
    // The palette's look and behaviour rows (phase 7). Defaults: LOOK_PREF_DEFAULTS.
    ("interfaceStyle", PrefKind::Choice(&["classic", "glass"])),
    ("tint", PrefKind::Bool),
    ("selectionFg", PrefKind::Choice(SELECTION_SOURCES)),
    ("selectionBg", PrefKind::Choice(SELECTION_SOURCES)),
    ("copyOnSelect", PrefKind::Bool),
    ("ligatures", PrefKind::Bool),
    ("boldItalic", PrefKind::Choice(&["always", "ifFontHasThem", "boldOnly", "italicOnly", "neither"])),
    ("forceCursor", PrefKind::Bool),
    ("optionKey", PrefKind::Choice(&["automatic", "composesCharacters", "sendsAlt", "leftSendsAlt", "rightSendsAlt"])),
    ("autobalance", PrefKind::Bool),
    ("focusFollowsMouse", PrefKind::Bool),
    ("activeBorder", PrefKind::Bool),
    ("activeBorderColor", PrefKind::Choice(&["accent", "cursor", "foreground", "custom"])),
    // The custom colour, or the Mac's accent colour when the colour is `accent`.
    ("activeBorderHex", PrefKind::Color),
    ("activeBorderOpacity", PrefKind::Number(0.15, 1.0)),
    ("activeBorderAnimation", PrefKind::Choice(&["fade", "move", "off"])),
    ("textContrast", PrefKind::Bool),
    ("tabIconCount", PrefKind::Integer(0, 5)),
    ("tabIconColor", PrefKind::Choice(&["always", "activePanes", "activeTabs", "never"])),
    // Points; 0 follows the system (13 pt, 15 pt with large sidebar icons).
    ("sidebarTextSize", PrefKind::Integer(0, 15)),
    ("inactiveFade", PrefKind::Choice(&["none", "surface", "content", "surfaceAndContent"])),
    ("fadeInactiveWindows", PrefKind::Bool),
    ("smoothScrolling", PrefKind::Bool),
    // Prefer generated titles (the app's `terminalSession.preferGeneratedTitles`): a title a
    // shell set gives way to the program's name in the server's pane titles.
    ("preferGeneratedTitles", PrefKind::Bool),
    // Activity's idle filter and per-process rows, and programs' own notifications (OSC 9 /
    // 777): the app's `notifications.includeIdleProcesses`, `showProcessesInActivity` and
    // `terminalNotifications`.
    ("includeIdleProcesses", PrefKind::Bool),
    ("showProcessesInActivity", PrefKind::Bool),
    ("terminalNotifications", PrefKind::Bool),
];

/// Selection colours: the theme's, or each cell's own foreground or background.
pub const SELECTION_SOURCES: &[&str] = &["theme", "cellForeground", "cellBackground"];

/// Customize View › Tab Buttons and Pane Buttons: `tabButton.<id>` and `paneButton.<id>`, a bool
/// (shown). The ids are the app's `WorkspaceTabBarButton` and `WorkspacePaneHeaderButton`.
pub const TAB_BUTTONS: &[&str] = &["activity", "commandPalette", "newTab"];
pub const PANE_BUTTONS: &[&str] = &["splitRight", "splitDown", "floatPane", "zoomPane", "minimizeFloating", "closePane"];

/// The phase 7 keys' values when neither layer has one: the app's own defaults. The page draws
/// them from fugue-palette.js (its LOOK_DEFAULTS, the same table), so a state that differs from
/// these tells the page to load that file at once ([`prefs_need_palette`]).
pub fn look_pref_default(key: &str) -> Option<Value> {
    if let Some(id) = key.strip_prefix("tabButton.") {
        return TAB_BUTTONS.contains(&id).then_some(Value::Bool(true));
    }
    if let Some(id) = key.strip_prefix("paneButton.") {
        return PANE_BUTTONS.contains(&id).then_some(Value::Bool(true));
    }
    let value = match key {
        "interfaceStyle" => Value::from("classic"),
        "tint" | "ligatures" | "autobalance" | "textContrast" | "fadeInactiveWindows" | "preferGeneratedTitles" | "includeIdleProcesses"
        | "showProcessesInActivity" | "terminalNotifications" => Value::Bool(true),
        "copyOnSelect" | "forceCursor" | "focusFollowsMouse" | "activeBorder" | "smoothScrolling" => Value::Bool(false),
        "selectionFg" | "selectionBg" => Value::from("theme"),
        "boldItalic" | "tabIconColor" => Value::from("always"),
        "optionKey" => Value::from("automatic"),
        "activeBorderColor" => Value::from("accent"),
        "activeBorderHex" => Value::from("#4C8BF5"),
        "activeBorderOpacity" => Value::from(0.85),
        "activeBorderAnimation" => Value::from("fade"),
        "tabIconCount" => Value::from(3),
        "sidebarTextSize" => Value::from(0),
        "inactiveFade" => Value::from("surfaceAndContent"),
        // Below 0 % only fugue-palette.js draws the line height (xterm.js takes 1 or more).
        "lineHeight" => Value::from(0),
        // Fast, slow and custom intervals: xterm.js blinks at its own rate without the palette's help.
        "cursorBlink" => Value::from("normal"),
        _ => return None,
    };
    Some(value)
}

/// Fonts without programming ligatures: the page needs no joiner for them (fugue-palette.js has the
/// same list).
pub const LIGATURE_FREE_FONTS: &[&str] = &["Menlo", "Monaco", "Courier New", "SF Mono"];

/// Whether the page should load fugue-palette.js at once: some phase 7 key (web over desktop)
/// differs from the app's default, so only that file draws the page as the preferences say. A
/// key whose value the page draws by itself (a line height of 0 % or more, the Normal and Off
/// blink rates) does not count.
pub fn prefs_need_palette(desktop: &Map<String, Value>, web: &Map<String, Value>) -> bool {
    let pick = |key: &str| web.get(key).filter(|v| !v.is_null()).or_else(|| desktop.get(key));
    // Ligatures (on by default) in a font that has them: only fugue-palette.js joins them.
    let family = pick("fontFamily").and_then(Value::as_str).unwrap_or("Menlo");
    if pick("ligatures") != Some(&Value::Bool(false)) && !LIGATURE_FREE_FONTS.contains(&family) {
        return true;
    }
    desktop.keys().chain(web.keys()).any(|key| {
        let Some(default) = look_pref_default(key) else { return false };
        let Some(value) = web.get(key).or_else(|| desktop.get(key)) else { return false };
        match key.as_str() {
            "lineHeight" => value.as_f64().is_some_and(|v| v < 0.0),
            "cursorBlink" => !matches!(value.as_str(), Some("normal" | "off")),
            // Off is how the page draws without the file; on is decided above.
            "ligatures" => false,
            // Behaviours, not looks: nothing to draw at first paint, so the file's usual
            // loading (when the page is idle, or on first use) is soon enough.
            "autobalance" | "focusFollowsMouse" | "copyOnSelect" | "optionKey" | "smoothScrolling" | "fadeInactiveWindows"
            | "activeBorderAnimation" => false,
            // The server names the panes; the page only shows its titles. Notifications come later.
            "preferGeneratedTitles" | "terminalNotifications" => false,
            // The border's colour and opacity show only with the border on (which counts); the
            // Mac sends its accent colour whatever it is.
            "activeBorderColor" | "activeBorderHex" | "activeBorderOpacity" => false,
            _ => value != &default,
        }
    })
}

/// Whether Terminal Notifications is on (web over desktop, on by default): pages forward a
/// program's OSC 9 / 777 notification as a browser notification.
pub fn prefs_notify(desktop: &Map<String, Value>, web: &Map<String, Value>) -> bool {
    let value = web.get("terminalNotifications").filter(|v| !v.is_null()).or_else(|| desktop.get("terminalNotifications"));
    value != Some(&Value::Bool(false))
}

/// The app's activity sounds (`ProgramActivitySound`), for `status.<state>.soundChoice`.
pub const ACTIVITY_SOUNDS: &[&str] = &["attention", "warning", "error", "success", "ready", "loading", "tap"];

/// The activity states and the switches each has: `status.<state>.<field>`, a bool.
pub const STATUS_STATES: &[&str] = &["working", "blocked", "error", "done"];
pub const STATUS_FIELDS: &[&str] = &["enabled", "tabs", "notifications", "badge", "sound"];

/// What `key` may hold; `None` for a key the page does not have.
pub fn pref_kind(key: &str) -> Option<PrefKind> {
    if let Some(id) = key.strip_prefix("tabButton.") {
        return TAB_BUTTONS.contains(&id).then_some(PrefKind::Bool);
    }
    if let Some(id) = key.strip_prefix("paneButton.") {
        return PANE_BUTTONS.contains(&id).then_some(PrefKind::Bool);
    }
    if let Some(rest) = key.strip_prefix("status.") {
        let (state, field) = rest.split_once('.')?;
        if STATUS_STATES.contains(&state) && field == "soundChoice" {
            return Some(PrefKind::Choice(ACTIVITY_SOUNDS));
        }
        return (STATUS_STATES.contains(&state) && STATUS_FIELDS.contains(&field)).then_some(PrefKind::Bool);
    }
    PREF_SCHEMA.iter().find(|(k, _)| *k == key).map(|(_, kind)| *kind)
}

/// Whether `value` is one `key` may hold.
pub fn valid_pref(key: &str, value: &Value) -> bool {
    let Some(kind) = pref_kind(key) else { return false };
    match kind {
        PrefKind::Choice(options) => value.as_str().is_some_and(|v| options.contains(&v)),
        PrefKind::ThemeId => value.as_str().is_some_and(|v| {
            (1..=64).contains(&v.len()) && v.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
        }),
        PrefKind::FontFamily => value.as_str().is_some_and(|v| {
            (1..=64).contains(&v.chars().count())
                && !v.trim().is_empty()
                && !v.chars().any(|c| c.is_control() || "\"'`;{}<>\\".contains(c))
        }),
        PrefKind::Number(lo, hi) => value.as_f64().is_some_and(|v| v.is_finite() && v >= lo && v <= hi),
        PrefKind::Integer(lo, hi) => value.as_f64().is_some_and(|v| {
            v.is_finite() && v.fract() == 0.0 && v >= lo as f64 && v <= hi as f64
        }),
        PrefKind::Bool => value.is_boolean(),
        PrefKind::Color => value
            .as_str()
            .is_some_and(|v| v.len() == 7 && v.starts_with('#') && v[1..].bytes().all(|b| b.is_ascii_hexdigit())),
        PrefKind::Shortcuts => value.as_object().is_some_and(|map| {
            map.len() <= 256
                && map.iter().all(|(id, v)| {
                    (1..=64).contains(&id.len())
                        && id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
                        && v.as_str().is_some_and(|k| k.chars().count() <= 32 && !k.chars().any(char::is_control))
                })
        }),
    }
}

impl WebShellSettings {
    pub fn path(state_dir: &Path) -> PathBuf {
        state_dir.join(STATE_FILE)
    }

    pub fn load(state_dir: &Path) -> Self {
        std::fs::read(Self::path(state_dir))
            .ok()
            .and_then(|raw| serde_json::from_slice(&raw).ok())
            .unwrap_or_default()
    }

    pub fn save(&self, state_dir: &Path) -> std::io::Result<()> {
        let raw = serde_json::to_vec_pretty(self).map_err(std::io::Error::other)?;
        private_file::write_private_file(&Self::path(state_dir), &raw)
    }

    pub fn has_token(&self) -> bool {
        !self.token.trim().is_empty()
    }

    /// The token that opens the link now: none while Web Shell is off.
    pub fn active_token(&self) -> Option<&str> {
        (self.enabled && self.has_token()).then_some(self.token.as_str())
    }
}

/// A new permanent token: 24 random bytes, hex (the Mac app's format).
pub fn generate_permanent_token() -> String {
    use rand::RngCore;
    let mut bytes = [0u8; 24];
    rand::rng().fill_bytes(&mut bytes);
    hex(&bytes)
}

/// A token handed over by the Mac app: long enough, and only characters a URL keeps as they are.
pub fn is_acceptable_permanent_token(token: &str) -> bool {
    (24..=256).contains(&token.len())
        && token.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

pub fn hex(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        out.push(DIGITS[(b >> 4) as usize] as char);
        out.push(DIGITS[(b & 0x0f) as usize] as char);
    }
    out
}

/// Compares in time independent of where the strings differ.
pub fn constant_time_eq(a: &str, b: &str) -> bool {
    let (a, b) = (a.as_bytes(), b.as_bytes());
    if a.len() != b.len() {
        return false;
    }
    a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

/// HMAC-SHA256 (RFC 2104).
pub fn hmac_sha256(key: &[u8], message: &[u8]) -> [u8; 32] {
    const BLOCK: usize = 64;
    let mut key_block = [0u8; BLOCK];
    if key.len() > BLOCK {
        key_block[..32].copy_from_slice(&Sha256::digest(key));
    } else {
        key_block[..key.len()].copy_from_slice(key);
    }
    let mut inner = Sha256::new();
    inner.update(key_block.map(|b| b ^ 0x36));
    inner.update(message);
    let inner = inner.finalize();
    let mut outer = Sha256::new();
    outer.update(key_block.map(|b| b ^ 0x5c));
    outer.update(inner);
    outer.finalize().into()
}

fn session_mac(permanent_token: &str, nonce: &str, issued_at: &str) -> String {
    let message = format!("fugue-webshell-session|{nonce}|{issued_at}");
    hex(&hmac_sha256(permanent_token.as_bytes(), message.as_bytes()))
}

/// A session token for `permanent_token`, issued at `issued_at` (Unix seconds).
pub fn make_session_token(permanent_token: &str, issued_at: i64) -> String {
    let nonce = uuid::Uuid::new_v4().simple().to_string();
    session_token_with_nonce(permanent_token, &nonce, issued_at)
}

fn session_token_with_nonce(permanent_token: &str, nonce: &str, issued_at: i64) -> String {
    let seconds = issued_at.to_string();
    let mac = session_mac(permanent_token, nonce, &seconds);
    format!("{nonce}.{seconds}.{mac}")
}

/// When `candidate` was issued, if `permanent_token` signed it and it has not expired at `now`.
pub fn verify_session_token(candidate: &str, permanent_token: &str, now: i64) -> Option<i64> {
    if permanent_token.is_empty() || candidate.len() > 128 {
        return None;
    }
    let mut parts = candidate.split('.');
    let (nonce, seconds, mac) = (parts.next()?, parts.next()?, parts.next()?);
    if parts.next().is_some() {
        return None;
    }
    let lower_hex = |s: &str| s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b));
    if nonce.len() != 32
        || !lower_hex(nonce)
        || !(1..=12).contains(&seconds.len())
        || !seconds.bytes().all(|b| b.is_ascii_digit())
        || mac.len() != 64
    {
        return None;
    }
    if !constant_time_eq(mac, &session_mac(permanent_token, nonce, seconds)) {
        return None;
    }
    let issued_at: i64 = seconds.parse().ok()?;
    if issued_at > now + CLOCK_SKEW_SECS || issued_at + SESSION_LIFETIME_SECS <= now {
        return None;
    }
    Some(issued_at)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hmac_matches_rfc_4231() {
        // Test case 2.
        assert_eq!(
            hex(&hmac_sha256(b"Jefe", b"what do ya want for nothing?")),
            "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
        );
        // Test case 6: a key longer than the block.
        assert_eq!(
            hex(&hmac_sha256(&[0xaa; 131], b"Test Using Larger Than Block-Size Key - Hash Key First")),
            "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"
        );
    }

    #[test]
    fn session_tokens_match_the_mac_apps_format() {
        // Computed with the Mac app's formula (CryptoKit HMAC<SHA256>, key = permanent token,
        // message `fugue-webshell-session|<nonce>|<issuedAt>`), here with Python's hmac.
        let token = session_token_with_nonce(
            "0123456789abcdef0123456789abcdef0123456789abcdef",
            "00112233445566778899aabbccddeeff",
            1_765_000_000,
        );
        assert_eq!(
            token,
            "00112233445566778899aabbccddeeff.1765000000.\
             eb1b09a99d7a6bd798ce09d289abd487eb8714ab5786ed446b51dc186495d548"
        );
    }

    #[test]
    fn session_tokens_verify_expire_and_reject_tampering() {
        let perm = "a".repeat(48);
        let now = 1_765_000_000;
        let token = make_session_token(&perm, now);
        assert_eq!(verify_session_token(&token, &perm, now), Some(now));
        // Still valid just before the 30 days are up, not after.
        assert!(verify_session_token(&token, &perm, now + SESSION_LIFETIME_SECS - 1).is_some());
        assert!(verify_session_token(&token, &perm, now + SESSION_LIFETIME_SECS).is_none());
        // Another permanent token (a rotation) rejects it.
        assert!(verify_session_token(&token, &"b".repeat(48), now).is_none());
        assert!(verify_session_token(&token, "", now).is_none());
        // From the future: a little skew only.
        assert!(verify_session_token(&token, &perm, now - 200).is_some());
        assert!(verify_session_token(&token, &perm, now - 301).is_none());
        // Tampered issue date, nonce or MAC.
        let parts: Vec<&str> = token.split('.').collect();
        let later = format!("{}.{}.{}", parts[0], now + 10, parts[2]);
        assert!(verify_session_token(&later, &perm, now + 20).is_none());
        let mut nonce = parts[0].to_string();
        nonce.replace_range(0..1, if nonce.starts_with('0') { "1" } else { "0" });
        assert!(verify_session_token(&format!("{nonce}.{}.{}", parts[1], parts[2]), &perm, now).is_none());
        assert!(verify_session_token(&format!("{}.{}.{}", parts[0], parts[1], "0".repeat(64)), &perm, now).is_none());
        // Malformed.
        for bad in ["", "a.b", "a.b.c.d", &token.to_uppercase(), &format!("{token}.x")] {
            assert!(verify_session_token(bad, &perm, now).is_none(), "{bad}");
        }
    }

    #[test]
    fn relay_preferences_take_the_apps_values_only() {
        assert!(valid_pref("relayTarget", &serde_json::json!("claude")));
        assert!(valid_pref("relayTarget", &serde_json::json!("antigravity")));
        assert!(!valid_pref("relayTarget", &serde_json::json!("agy")), "the app's raw value, not the agent id");
        assert!(valid_pref("relayRole", &serde_json::json!("reviewAndTest")));
        assert!(!valid_pref("relayRole", &serde_json::json!("review")));
        assert!(!valid_pref("relayTarget", &serde_json::json!(1)));
    }

    #[test]
    fn settings_persist_owner_only() {
        let dir = std::env::temp_dir().join(format!("fugue-web-shell-{}", uuid::Uuid::new_v4()));
        assert_eq!(WebShellSettings::load(&dir), WebShellSettings::default());
        let settings = WebShellSettings {
            enabled: true,
            token: generate_permanent_token(),
            appearance: None,
            prefs: WebPrefs::default(),
        };
        assert_eq!(settings.token.len(), 48);
        assert!(is_acceptable_permanent_token(&settings.token));
        settings.save(&dir).unwrap();
        assert_eq!(WebShellSettings::load(&dir), settings);
        assert_eq!(settings.active_token(), Some(settings.token.as_str()));
        assert_eq!(WebShellSettings { enabled: false, ..settings.clone() }.active_token(), None);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(WebShellSettings::path(&dir)).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }
        assert!(!is_acceptable_permanent_token("short"));
        assert!(!is_acceptable_permanent_token(&format!("{}?x", "a".repeat(30))));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
