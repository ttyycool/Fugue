//! Command-palette preference pages. The same preference fields drive the Settings window.
use crate::app_icon::{Choice, Visibility};
use crate::{
    config::{
        CursorStyle, FuguePreferences as Prefs, Motion, ShellIcon, SidebarSwipe, TabIconColor, UpdateAutomation,
    },
    cursor_effect::Effect,
    language::Language,
    terminal_colors::SelectionSource,
    typography::{self, Synthesis},
};
use serde::{Deserialize, Serialize};

#[derive(Default, Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Edge {
    Background,
    #[default]
    Extend,
    Always,
}
#[derive(Default, Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum LinkPolicy {
    #[default]
    Ask,
    Always,
    Never,
}
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Fade {
    Off,
    Surface,
    Content,
    #[default]
    Both,
}
impl Fade {
    pub fn surface(self) -> bool {
        matches!(self, Self::Surface | Self::Both)
    }
    pub fn content(self) -> bool {
        matches!(self, Self::Content | Self::Both)
    }
}
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum BorderColor {
    #[default]
    Accent,
    Cursor,
    Foreground,
    Custom,
}
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum BorderTransition {
    #[default]
    Fade,
    Move,
    Off,
}
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Behavior {
    pub border_color: BorderColor,
    pub custom_rgb: u32,
    pub border_opacity: f32,
    pub border_transition: BorderTransition,
    pub fade: Fade,
    pub inactive_windows: bool,
    pub follow_mouse: bool,
    pub autobalance: bool,
    pub horizontal: f32,
    pub vertical: f32,
    pub edge: Edge,
    pub copy_on_selection: bool,
    pub links: LinkPolicy,
}
impl Default for Behavior {
    fn default() -> Self {
        Self {
            border_color: Default::default(),
            custom_rgb: 0x4c8bf5,
            border_opacity: 0.85,
            border_transition: Default::default(),
            fade: Fade::Both,
            inactive_windows: true,
            follow_mouse: false,
            autobalance: true,
            horizontal: 10.,
            vertical: 6.,
            edge: Edge::Extend,
            copy_on_selection: false,
            links: LinkPolicy::Ask,
        }
    }
}
impl Behavior {
    pub fn normalize(&mut self) {
        if self.custom_rgb > 0xffffff {
            self.custom_rgb = 0x4c8bf5;
        }
        self.border_opacity = if self.border_opacity.is_finite() {
            (self.border_opacity * 100.).round().clamp(15., 100.) / 100.
        } else {
            0.85
        };
        self.horizontal = self.horizontal.clamp(0., 48.);
        self.vertical = self.vertical.clamp(0., 48.);
    }
}

macro_rules! pages {
    ($($kind:ident, $title:literal, $chip:literal,$pin:literal;)+) => {
        #[derive(Debug,PartialEq,Eq,Clone,Copy)]
        pub enum Setting{$($kind),+}
        impl Setting{
            pub const ALL:&'static [Self]=&[$(Self::$kind),+];
            pub fn title(self)->&'static str{match self{$(Self::$kind=>$title),+}}
            pub fn chip(self)->&'static str{match self{$(Self::$kind=>$chip),+}}
            pub fn pin(self)->&'static str{
                if self==Self::OptionKey{return "subpage.optionKey";}
                if self==Self::Interface{return "subpage.interfaceStyle";}
                if self==Self::Cursor{return "subpage.cursorStyle";}
                match self{$(Self::$kind=>concat!("choice.",$pin)),+}
            }
            fn placeholder(self)->&'static str{match self{$(Self::$kind=>concat!("Select ",$chip,"…")),+}}
        }
    }
}
pages! {
    Interface,"Change Interface Style","Interface Style","interfaceStyle";
    Cursor,"Change Cursor Style","Cursor Style","cursorStyle";
    Inactive,"Change Inactive Pane Fade","Fade Inactive Panes","inactiveFade";
    Font, "Change Terminal Font","Terminal Font","terminalFont";
    PaddingColor,"Change Terminal Padding Color","Terminal Padding Color","paddingColor";
    Foreground,"Selection Foreground","Selection Foreground","selectionForeground";
    Background,"Selection Background","Selection Background","selectionBackground";
    Copy,"Set copy on selection","Copy on selection","copyOnSelection";
    Synthesis,"Change Bold and Italic Style","Bold and Italic","boldItalic";
    Shader,"Change Cursor Shader","Cursor Shader","cursorShader";
    Count,"Change Tab Icon Count","Tab Icon Count","tabIconCount";
    IconColor,"Change Tab Icon Color","Tab Icon Color","tabIconColor";
    Shell,"Change Shell Icon Theme","Shell Icon Theme","shellIconTheme";
    SidebarSize,"Change Sidebar Text Size","Sidebar Text Size","sidebarTextSize";
    Swipe,"Change Sidebar Swipe Gesture","Sidebar Swipe Gesture","sidebarSwipe";
    Animation,"Change Animation Style","Animation Style","animationStyle";
    AppIcon,"Change App Icon","App Icon","appIcon";
    AppIconVisibility,"Change App Icon Visibility","Show App Icon","appIconVisibility";
    Language,"Change Language","Language","language";
    Face,"Change Terminal Font Style","Terminal Font Style","fontStyle";
    Spacing,"Change Character Spacing","Character Spacing","characterSpacing";
    Height,"Change Line Height","Line Height","lineHeight";
    Horizontal,"Change Horizontal Padding","Horizontal Padding","horizontalPadding";
    Vertical,"Change Vertical Padding","Vertical Padding","verticalPadding";
    OptionKey,"Change Option Key Behavior","Option Key Behavior","optionKey";
    Links,"Change Links That Open Apps","Links That Open Apps","links";
    Position,"Change Notification Position","Notification Position","notificationPosition";
    Updates,"Change Automatic Updates","Automatic Updates","updateAutomation";
}

