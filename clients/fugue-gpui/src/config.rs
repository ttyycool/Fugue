use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use uuid::Uuid;

/// Matches AppUpdateAutomation and the default in WorkspacePreferencesStore.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum UpdateAutomation {
    Notify,
    #[default]
    Download,
    Install,
}

impl UpdateAutomation {
    pub const ALL: [Self; 3] = [Self::Notify, Self::Download, Self::Install];
    pub const LABELS: [&'static str; 3] = ["Notify", "Download", "Install when Idle"];
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TabStyle {
    Left,
    Right,
    Above,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TabButton {
    Activity,
    CommandPalette,
    NewTab,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PaneButton {
    SplitRight,
    SplitDown,
    FloatPane,
    ZoomPane,
    MinimizeFloating,
    ClosePane,
}

impl TabStyle {
    pub fn is_sidebar(self) -> bool {
        matches!(self, TabStyle::Left | TabStyle::Right)
    }

    pub fn label(self) -> &'static str {
        match self {
            TabStyle::Left => "Left Side",
            TabStyle::Right => "Right Side",
            TabStyle::Above => "Above",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PaneStyle {
    Comfortable,
    Compact,
}

impl PaneStyle {
    pub fn label(self) -> &'static str {
        match self {
            PaneStyle::Comfortable => "Comfortable",
            PaneStyle::Compact => "Compact",
        }
    }

    pub fn gap_px(self) -> f32 {
        match self {
            PaneStyle::Comfortable => 8.0,
            PaneStyle::Compact => 0.0,
        }
    }

    pub fn corner_radius_px(self) -> f32 {
        match self {
            PaneStyle::Comfortable => 10.0,
            PaneStyle::Compact => 0.0,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CursorStyle {
    Block,
    Bar,
    Underline,
}

impl CursorStyle {
    pub fn label(self) -> &'static str {
        match self {
            CursorStyle::Block => "Block",
            CursorStyle::Bar => "Bar",
            CursorStyle::Underline => "Underline",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum RemoteHostKind {
    Ssh,
    Http,
    Https,
}

impl RemoteHostKind {
    pub fn badge(self) -> &'static str {
        match self {
            RemoteHostKind::Ssh => "SSH",
            RemoteHostKind::Http => "HTTP",
            RemoteHostKind::Https => "HTTPS",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteHostRecord {
    pub id: Uuid,
    pub label: String,
    pub address: String,
    pub kind: RemoteHostKind,
    #[serde(default)]
    pub token: Option<String>,
}

impl RemoteHostRecord {
    pub(crate) fn same_connection(&self, other: &Self) -> bool {
        self.id == other.id && self.address == other.address
            && self.kind == other.kind && self.token == other.token
    }

    pub fn display_name(&self) -> String {
        let trimmed = self.label.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
        if let Ok(parsed) = crate::remote::ParsedRemoteAddress::parse(&self.address) {
            return parsed.display_host;
        }
        self.address.clone()
    }
}

#[derive(Clone, Copy, Default, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum SidebarSwipe {
    #[default]
    Swipe,
    OptionSwipe,
    Off,
}
impl SidebarSwipe {
    pub const ALL: [Self; 3] = [Self::Swipe, Self::OptionSwipe, Self::Off];
    pub const LABELS: [&'static str; 3] = ["Swipe", "Option-swipe", "Off"];
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct FuguePreferences {
    #[serde(default)]
    pub follow_system: bool,
    pub language: crate::language::Language,
    pub app_icon: crate::app_icon::Choice,
    pub app_icon_visibility: crate::app_icon::Visibility,
    pub fill_tabs: bool,
    pub glass: bool,
    pub pane_glass: bool,
    pub tint_with_theme: bool,
    pub sidebar_text_size: Option<u8>,
    pub max_tab_icons: u8,
    pub bounces_tab_icons: bool,
    pub tab_icon_color: TabIconColor,
    pub shell_icon: ShellIcon,
    pub motion: Motion,
    pub dark_mode: bool,
    pub dark_theme_id: String,
    pub light_theme_id: String,
    pub light_extended_palette: bool,
    pub dark_extended_palette: bool,
    pub custom_themes: Vec<crate::theme::FugueTheme>,
    pub tab_style: TabStyle,
    pub last_sidebar_style: TabStyle,
    pub hidden_tab_buttons: Vec<TabButton>,
    pub hidden_pane_buttons: Vec<PaneButton>,
    pub pane_style: PaneStyle,
    pub sidebar_width: f32,
    pub developer_mode: bool,
    pub cached_grid: bool,
    pub update_automation: UpdateAutomation,
    pub show_window_on_launch: bool,
    pub keep_running_after_last_window_closed: bool,
    pub sidebar_visible: bool,
    pub preserve_sidebar_width: bool,
    pub sidebar_swipe: SidebarSwipe,
    pub trackpad_gestures: bool,
    pub smooth_scrolling: bool,
    pub smooth_terminal_resizing: bool,
    pub startup_command: String,
    #[serde(alias = "resetTabNameOnSessionClear")]
    pub reset_tab_on_clear: bool,
    #[serde(alias = "sessionClearTabNameTemplate")]
    pub clear_tab_template: String,
    #[serde(alias = "serverFocusRequestsEnabled")]
    pub server_focus_requests_enabled: bool,
    pub prefer_generated_titles: bool,
    pub show_recent_paths: bool,
    pub restore_sessions_on_launch: bool,
    pub show_key_sequence_hints: bool,
    pub option_key: crate::terminal::OptionKey,
    pub confirm_unsafe_paste: bool,
    #[serde(alias = "requireExternalDomainApproval")]
    pub require_external_domain_approval: bool,
    pub pastes_on_middle_click: bool,
    pub scrollback_mib: usize,
    pub match_program_backgrounds: bool,
    pub show_pane_headers: bool,
    pub highlight_active_pane: bool,
    pub link_approvals: std::collections::HashMap<String, String>,
    pub behavior: crate::palette_options::Behavior,
    pub terminal_colors: crate::terminal_colors::TerminalColors,
    #[serde(skip_serializing)]
    pub bold_font: bool,
    pub typography: crate::typography::Typography,
    pub custom_blink: bool,
    pub font_family: String,
    pub font_size: f32,
    pub cursor_style: CursorStyle,
    pub force_cursor: bool,
    pub cursor_shaders: bool,
    pub cursor_effect: crate::cursor_effect::Effect,
    pub relay_role: crate::relay::Role,
    #[serde(alias = "pinnedPaletteCommands")]
    pub pinned_palette_commands: Vec<String>,
    pub shortcuts: crate::shortcuts::Bindings,
    pub notifications: crate::notifications::Notifications,
    pub blink_ms: u16,
    // Older preference files use zero as Off. Remember the interval
    // separately only while paused, keeping blink_ms compatible.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub paused_blink_ms: Option<u16>,
    pub remote_hosts: Vec<RemoteHostRecord>,
}

impl Default for FuguePreferences {
    fn default() -> Self {
        let default_font = crate::typography::default_family();
        Self {
            follow_system: true,
            language: Default::default(),
            app_icon: Default::default(),
            app_icon_visibility: Default::default(),
            fill_tabs: false,
            glass: false,
            pane_glass: false,
            tint_with_theme: true,
            sidebar_text_size: None,
            max_tab_icons: 3,
            bounces_tab_icons: true,
            tab_icon_color: Default::default(),
            shell_icon: Default::default(),
            motion: Motion::default(),
            dark_mode: true,
            light_extended_palette: true,
            dark_extended_palette: true,
            custom_themes: Vec::new(),
            dark_theme_id: "merino-dark".to_string(),
            light_theme_id: "lavender-postcard".to_string(),
            tab_style: TabStyle::Above,
            last_sidebar_style: TabStyle::Left,
            hidden_tab_buttons: Vec::new(),
            hidden_pane_buttons: Vec::new(),
            pane_style: PaneStyle::Comfortable,
            sidebar_width: 240.0,
            developer_mode: false,
            cached_grid: false,
            update_automation: Default::default(),
            show_window_on_launch: true,
            keep_running_after_last_window_closed: false,
            sidebar_visible: true,
            preserve_sidebar_width: true,
            sidebar_swipe: SidebarSwipe::Swipe,
            trackpad_gestures: true,
            smooth_scrolling: false,
            smooth_terminal_resizing: true,
            startup_command: String::new(),
            reset_tab_on_clear: false,
            clear_tab_template: crate::session_clear::DEFAULT.to_owned(),
            server_focus_requests_enabled: true,
            prefer_generated_titles: true,
            show_recent_paths: true,
            restore_sessions_on_launch: false,
            show_key_sequence_hints: true,
            option_key: Default::default(),
            confirm_unsafe_paste: true,
            require_external_domain_approval: false,
            pastes_on_middle_click: true,
            scrollback_mib: 16,
            match_program_backgrounds: true,
            show_pane_headers: true,
            highlight_active_pane: false,
            font_family: default_font,
            font_size: 12.0,
            link_approvals: Default::default(),
            behavior: Default::default(),
            terminal_colors: Default::default(),
            bold_font: false,
            typography: Default::default(),
            custom_blink: false,
            cursor_style: CursorStyle::Block,
            force_cursor: false,
            cursor_shaders: false,
            cursor_effect: Default::default(),
            relay_role: Default::default(),
            pinned_palette_commands: Vec::new(),
            shortcuts: Default::default(),
            notifications: Default::default(),
            blink_ms: 500,
            paused_blink_ms: None,
            remote_hosts: Vec::new(),
        }
    }
}

enum SidebarChange {
    None,
    Width,
    Visibility,
}

impl FuguePreferences {
    pub fn configure_blink(&mut self, ms: u16, custom: bool) {
        self.custom_blink = custom;
        if ms == 0 && !custom {
            if self.blink_ms != 0 {
                self.paused_blink_ms = Some(self.blink_ms);
            }
            self.blink_ms = 0;
        } else {
            let interval = if ms == 0 { self.paused_blink_ms.unwrap_or(500) } else { ms };
            self.blink_ms = interval.clamp(1, 60_000);
            self.paused_blink_ms = None;
        }
    }

    pub fn selected_theme(&self, dark: bool) -> crate::theme::FugueTheme {
        let id = if dark {
            &self.dark_theme_id
        } else {
            &self.light_theme_id
        };
        let mut t = self
            .custom_themes
            .iter()
            .find(|t| t.dark == dark && &t.id == id)
            .unwrap_or_else(|| {
                crate::theme::FugueTheme::resolve(dark, &self.dark_theme_id, &self.light_theme_id)
            })
            .clone();
        t.extended = if dark {
            self.dark_extended_palette
        } else {
            self.light_extended_palette
        };
        t
    }
    pub fn config_path() -> PathBuf {
        #[cfg(debug_assertions)]
        if let Some(dir) = std::env::var_os("FUGUE_GPUI_DEV_DIR") {
            return PathBuf::from(dir).join("gpui-prefs.json");
        }
        let base = dirs::config_dir()
            .or_else(dirs::home_dir)
            .unwrap_or_else(|| PathBuf::from("."));
        base.join("Fugue").join("gpui-prefs.json")
    }

    pub fn load() -> Self {
        Self::load_from(&Self::config_path())
    }

    fn load_from(path: &std::path::Path) -> Self {
        if let Ok(raw) = std::fs::read_to_string(path) {
            if let Ok(mut prefs) = serde_json::from_str::<Self>(&raw) {
                if std::mem::take(&mut prefs.bold_font) {
                    prefs.typography.weight = 700;
                }
                prefs.font_size = prefs.font_size.clamp(8., 64.);
                prefs.normalize_tab_style();
                prefs.behavior.normalize();
                prefs.typography.normalize(&prefs.font_family);
                prefs.sidebar_width = prefs.sidebar_width.round().clamp(167., 480.);
                prefs.custom_themes.truncate(256);
                let mut ids = std::collections::HashSet::new();
                prefs
                    .custom_themes
                    .retain(|t| t.raw.valid_custom() && ids.insert(t.id.clone()));
                prefs.normalize_themes();
                return prefs;
            }
        }
        Self::default()
    }

    fn normalize_tab_style(&mut self) {
        if self.tab_style.is_sidebar() {
            self.last_sidebar_style = self.tab_style;
        } else {
            self.sidebar_visible = true;
            if !self.last_sidebar_style.is_sidebar() {
                self.last_sidebar_style = TabStyle::Left;
            }
        }
    }

    pub fn set_tab_style(&mut self, style: TabStyle) {
        self.tab_style = style;
        self.normalize_tab_style();
    }

    pub fn save(&self) {
        self.save_change(SidebarChange::None);
    }

    pub fn save_sidebar_visibility(&self) {
        self.save_change(SidebarChange::Visibility);
    }

    pub fn save_sidebar_width(&self) {
        self.save_change(SidebarChange::Width);
    }

    fn save_change(&self, change: SidebarChange) {
        if let Err(error) = self.save_to(&Self::config_path(), change) {
            tracing::warn!("Could not save preferences: {error}");
        }
    }

    fn save_to(&self, path: &std::path::Path, change: SidebarChange) -> std::io::Result<()> {
        use std::io::Write;
        // A background window may have a different sidebar. Preserve the last
        // explicit choice for new windows when saving an unrelated setting.
        #[derive(Deserialize)]
        struct Sidebar {
            sidebar_width: Option<f32>,
            sidebar_visible: Option<bool>,
        }
        let mut saved = self.clone();
        if let Some(old) = std::fs::read(path)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Sidebar>(&bytes).ok())
        {
            if !matches!(change, SidebarChange::Width) {
                saved.sidebar_width = old.sidebar_width.unwrap_or(saved.sidebar_width);
            }
            if !matches!(change, SidebarChange::Visibility) {
                saved.sidebar_visible = old.sidebar_visible.unwrap_or(saved.sidebar_visible);
            }
        }
        saved.normalize_tab_style();
        // Keep the last readable preferences if writing a large palette
        // fails. The temporary file has to be on the destination volume.
        let parent = path.parent().unwrap_or_else(|| std::path::Path::new("."));
        std::fs::create_dir_all(parent)?;
        let bytes = serde_json::to_vec_pretty(&saved)?;
        let mut tmp = tempfile::NamedTempFile::new_in(parent)?;
        tmp.write_all(&bytes)?;
        tmp.persist(path).map_err(|e| e.error)?;
        Ok(())
    }
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Motion {
    #[default]
    Snappy,
    Natural,
    Off,
}

impl Motion {
    // SwiftUI easeInOut is the timing curve (0.42,0) (0.58,1).
    pub(crate) fn ease_in_out(t: f32) -> f32 {
        if t <= 0. {
            return 0.;
        }
        if t >= 1. {
            return 1.;
        }
        let mut u = t;
        for _ in 0..4 {
            let x = u * (1.26 + u * (-0.78 + 0.52 * u));
            u -= (x - t) / (1.26 + u * (-1.56 + 1.56 * u));
        }
        u * u * (3. - 2. * u)
    }

    // Unit step of the mass-1 springs in Sources/Fugue/Appearance.swift.
    pub fn progress(self, seconds: f32, chrome: bool) -> f32 {
        match self {
            Self::Off => 1.,
            Self::Snappy => {
                let t = 800_f32.sqrt() * seconds;
                1. - (1. + t) * (-t).exp()
            }
            Self::Natural => {
                let decay: f32 = if chrome { 31.34645 } else { 28.95 } / 2.;
                let frequency = (340. - decay * decay).sqrt();
                let t = frequency * seconds;
                1. - (-decay * seconds).exp() * (t.cos() + decay / frequency * t.sin())
            }
        }
    }
}

#[test]
fn mac_spring_responses() {
    assert_eq!(Motion::Off.progress(0., true), 1.);
    for chrome in [false, true] {
        assert!(Motion::Natural.progress(0.29, chrome) > 1.);
        assert!(Motion::Snappy.progress(0.29, chrome) < 1.);
        for motion in [Motion::Natural, Motion::Snappy] {
            assert_eq!(motion.progress(0., chrome), 0.);
            assert!((motion.progress(0.6, chrome) - 1.).abs() < 0.001);
        }
    }
}

pub fn system_dark(window: &gpui::Window) -> bool {
    matches!(
        window.appearance(),
        gpui::WindowAppearance::Dark | gpui::WindowAppearance::VibrantDark
    )
}

pub fn reduce_motion() -> bool {
    #[cfg(windows)]
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            SystemParametersInfoW, SPI_GETCLIENTAREAANIMATION,
        };
        let mut enabled = 1i32;
        // SPI_GETCLIENTAREAANIMATION writes one BOOL and doesn't change the system preference.
        unsafe {
            SystemParametersInfoW(
                SPI_GETCLIENTAREAANIMATION,
                0,
                (&mut enabled as *mut i32).cast(),
                0,
            );
        }
        enabled == 0
    }
    #[cfg(not(windows))]
    false
}

#[test]
fn old_preferences_preserve_explicit_appearance() {
    let old: FuguePreferences =
        serde_json::from_str(r#"{"dark_mode":false,"tab_style":"right"}"#).unwrap();
    assert!(!old.follow_system && !old.dark_mode);
    assert_eq!(old.tab_style, TabStyle::Right);
    assert_eq!(old.motion, Motion::Snappy);
    assert_eq!(old.update_automation, UpdateAutomation::Download);
    assert!(old.show_window_on_launch);
    assert!(!old.keep_running_after_last_window_closed);
    assert!(FuguePreferences::default().follow_system);
    assert!(!old.require_external_domain_approval);
    let enabled: FuguePreferences =
        serde_json::from_str(r#"{"requireExternalDomainApproval":true}"#).unwrap();
    assert!(enabled.require_external_domain_approval);
    assert_eq!(serde_json::to_value(enabled).unwrap()["require_external_domain_approval"], true);
}

impl FuguePreferences {
    pub(crate) fn normalize_themes(&mut self) {
        self.light_theme_id = self.selected_theme(false).id.clone();
        self.dark_theme_id = self.selected_theme(true).id.clone();
    }
    // Publish the library and the selected IDs as one change. Other
    // workspaces observe only committed preferences, never the trial copy.
    pub(crate) fn commit_theme_change(
        &mut self,
        change: impl FnOnce(&mut Self) -> Result<(), &'static str>,
    ) -> Result<(), &'static str> {
        self.commit_theme_change_to(&Self::config_path(), change)
    }

    fn commit_theme_change_to(
        &mut self,
        path: &std::path::Path,
        change: impl FnOnce(&mut Self) -> Result<(), &'static str>,
    ) -> Result<(), &'static str> {
        let mut next = self.clone();
        change(&mut next)?;
        next.normalize_themes();
        next.save_to(path, SidebarChange::None).map_err(|error| {
            tracing::warn!("Could not save theme preferences: {error}");
            "Could not save theme changes. Check available disk space and file permissions, then try again."
        })?;
        *self = next;
        Ok(())
    }

    pub(crate) fn store_theme(
        &mut self,
        mut raw: crate::theme::RawTheme,
    ) -> Result<crate::theme::FugueTheme, &'static str> {
        if !raw.valid_custom() {
            return Err("The imported theme has an invalid name or color data.");
        }
        let found = self.custom_themes.iter().position(|v| {
            v.id == raw.id
                || (raw.source_file_name.is_some()
                    && v.name == raw.name
                    && v.raw.source_file_name == raw.source_file_name)
        });
        if let Some(i) = found {
            raw.id = self.custom_themes[i].id.clone()
        } else if self.custom_themes.len() >= 256 {
            return Err("Remove a custom theme before adding another.");
        }
        let theme = crate::theme::FugueTheme::from(raw);
        if let Some(i) = found {
            self.custom_themes[i] = theme.clone()
        } else {
            self.custom_themes.push(theme.clone())
        }
        self.normalize_themes();
        if theme.dark {
            self.dark_theme_id = theme.id.clone();
        } else {
            self.light_theme_id = theme.id.clone();
        }
        Ok(theme)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize, Default)]
pub enum TabIconColor {
    #[default]
    Always,
    ActivePanes,
    ActiveTabs,
    Never,
}
impl TabIconColor {
    pub fn colored(self, selected: bool, front: bool) -> bool {
        match self {
            Self::Always => true,
            Self::ActivePanes => selected && front,
            Self::ActiveTabs => selected,
            Self::Never => false,
        }
    }
}
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize, Default)]
pub enum ShellIcon {
    #[default]
    Standard,
    Theme,
    Accent,
}

#[test]
fn last_sidebar_side_survives_above_and_legacy_layouts() {
    let mut p: FuguePreferences =
        serde_json::from_str(r#"{"tab_style":"right","sidebar_visible":false}"#).unwrap();
    p.normalize_tab_style();
    assert_eq!(p.last_sidebar_style, TabStyle::Right);
    assert!(!p.sidebar_visible);
    p.set_tab_style(TabStyle::Left);
    assert!(!p.sidebar_visible);
    assert_eq!(p.last_sidebar_style, TabStyle::Left);
    p.set_tab_style(TabStyle::Above);
    assert_eq!(p.last_sidebar_style, TabStyle::Left);
    assert!(p.sidebar_visible);
    p.last_sidebar_style = TabStyle::Above;
    p.normalize_tab_style();
    assert_eq!(p.last_sidebar_style, TabStyle::Left);
}

#[cfg(test)]
mod theme_tests {
    use super::*;
    use crate::theme::{FugueTheme, RawTheme};

    fn custom() -> RawTheme {
        let mut t = FugueTheme::default_light().raw.clone();
        t.name = "Mint".into();
        t.id = format!("custom-{}", uuid::Uuid::new_v4());
        t.cursor_text = Some(t.colors["background"]);
        t
    }

    #[test]
    fn theme_record_and_selection_move_between_appearances_and_reload_together() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("prefs.json");
        let mut prefs = FuguePreferences::default();
        let mut raw = custom();
        let id = raw.id.clone();
        prefs.light_extended_palette = false;
        prefs
            .commit_theme_change_to(&path, |p| p.store_theme(raw.clone()).map(drop))
            .unwrap();
        let mut prefs = FuguePreferences::load_from(&path);
        assert_eq!(prefs.selected_theme(false).id, id);
        assert!(!prefs.selected_theme(false).extended);
        raw.colors.insert("background".into(), 0x001122);
        raw.derive_roles();
        prefs
            .commit_theme_change_to(&path, |p| p.store_theme(raw).map(drop))
            .unwrap();
        let mut prefs = FuguePreferences::load_from(&path);
        assert_eq!(prefs.custom_themes.len(), 1);
        assert_eq!(prefs.light_theme_id, FugueTheme::default_light().id);
        assert_eq!(prefs.dark_theme_id, id);
        assert_eq!(
            prefs.selected_theme(true).raw.colors["background"],
            0x001122
        );
        prefs
            .commit_theme_change_to(&path, |p| {
                p.custom_themes.clear();
                Ok(())
            })
            .unwrap();
        let restored = FuguePreferences::load_from(&path);
        assert!(restored.custom_themes.is_empty());
        assert_eq!(restored.dark_theme_id, FugueTheme::default_dark().id);
        assert!(!restored.light_extended_palette);
    }

    #[test]
    fn failed_write_or_validation_keeps_the_previous_file_and_memory() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("prefs.json");
        let mut prefs = FuguePreferences::default();
        prefs.save_to(&path, SidebarChange::None).unwrap();
        let before = prefs.clone();
        let file = std::fs::read(&path).unwrap();
        let mut raw = custom();
        let result = prefs.commit_theme_change_to(&path.join("blocked"), |p| {
            p.store_theme(raw.clone()).map(drop)
        });
        assert!(result.is_err());
        assert_eq!(prefs, before);
        raw.palette_overrides.insert(9, 0x112233);
        assert!(prefs
            .commit_theme_change_to(&path, |p| p.store_theme(raw).map(drop))
            .is_err());
        assert_eq!(prefs, before);
        assert_eq!(std::fs::read(&path).unwrap(), file);
    }

    #[test]
    fn invalid_custom_entries_do_not_remove_valid_neighbors_or_leave_stale_ids() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("prefs.json");
        let mut prefs = FuguePreferences::default();
        let valid = custom();
        let mut broken = custom();
        broken.palette_base = Some([(16, 0x112233)].into_iter().collect());
        assert!(!broken.valid_custom());
        broken.palette_base = None;
        broken.ansi[3] = 0x1000000;
        assert!(!broken.valid_custom());
        broken.ansi[3] = 0;
        broken.source_file_name = Some("../invalid".into());
        assert!(!broken.valid_custom());
        prefs.light_theme_id = broken.id.clone();
        prefs.custom_themes = vec![broken.into(), valid.clone().into(), valid.clone().into()];
        prefs.save_to(&path, SidebarChange::None).unwrap();
        let loaded = FuguePreferences::load_from(&path);
        assert_eq!(loaded.light_theme_id, FugueTheme::default_light().id);
        assert_eq!(loaded.custom_themes.len(), 1);
        assert_eq!(loaded.custom_themes[0].id, valid.id);
    }
}

#[test]
fn saving_another_window_does_not_replace_persisted_sidebar_choices() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("prefs.json");
    let mut a = FuguePreferences::default();
    a.set_tab_style(TabStyle::Right);
    let mut b = a.clone();
    a.sidebar_width = 303.;
    a.save_to(&path, SidebarChange::Width).unwrap();
    b.sidebar_visible = false;
    b.save_to(&path, SidebarChange::Visibility).unwrap();
    a.font_size = 18.;
    a.save_to(&path, SidebarChange::None).unwrap();
    let p: FuguePreferences = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    assert_eq!(
        (
            p.sidebar_width,
            p.sidebar_visible,
            p.font_size,
            p.last_sidebar_style
        ),
        (303., false, 18., TabStyle::Right)
    );
}