// Dynamic rows use the same preference for their verb and their action.
use crate::notifications::Channel;
macro_rules! switches {
    ($p:ident; $($kind:ident, $pin:literal, $on:literal, $off:literal, $field:expr;)+) => {
        #[derive(Debug, PartialEq, Eq, Clone, Copy)]
        pub enum Switch { $($kind),+ }
        impl Switch {
            #[cfg(any(test, feature="visual-tests"))]
            pub const ALL:&'static [Self]=&[$(Self::$kind),+];
            pub fn pin(self) -> &'static str { match self { $(Self::$kind => $pin),+ } }
            pub fn title(self, $p: &Prefs) -> &'static str {
                match self { $(Self::$kind => if $field { $off } else { $on }),+ }
            }
            pub fn toggle(self, $p: &mut Prefs) {
                match self { $(Self::$kind => $field ^= true),+ }
            }
        }
    }
}
switches! { p;
    Tint, "toggleTintWithTheme", "Tint with theme", "Tint with theme", p.tint_with_theme;
    RoundedSelection, "toggleRoundedSelection", "Enable Rounded Selection Corners", "Disable Rounded Selection Corners", p.terminal_colors.rounded_selection;
    Smoothing, "toggleFontSmoothing", "Enable Terminal Font Smoothing", "Disable Terminal Font Smoothing", p.typography.smoothing;
    Ligatures, "toggleLigatures", "Enable Terminal Font Ligatures", "Disable Terminal Font Ligatures", p.typography.ligatures;
    DisplayP3, "toggleDisplayP3", "Enable Display P3 Color Space", "Disable Display P3 Color Space", p.terminal_colors.display_p3;
    ForceCursor, "toggleForceCursor", "Enable Force Cursor Style", "Disable Force Cursor Style", p.force_cursor;
    InactiveWindows, "toggleFadeInactiveWindows", "Enable Fade Panes for Inactive Windows", "Disable Fade Panes for Inactive Windows", p.behavior.inactive_windows;
    LightExtended, "toggleLightExtended", "Enable Extended Light Theme Palette", "Disable Extended Light Theme Palette", p.light_extended_palette;
    DarkExtended, "toggleDarkExtended", "Enable Extended Dark Theme Palette", "Disable Extended Dark Theme Palette", p.dark_extended_palette;
    ForcePalette, "toggleForcePalette", "Enable Force Theme Palette for Text", "Disable Force Theme Palette for Text", p.terminal_colors.force_palette;
    TabActivity, "toggleActivityInTabs", "Show Activity in Tabs", "Hide Activity in Tabs", p.notifications.channels[Channel::Tabs as usize];
    SystemNotifications, "toggleSystemNotifications", "Show System Notifications", "Hide System Notifications", p.notifications.channels[Channel::Notifications as usize];
    Badge, "toggleDockBadge", "Enable Dock Icon Badge", "Disable Dock Icon Badge", p.notifications.channels[Channel::Badge as usize];
    Sound, "toggleActivitySounds", "Enable Activity Sounds", "Disable Activity Sounds", p.notifications.channels[Channel::Sound as usize];
    Idle, "toggleIdleProcesses", "Include Idle Processes in Activity", "Exclude Idle Processes from Activity", p.notifications.include_idle_processes;
    TerminalNotifications, "toggleTerminalNotifications", "Enable Terminal Notifications", "Disable Terminal Notifications", p.notifications.terminal_notifications;
    Processes, "toggleProcessesInTabs", "Show Each Process in Tabs", "Hide Each Process in Tabs", p.notifications.show_processes_in_activity;
}

pub struct Item {
    pub label: String,
    pub checked: bool,
    pub index: usize,
}
const COLORS: [TabIconColor; 4] = [
    TabIconColor::Always,
    TabIconColor::ActivePanes,
    TabIconColor::ActiveTabs,
    TabIconColor::Never,
];
const SHELLS: [ShellIcon; 3] = [ShellIcon::Standard, ShellIcon::Theme, ShellIcon::Accent];
const SIZES: [Option<u8>; 4] = [None, Some(13), Some(14), Some(15)];
pub const CURSORS: [CursorStyle; 3] =
    [CursorStyle::Block, CursorStyle::Bar, CursorStyle::Underline];
pub const FADES: [Fade; 4] = [Fade::Off, Fade::Surface, Fade::Content, Fade::Both];
pub const FADE_LABELS: [&str; 4] = ["Off", "Surface", "Content", "Surface & Content"];
const MOTION: [Motion; 3] = [Motion::Snappy, Motion::Natural, Motion::Off];
const LANG: [Language; 3] = [
    Language::System,
    Language::English,
    Language::SimplifiedChinese,
];
pub const LINK_LABELS: [&str; 3] = ["Ask First", "Always Open", "Never Open"];
pub const LINK: [LinkPolicy; 3] = [LinkPolicy::Ask, LinkPolicy::Always, LinkPolicy::Never];
const EDGES: [Edge; 3] = [Edge::Background, Edge::Extend, Edge::Always];
const SOURCES: [SelectionSource; 3] = [
    SelectionSource::Theme,
    SelectionSource::Foreground,
    SelectionSource::Background,
];
const POSITIONS: [&str; 6] = [
    "Top left",
    "Top center",
    "Top right",
    "Bottom left",
    "Bottom center",
    "Bottom right",
];
impl Setting {
    pub fn hint(self) -> &'static str {
        match self {
            Self::Spacing => "-5–20 px or -50–100%",
            Self::Height => "-25%–100%",
            Self::Horizontal | Self::Vertical => "0–48 pt",
            Self::Copy => "Set copy on selection…",
            _ => self.placeholder(),
        }
    }
    pub fn empty(self, query: &str) -> &'static str {
        let empty = query.trim().is_empty();
        match self {
            Self::Spacing if empty => "Type a spacing in pixels, or a percentage such as 10%",
            Self::Spacing => "Enter a spacing from -5 px to 20 px, or -50% to 100%",
            Self::Height if empty => "Type a line height adjustment in percent",
            Self::Height => "Enter a line height from -25% to 100%",
            Self::Horizontal | Self::Vertical if empty => "Type a padding in points",
            Self::Horizontal | Self::Vertical => "Enter a padding from 0 pt to 48 pt",
            _ => "No matching options",
        }
    }
    pub fn numeric(self) -> bool {
        matches!(
            self,
            Self::Spacing | Self::Height | Self::Horizontal | Self::Vertical
        )
    }
    fn parse(self, q: &str) -> Option<(f32, &'static str)> {
        let q = q.trim().to_ascii_lowercase();
        let (body, suffix) = ["pt", "px", "%"]
            .into_iter()
            .find_map(|s| q.strip_suffix(s).map(|b| (b.trim(), s)))
            .unwrap_or((&q, ""));
        if !body
            .bytes()
            .all(|c| c.is_ascii_digit() || matches!(c, b'-' | b'.'))
        {
            return None;
        }
        let n = body.parse::<f32>().ok()?;
        match (self, suffix) {
            (Self::Height, "" | "%") if (-25.0..=100.).contains(&n) => Some((n, "%")),
            (Self::Spacing, "%") if (-50.0..=100.).contains(&n) => Some((n, "%")),
            (Self::Spacing, "" | "px") if (-5.0..=20.).contains(&n) => Some((n, " px")),
            (Self::Horizontal | Self::Vertical, "" | "pt") if (0.0..=48.).contains(&n) => {
                Some((n, " pt"))
            }
            _ => None,
        }
    }
    pub fn detail(self, p: &Prefs) -> String {
        match self {
            Self::Spacing => format!(
                "{}{}",
                p.typography.spacing,
                if p.typography.percent { "%" } else { " px" }
            ),
            Self::Height => format!("{}%", p.typography.line_adjustment),
            Self::Horizontal => format!("{} pt", p.behavior.horizontal),
            Self::Vertical => format!("{} pt", p.behavior.vertical),
            Self::Count
            | Self::IconColor
            | Self::Shell
            | Self::Animation
            | Self::Updates
            | Self::AppIcon
            | Self::AppIconVisibility
            | Self::Language
            | Self::Swipe
            | Self::SidebarSize
            | Self::Inactive
            | Self::Links => self
                .items(p, "")
                .into_iter()
                .find(|r| r.checked)
                .map(|r| r.label)
                .unwrap_or_default(),
            _ => String::new(),
        }
    }
    pub fn items(self, p: &Prefs, q: &str) -> Vec<Item> {
        let mut rows = vec![];
        let q = q.trim().to_lowercase();
        let tr = |s: &'static str| p.language.text(s);
        let mut add = |index: usize, title: &str, checked: bool| {
            let label = if self == Self::Font {
                title
            } else {
                p.language.text(title)
            };
            if label.to_lowercase().contains(&q) || title.to_lowercase().contains(&q) {
                rows.push(Item {
                    label: label.into(),
                    checked,
                    index,
                });
            }
        };
        macro_rules! list {
            ($values:expr,$labels:expr,$current:expr) => {{
                for (i, v) in $values.iter().enumerate() {
                    add(i, $labels[i], *v == $current)
                }
            }};
        }
        match self {
            Self::Font => {
                for (i, f) in typography::catalog().iter().enumerate() {
                    if f.mono || f.name == p.font_family {
                        add(i, &f.name, f.name == p.font_family)
                    }
                }
            }
            Self::Face => {
                if let Some(f) = typography::family(&p.font_family) {
                    let selected = p.typography.best(f);
                    for (i, face) in f.faces.iter().enumerate() {
                        add(i, &face.name, i == selected)
                    }
                }
            }
            Self::Count => {
                for i in 0..=if p.tab_style.is_sidebar() { 3 } else { 5 } {
                    add(i, &i.to_string(), i == p.max_tab_icons as usize);
                }
            }
            Self::IconColor => list!(
                COLORS,
                ["Always", "For active panes", "For active tabs", "Never"],
                p.tab_icon_color
            ),
            Self::Shell => list!(
                SHELLS,
                ["Default", "Use theme", "Use theme accent"],
                p.shell_icon
            ),
            Self::SidebarSize => list!(
                SIZES,
                ["System", "13 pt", "14 pt", "15 pt"],
                p.sidebar_text_size
            ),
            Self::Updates => list!(UpdateAutomation::ALL, UpdateAutomation::LABELS, p.update_automation),
            Self::Swipe => list!(SidebarSwipe::ALL, SidebarSwipe::LABELS, p.sidebar_swipe),
            Self::Animation => list!(MOTION, ["Snappy", "Natural", "Off"], p.motion),
            // PaletteChoices.swift shortens the dynamic card's Settings label.
            Self::AppIcon => list!(Choice::ALL, ["Default", "Bright", "Twilight"], p.app_icon),
            Self::AppIconVisibility => {
                list!(Visibility::ALL, Visibility::LABELS, p.app_icon_visibility)
            }
            Self::Language => list!(LANG, ["System", "English", "简体中文"], p.language),
            Self::Interface => list!([false, true], ["Classic", "Glass"], p.glass),
            Self::Cursor => list!(CURSORS, CURSORS.map(CursorStyle::label), p.cursor_style),
            Self::Inactive => list!(FADES, FADE_LABELS, p.behavior.fade),
            Self::OptionKey => list!(
                crate::terminal::OptionKey::ALL,
                crate::terminal::OptionKey::LABELS,
                p.option_key
            ),
            Self::Links => list!(LINK, LINK_LABELS, p.behavior.links),
            Self::PaddingColor => list!(
                EDGES,
                ["Background", "Extend", "Extend Always"],
                p.behavior.edge
            ),
            Self::Foreground | Self::Background => list!(
                SOURCES,
                ["Theme", "Cell Foreground", "Cell Background"],
                if self == Self::Foreground {
                    p.terminal_colors.selection_fg
                } else {
                    p.terminal_colors.selection_bg
                }
            ),
            Self::Copy => list!([false, true], ["Off", "On"], p.behavior.copy_on_selection),
            Self::Shader => {
                for (i, fx) in Effect::ALL.iter().enumerate() {
                    add(i, fx.label(), p.cursor_effect == *fx)
                }
            }
            Self::Synthesis => {
                for (i, s) in Synthesis::ALL.iter().enumerate() {
                    add(i, s.label(), p.typography.synthesis == *s)
                }
            }
            Self::Position => {
                for (i, pos) in POSITIONS.iter().enumerate() {
                    add(i, pos, i == p.notifications.position as usize)
                }
            }
            Self::Horizontal | Self::Vertical | Self::Height | Self::Spacing => {
                if let Some((value, suffix)) = self.parse(&q) {
                    let label = tr("Set %@ to %@")
                        .replacen("%@", tr(self.chip()), 1)
                        .replacen("%@", &format!("{value}{suffix}"), 1);
                    rows.push(Item {
                        label,
                        index: 0,
                        checked: false,
                    })
                }
            }
        }
        rows
    }
    pub fn apply(self, p: &mut Prefs, query: &str, index: usize) -> bool {
        if !self.items(p, query).iter().any(|i| i.index == index) {
            return false;
        }
        match self {
            Self::Font => {
                let f = &typography::catalog()[index];
                let face = &f.faces[p.typography.best(f)];
                p.font_family = f.name.clone();
                p.typography.choose(face);
                p.typography.normalize(&p.font_family);
            }
            Self::Face => {
                if let Some(f) = typography::family(&p.font_family) {
                    p.typography.choose(&f.faces[index]);
                }
            }
            Self::Count => p.max_tab_icons = index as u8,
            Self::IconColor => p.tab_icon_color = COLORS[index],
            Self::Shell => p.shell_icon = SHELLS[index],
            Self::SidebarSize => p.sidebar_text_size = SIZES[index],
            Self::Updates => p.update_automation = UpdateAutomation::ALL[index],
            Self::Swipe => p.sidebar_swipe = SidebarSwipe::ALL[index],
            Self::Animation => p.motion = MOTION[index],
            Self::AppIcon => p.app_icon = Choice::ALL[index],
            Self::AppIconVisibility => p.app_icon_visibility = Visibility::ALL[index],
            Self::Language => p.language = LANG[index],
            Self::Interface => p.glass = index == 1,
            Self::Cursor => p.cursor_style = CURSORS[index],
            Self::Inactive => p.behavior.fade = FADES[index],
            Self::OptionKey => p.option_key = crate::terminal::OptionKey::ALL[index],
            Self::Links => p.behavior.links = LINK[index],
            Self::PaddingColor => p.behavior.edge = EDGES[index],
            Self::Foreground => p.terminal_colors.selection_fg = SOURCES[index],
            Self::Background => p.terminal_colors.selection_bg = SOURCES[index],
            Self::Copy => p.behavior.copy_on_selection = index == 1,
            Self::Shader => p.cursor_effect = Effect::ALL[index],
            Self::Synthesis => p.typography.synthesis = Synthesis::ALL[index],
            Self::Position => p.notifications.position = index as u8,
            Self::Horizontal | Self::Vertical | Self::Height | Self::Spacing => {
                let Some((n, unit)) = self.parse(query) else {
                    return false;
                };
                match self {
                    Self::Horizontal => p.behavior.horizontal = n,
                    Self::Vertical => p.behavior.vertical = n,
                    Self::Height => p.typography.line_adjustment = n,
                    _ => {
                        p.typography.percent = unit == "%";
                        p.typography.spacing = n
                    }
                }
            }
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn app_icon_page_has_short_default_and_reopens_on_the_saved_value() {
        let mut p = Prefs::default();
        p.language = Language::English;
        let page = Setting::AppIcon;
        let rows = page.items(&p, "");
        assert_eq!(rows[0].label, "Default");
        assert!(rows[0].checked);
        assert!(page.apply(&mut p, "", 1));
        let rows = page.items(&p, "");
        assert_eq!(rows.iter().position(|r| r.checked), Some(1));
        assert_eq!(rows[1].label, "Bright");
        assert_eq!(page.items(&p, "light")[0].index, 2);
        assert_eq!(Choice::LABELS[0], "Default — Dynamic");
    }
    #[test]
    fn choices_and_filters_keep_original_indices() {
        let mut p = Prefs::default();
        p.language = Language::English;
        for page in Setting::ALL {
            if page.numeric() {
                continue;
            }
            let items = page.items(&p, "");
            assert!(!items.is_empty(), "{page:?}");
            assert_eq!(items.iter().filter(|i| i.checked).count(), 1, "{page:?}");
            let row = items.last().unwrap();
            let mut changed = p.clone();
            assert!(page.apply(&mut changed, &row.label, row.index), "{page:?}");
            assert!(
                page.items(&changed, "")
                    .iter()
                    .any(|i| i.index == row.index && i.checked),
                "{page:?}"
            );
            let command = crate::chrome::AppCommand::Preference(*page);
            assert!(
                !crate::palette_search::keywords(command).is_empty(),
                "{page:?}"
            );
        }
        assert!(Setting::Count.apply(&mut p, "5", 5));
        p.tab_style = crate::config::TabStyle::Right;
        assert_eq!(Setting::Count.items(&p, "").len(), 4);
        assert!(!Setting::Count.apply(&mut p, "5", 5));
        assert!(Setting::Count.apply(&mut p, "3", 3));
        assert_eq!(Setting::Count.detail(&p), "3");
        assert!(Setting::IconColor.apply(&mut p, "active tabs", 2));
        assert_eq!(p.tab_icon_color, TabIconColor::ActiveTabs);
        assert!(Setting::Swipe.apply(&mut p, "Option-swipe", 1));
        assert_eq!(p.sidebar_swipe, SidebarSwipe::OptionSwipe);
        assert!(Setting::Swipe.items(&p, "").get(1).unwrap().checked);
    }

    #[test]
    fn typed_options_validate_units_limits_and_persist() {
        use Setting::*;
        let mut p = Prefs::default();
        for (page, bad, good, value) in [
            (Height, "-26%", "-25%", "-25%"),
            (Horizontal, "49", "48pt", "48 pt"),
            (Vertical, "0px", "0", "0 pt"),
            (Spacing, "-6px", "-5px", "-5 px"),
            (Spacing, "101%", "-50%", "-50%"),
            (Height, "NaN", "25.5%", "25.5%"),
        ] {
            for q in [bad, "", "NaN", "1e1", "1ms", "pt", "--2"] {
                let before = page.detail(&p);
                assert!(!page.apply(&mut p, q, 0));
                assert_eq!(page.detail(&p), before);
            }
            assert!(page.apply(&mut p, good, 0));
            assert_eq!(page.detail(&p), value);
            let reloaded: Prefs = serde_json::from_slice(&serde_json::to_vec(&p).unwrap()).unwrap();
            assert_eq!(page.detail(&reloaded), value);
        }
    }
}

#[test]
fn palette_switches_change_the_shared_setting_and_reverse_the_label() {
    let mut prefs = Prefs::default();
    let mut pins = std::collections::HashSet::new();
    for &toggle in Switch::ALL {
        assert!(pins.insert(toggle.pin()));
        let before = prefs.clone();
        let old = toggle.title(&prefs);
        toggle.toggle(&mut prefs);
        assert_ne!(prefs, before);
        if toggle != Switch::Tint {
            assert_ne!(toggle.title(&prefs), old);
        }
        toggle.toggle(&mut prefs);
        assert_eq!(prefs, before);
        assert_eq!(toggle.title(&prefs), old);
    }
}
