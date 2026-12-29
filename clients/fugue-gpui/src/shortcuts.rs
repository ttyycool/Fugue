//! Shortcut identities match ShortcutCatalog.swift. Store only explicit changes.
//! An empty list deliberately disables a default, including after a transfer.
use crate::model::Direction;
use crate::{
    chrome::AppCommand::{self, *},
    language::Language,
};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Action {
    pub id: &'static str,
    pub section: &'static str,
    pub title: &'static str,
    pub command: AppCommand,
    pub default: &'static str,
}
macro_rules! catalog {
    ($($section:literal => [$($id:literal,$title:literal,$command:expr,$key:literal;)*])*)=>{
        pub const ACTIONS:&[Action]=&[$($(Action{id:$id,section:$section,title:$title,command:$command,default:$key},)*)*];
    }
}
catalog! {
    "Global"=>[
        "toggleVisibility","Toggle Visibility",ToggleVisibility,"";
    ]
    "Window"=>[
        "newWindow","New Window",NewWindow,"ctrl-n";
        "closeWindow","Close Window",CloseWindow,"ctrl-shift-w";
        "toggleFullScreen","Toggle Full Screen",ToggleFullScreen,"ctrl-alt-f";
        "closePane","Close",ClosePane,"ctrl-w";
    ]
    "App"=>[
        "palette","Command Palette…",OpenCommandPalette,"ctrl-shift-p";
        "settings","Settings…",OpenSettings,"ctrl-,";
        "diagnostics","Fugue Diagnostics",OpenDiagnostics,"ctrl-shift-,";
        "openOnboarding","Open Onboarding Session…",OpenOnboarding,"";
        "showFugueHelp","Fugue Help",ShowHelp,"ctrl-shift-/";
        "grantPermissions","Grant System Permissions…",GrantPermissions,"";
        "copyVersionInfo","Copy Version Info",CopyVersionInfo,"";
        "copyDebugInfo","Copy Debug Info",CopyDebugInfo,"";
        "installUpdate","Install Update",InstallUpdate,"ctrl-shift-u";
        "relaunchUpdateWhenIdle","Relaunch when Idle",RelaunchUpdateWhenIdle,"ctrl-alt-shift-u";
        "dismissNotice","Dismiss Notification",DismissNotice,"ctrl-shift-.";
        "changeShortcut","Change Shortcut…",ChangeShortcut,"";
        "installAgents","Install Fugue for Agents",InstallAgents,"";
    ]
    "Session"=>[
        "newSession","New Session",NewSession,"ctrl-shift-n";
        "newSessionOnHost","New Session on Host…",NewSessionOnHost,"ctrl-alt-shift-n";
        "changeSession","Change Session…",OpenSessionSwitcher,"ctrl-k";
        "nextSession","Next Session",NextSession,"";
        "previousSession","Previous Session",PreviousSession,"";
        "renameWorkspace","Rename Session",RenameSession,"";
        "closeSession","Close Session",CloseSession,"";
        "refreshSessions","Refresh Sessions",RefreshSessions,"ctrl-shift-r";
        "collapseSession","Collapse Session",CollapseSession(true),"";
        "expandSession","Expand Session",CollapseSession(false),"";
        "collapseOtherSessions","Collapse Other Sessions",CollapseOtherSessions,"";
    ]
    "Tab"=>[
        "newTab","New Tab",NewTab,"ctrl-t";
        "closeOtherTabs","Close Other Tabs",CloseOtherTabs,"";
        "closeTab","Close Tab",CloseTab,"ctrl-alt-w";
        "renameTab","Rename Tab",RenameTab,"";
        "nextTab","Show Next Tab",NextTab,"ctrl-tab";
        "previousTab","Show Previous Tab",PreviousTab,"ctrl-shift-tab";
        "chooseTab.0","Go to Tab 1",ChooseTab(0),"ctrl-1";
        "chooseTab.1","Go to Tab 2",ChooseTab(1),"ctrl-2";
        "chooseTab.2","Go to Tab 3",ChooseTab(2),"ctrl-3";
        "chooseTab.3","Go to Tab 4",ChooseTab(3),"ctrl-4";
        "chooseTab.4","Go to Tab 5",ChooseTab(4),"ctrl-5";
        "chooseTab.5","Go to Tab 6",ChooseTab(5),"ctrl-6";
        "chooseTab.6","Go to Tab 7",ChooseTab(6),"ctrl-7";
        "chooseTab.7","Go to Tab 8",ChooseTab(7),"ctrl-8";
        "chooseTab.-1","Last Tab",ChooseTab(-1),"ctrl-9";
        "moveTabLeft","Move Tab Backward",MoveTab(-1),"ctrl-shift-pageup";
        "moveTabRight","Move Tab Forward",MoveTab(1),"ctrl-shift-pagedown";
        "moveTabToWindow","Move Tab to New Window",MoveTabToWindow,"";
    ]
    "Pane"=>[
        "splitLeft","Split Pane Left",SplitLeft,"ctrl-shift-left";
        "splitColumns","Split Pane Right",SplitColumns,"ctrl-d";
        "splitUp","Split Pane Up",SplitUp,"ctrl-shift-up";
        "splitRows","Split Pane Down",SplitRows,"ctrl-shift-d";
        "splitBestFit","Split Pane Best Fit",SplitBestFit,"ctrl-enter";
        "focusPaneDirection.0","Focus Pane Left",FocusPane(Direction::Left),"ctrl-alt-left";
        "focusPaneDirection.1","Focus Pane Right",FocusPane(Direction::Right),"ctrl-alt-right";
        "focusPaneDirection.2","Focus Pane Up",FocusPane(Direction::Up),"ctrl-alt-up";
        "focusPaneDirection.3","Focus Pane Down",FocusPane(Direction::Down),"ctrl-alt-down";
        "nextPane","Focus Next Pane",FocusNextPane,"ctrl-]";
        "previousPane","Focus Previous Pane",FocusPreviousPane,"ctrl-[";
        "movePaneDirection.0","Move Pane Left",MovePane(Direction::Left),"ctrl-alt-shift-left";
        "movePaneDirection.1","Move Pane Right",MovePane(Direction::Right),"ctrl-alt-shift-right";
        "movePaneDirection.2","Move Pane Up",MovePane(Direction::Up),"ctrl-alt-shift-up";
        "movePaneDirection.3","Move Pane Down",MovePane(Direction::Down),"ctrl-alt-shift-down";
        "floatPane","Float Pane",ToggleFloating,"ctrl-alt-enter";
        "newFloatingPane","New Floating Pane",NewFloatingPane,"";
        "minimizeFloating","Minimize Floating Window",MinimizeFloating,"ctrl-alt-m";
        "minimizeAllFloating","Minimize Floating Windows",MinimizeAllFloating,"ctrl-alt-shift-enter";
        "zoomPane","Zoom Pane",ZoomPane,"ctrl-shift-enter";
        "closePaneOnly","Close Pane",ClosePaneOnly,"";
        "closeOtherPanes","Close Other Panes",CloseOtherPanes,"";
        "balanceSplits","Balance Splits",BalanceSplits,"";
        "movePaneToNewTab","Move Pane to New Tab",MovePaneToNewTab,"";
        "movePaneToTab","Move Pane to Tab…",MovePaneToTab,"";
        "goToDirectory","Go to Directory…",GoToDirectory,"ctrl-shift-g";
        "insertPath","Insert Path…",InsertPath,"ctrl-alt-i";
        "agentRelay","Relay to Agent…",AgentRelay,"ctrl-alt-r";
        "copyPaneID","Copy Pane ID",CopyPaneID,"";
        "scrollFocusedPageUp","Scroll Page Up",ScrollPage(true),"shift-pageup";
        "scrollFocusedPageDown","Scroll Page Down",ScrollPage(false),"shift-pagedown";
        "jumpToPreviousPrompt","Jump to Previous Prompt",JumpPrompt(true),"ctrl-up";
        "jumpToNextPrompt","Jump to Next Prompt",JumpPrompt(false),"ctrl-down";
        "clearTerminal","Clear Terminal",ClearTerminal,"";
        "resetTerminal","Reset Terminal",ResetTerminal,"";
        "copyFromPane","Copy",CopySelection,"ctrl-shift-c";
        "selectAllInPane","Select All",SelectAll,"ctrl-shift-a";
        "pasteIntoPane","Paste",PasteClipboard,"ctrl-shift-v";
    ]
    "Find"=>[
        "find","Find…",Find,"ctrl-f";
        "findOlder","Find Next",FindStep(1),"ctrl-g";
        "findNewer","Find Previous",FindStep(-1),"";
    ]
    "View"=>[
        "largerFont","Increase Font Size",FontLarger,"ctrl-=";
        "smallerFont","Decrease Font Size",FontSmaller,"ctrl--";
        "resetFont","Reset Font Size",FontReset,"ctrl-0";
        "toggleSidebar","Toggle Sidebar",ToggleSidebar,"ctrl-/";
        "activity","Toggle Activity",ToggleActivity,"ctrl-.";
        "showActivityBySession","Show Activity by Session",ShowActivityBySession,"";
        "showActivityByPriority","Show Activity by Priority",ShowActivityByPriority,"";
        "focusTabFilter","Focus Tab Filter",FocusTabFilter,"";
        "toggleTabStyle","Toggle Tab Style",ToggleTabStyle,"";
        "changeTheme","Change Theme…",ChangeTheme,"";
        "importThemeFile","Import Theme File…",ImportThemeFile,"";
        "copyConfigurationPath","Copy Config File Path",CopyConfigurationPath,"";
        "reloadConfiguration","Reload Config",ReloadConfiguration,"";
    ]
}

pub mod file;
mod catalog;
pub(crate) use catalog::{shell_editing_key, SettingsRow};
type KeyMap = BTreeMap<String, Vec<String>>;
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(untagged)]
enum EditRecord {
    Snapshot(Vec<String>),
    Delta {
        added: Vec<String>,
        removed: Vec<String>,
    },
}
type Saved = BTreeMap<String, EditRecord>;
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(from = "Saved", into = "Saved")]
pub struct Bindings {
    edits: Saved,
    pub file: file::Layer,
    effective: KeyMap,
}
fn defaults() -> KeyMap {
    ACTIONS
        .iter()
        .map(|a| {
            (
                a.id.to_owned(),
                (!a.default.is_empty())
                    .then(|| a.default.to_string())
                    .into_iter()
                    .collect(),
            )
        })
        .collect()
}
fn remove_key(map: &mut KeyMap, key: &str) {
    for keys in map.values_mut() {
        keys.retain(|s| s != key);
    }
}
fn diff(before: &[String], after: &[String]) -> EditRecord {
    let minus = |a: &[String], b: &[String]| a.iter().filter(|k| !b.contains(k)).cloned().collect();
    EditRecord::Delta {
        added: minus(after, before),
        removed: minus(before, after),
    }
}
impl From<Saved> for Bindings {
    fn from(mut edits: Saved) -> Self {
        let base = defaults();
        for (id, e) in &mut edits {
            if let EditRecord::Snapshot(keys) = e {
                if let Some(before) = base.get(id) {
                    *e = diff(before, keys);
                }
            }
        }
        let mut b = Self {
            edits,
            ..Default::default()
        };
        b.rebuild();
        b
    }
}
impl From<Bindings> for Saved {
    fn from(b: Bindings) -> Saved {
        b.edits
    }
}
impl Bindings {
    fn base(&self) -> KeyMap {
        let mut m = defaults();
        self.file.apply(&mut m);
        m
    }
    pub fn with_file(&self, file: file::Layer) -> Self {
        let mut next = Self {
            file,
            edits: self.edits.clone(),
            effective: KeyMap::new(),
        };
        next.rebuild();
        next
    }
    fn rebuild(&mut self) {
        let mut map = self.base();
        for (id, e) in &self.edits {
            if let EditRecord::Delta { added, removed } = e {
                if !map.contains_key(id) {
                    continue;
                }
                map.get_mut(id).unwrap().retain(|s| !removed.contains(s));
                for k in added {
                    remove_key(&mut map, k);
                    map.get_mut(id).unwrap().push(k.clone());
                }
            }
        }
        let native = defaults();
        map.retain(|id, k| native.get(id) != Some(k));
        self.effective = map;
    }
    pub fn reset_all(&self) -> Self {
        Self::default().with_file(self.file.clone())
    }
    pub fn changes(&self) -> usize {
        self.edits.len()
    }
    pub fn export_lua(&self) -> String {
        let mut result=String::from("-- Shortcuts recorded in Fugue, written as Lua configuration.\n-- Paste into your init.lua, reload it, then reset the recorded shortcuts here.\n\n");
        for remove in [true, false] {
            for (id, e) in &self.edits {
                if let EditRecord::Delta { added, removed } = e {
                    let (op, keys) = if remove {
                        ("unbind", removed)
                    } else {
                        ("bind", added)
                    };
                    let Some(target) = self.file.export_target(id, remove) else {
                        continue;
                    };
                    for key in keys {
                        if remove {
                            if let Some((spelling, name)) = self.file.original_binding(id, key) {
                                result.push_str(&format!(
                                    "fugue.unbind({}, {})\n",
                                    file::quote(spelling),
                                    file::quote(name)
                                ));
                                continue;
                            }
                        }
                        result.push_str(&format!(
                            "fugue.{op}({}, {})\n",
                            file::quote(&file::lua_key(key)),
                            target
                        ));
                    }
                }
            }
            if remove {
                result.push('\n');
            }
        }
        result
    }
}
pub fn stroke(key: &gpui::Keystroke) -> String {
    let mut k = key.clone();
    #[cfg(target_os = "macos")]
    {
        std::mem::swap(&mut k.modifiers.control, &mut k.modifiers.platform);
    }
    k.key = match k.key.as_str() {
        "+" if k.modifiers.control => {
            k.modifiers.shift = false;
            "=".to_string()
        }
        "?" if k.modifiers.control && !k.modifiers.alt => {
            k.modifiers.shift = true;
            "/".to_string()
        }
        "return" => "enter".into(),
        other => other.to_lowercase(),
    };
    k.unparse()
}

pub fn label(stroke: &str) -> String {
    if stroke.contains(' ') {
        return stroke
            .split_whitespace()
            .map(label)
            .collect::<Vec<_>>()
            .join(" ");
    }
    let mut rest = stroke;
    let mut text = String::new();
    for (prefix, display) in [
        ("ctrl-", "Ctrl+"),
        ("alt-", "Alt+"),
        ("win-", "Win+"),
        ("shift-", "Shift+"),
    ] {
        if let Some(next) = rest.strip_prefix(prefix) {
            text.push_str(display);
            rest = next;
        }
    }
    if matches!(rest, "pageup" | "pagedown") {
        text.push_str(if rest == "pageup" {
            "PageUp"
        } else {
            "PageDown"
        });
        return text;
    }
    let mut chars = rest.chars();
    if let Some(first) = chars.next() {
        text.extend(first.to_uppercase());
        text.push_str(chars.as_str());
    }
    text
}

#[derive(Debug, PartialEq)]
pub struct NextKey {
    pub stroke: String,
    pub title: String,
    pub continues: bool,
}

impl Bindings {
    /// Multi-stroke entries in the shortcuts map are space-separated GPUI strokes.
    /// Only explicit overrides may form a sequence. Global hotkeys are handled by Windows.
    pub fn continuations(&self, prefix: &str) -> Vec<NextKey> {
        let mut choices = Vec::<NextKey>::new();
        for (id, keys) in &self.effective {
            for key in keys {
                let Some(rest) = key.strip_prefix(prefix).and_then(|r| r.strip_prefix(' ')) else {
                    continue;
                };
                let title = if let Some(a) = ACTIONS
                    .iter()
                    .find(|a| a.id == id && a.command != ToggleVisibility)
                {
                    a.title
                } else if let Some(p) = &self.file.0 {
                    let Some(c) = p.configured.iter().find(|c| c.id == *id) else {
                        continue;
                    };
                    &p.doc.actions[c.definition].title
                } else {
                    continue;
                };
                let (next, continues) = rest
                    .split_once(' ')
                    .map_or((rest, false), |(n, _)| (n, true));
                if next.is_empty() || next == "escape" || choices.iter().any(|c| c.stroke == next) {
                    continue;
                }
                choices.push(NextKey {
                    stroke: next.into(),
                    title: title.to_owned(),
                    continues,
                });
            }
        }
        choices
    }

    pub fn keys(&self, action: Action) -> Vec<&str> {
        match self.effective.get(action.id) {
            Some(keys) => keys.iter().map(String::as_str).collect(),
            None if !action.default.is_empty() => vec![action.default],
            _ => vec![],
        }
    }
    pub fn first(&self, action: Action) -> &str {
        match self.effective.get(action.id) {
            Some(keys) => keys.first().map(String::as_str).unwrap_or_default(),
            None => action.default,
        }
    }
    // AppDelegate.SharedKeyMenuItem and Workspace's command-G handling:
    // Shift-G is shared only while the pane's Find bar is open. Explicit
    // bindings and transferred shortcuts always take precedence.
    fn shared_find_previous(&self) -> bool {
        !self.effective.contains_key("findNewer")
            && self
                .lookup("ctrl-shift-g")
                .is_some_and(|a| a.command == GoToDirectory && !self.custom(a))
    }
    pub fn lookup_workspace(&self, key: &str, finding: bool) -> Option<Action> {
        if finding && key == "ctrl-shift-g" && self.shared_find_previous() {
            ACTIONS.iter().find(|a| a.command == FindStep(-1)).copied()
        } else {
            self.lookup(key)
        }
    }
    pub fn display(&self, command: AppCommand, fallback: &str) -> String {
        if command == FindStep(-1) && self.shared_find_previous() {
            return label("ctrl-shift-g");
        }
        ACTIONS
            .iter()
            .find(|a| a.command == command)
            .map(|a| label(self.first(*a)))
            .unwrap_or_else(|| fallback.to_owned())
    }
    pub fn lookup(&self, key: &str) -> Option<Action> {
        if key.is_empty() {
            return None;
        }
        ACTIONS
            .iter()
            .find(|a| {
                self.effective
                    .get(a.id)
                    .map_or(a.default == key, |v| v.iter().any(|k| k == key))
            })
            .copied()
    }
    pub fn custom(&self, action: Action) -> bool {
        self.edits.contains_key(action.id)
    }
    // A file reload can introduce a sequence below an existing recorded
    // key. Only live recorded additions outrank that new file declaration.
    pub(crate) fn recorded(&self, key: &str) -> bool {
        self.edits.iter().any(|(id, delta)| {
            matches!(delta, EditRecord::Delta { added, .. } if added.iter().any(|k| k == key))
                && self.effective.get(id).is_some_and(|keys| keys.iter().any(|k| k == key))
        })
    }
    fn store(&mut self, id: &str, keys: Vec<String>, base: &KeyMap) {
        let Some(before) = base.get(id) else {
            return;
        };
        if before == &keys {
            self.edits.remove(id);
        } else {
            self.edits.insert(id.into(), diff(before, &keys));
        }
    }
    /// Construct the whole new map first so cancel, failed registration, or a
    /// conflicting edit from another window never leaves a half-rebound key.
    pub fn edited(&self, action: Action, change: Edit) -> Self {
        self.edit_recording(action.into(), change)
    }
    pub fn edit_recording(&self, action: Recording, change: Edit) -> Self {
        let id = action.id(self);
        let mut next = self.clone();
        if !action.can_record(self) {
            return next;
        }
        let base = self.base();
        let mut keys = action
            .keys(self)
            .into_iter()
            .map(str::to_owned)
            .collect::<Vec<_>>();
        // Taking a prefix also displaces longer sequences. Limit the
        // transfer to the new stroke, leaving unrelated siblings alone.
        let incoming = match &change {
            Edit::Bind(_, key) => Some(key.clone()),
            _ => None,
        };
        match change {
            Edit::Reset => keys = base.get(id).cloned().unwrap_or_default(),
            Edit::Remove(i) => {
                if i < keys.len() {
                    keys.remove(i);
                }
            }
            Edit::Bind(index, key) => {
                if let Some(i) = index {
                    if i >= keys.len() {
                        return next;
                    }
                    keys.remove(i);
                }
                keys.retain(|k| *k != key);
                keys.insert(index.unwrap_or(keys.len()).min(keys.len()), key);
            }
        }
        for (other, original) in &base {
            if other == id {
                continue;
            }
            let old = self.effective.get(other).unwrap_or(original);
            let displaced = |k: &String| match &incoming {
                Some(key) => overlaps(key, k),
                None => keys.contains(k),
            };
            if old.iter().any(displaced) {
                next.store(
                    other,
                    old.iter().filter(|k| !displaced(k)).cloned().collect(),
                    &base,
                );
            }
        }
        next.store(id, keys, &base);
        next.rebuild();
        next
    }
    // Keep existing recorded and file overrides accessible in Settings,
    // including a transferred key that left a native command unbound.
    fn has_override(&self, action: Action) -> bool {
        self.custom(action) || self.effective.contains_key(action.id)
    }

    pub fn matches(&self, filter: &str, lang: Language, palette: bool) -> Vec<Action> {
        let q = crate::language::search_key(filter.trim());
        let search = file::Search::new(filter);
        if !palette && !search.scope(None) {
            return Vec::new();
        }
        let mut list = ACTIONS
            .iter()
            .copied()
            .filter(|a| {
                if !a.listed() && (palette || !self.has_override(*a)) {
                    return false;
                }
                if palette && matches!(a.command, ChooseTab(_)) {
                    return false;
                }
                if q.is_empty() {
                    return true;
                }
                let localized = lang.text(a.title);
                if palette {
                    // The palette matches action titles, while Settings also
                    // accepts section names and the rendered shortcut.
                    return crate::language::search_key(a.title).contains(&q)
                        || crate::language::search_key(localized).contains(&q);
                }
                if let Some(group) = a.group() {
                    let title = format!("{} {} {} {}",group, lang.text(group),a.title,localized);
                    if search.text(&title) {
                        return true;
                    }
                }
                if let Some(index) = Recording::BuiltIn(*a).tab_index() {
                    if search.text(&format!("Go to Tab {} index: {index} {}", lang.text("Go to Tab"), lang.text("Tab"))) {
                        return true;
                    }
                }
                let text = format!(
                    "{} {} {} {}",
                    a.title,
                    localized,
                    lang.text(a.section),
                    file::reference(a.id)
                );
                search.text(&text) || self.keys(*a).into_iter().any(|k| search.keys(k))
            })
            .collect::<Vec<_>>();
        if palette {
            if let Some(i) = list.iter().position(|a| a.section == "Global") {
                let mut global = list.remove(i);
                global.section = "App";
                let pos = list
                    .iter()
                    .take_while(|a| {
                        a.section == "Window"
                            || matches!(
                                a.command,
                                OpenCommandPalette
                                    | OpenSettings
                                    | OpenDiagnostics
                                    | OpenOnboarding
                                    | GrantPermissions
                            )
                    })
                    .count();
                list.insert(pos, global);
            }
        }
        list
    }
}

/// The index belongs to one parsed file. A stale row can never edit a
/// different declaration after a configuration reload.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Recording {
    BuiltIn(Action),
    Configured(uuid::Uuid, usize),
}
impl From<Action> for Recording {
    fn from(action: Action) -> Self {
        Self::BuiltIn(action)
    }
}
// Match whole strokes. Ctrl+K conflicts with Ctrl+K F, but Ctrl+K F
// and Ctrl+K G are independent, as are Ctrl+F1 and Ctrl+F10.
fn overlaps(a: &str, b: &str) -> bool {
    !a.is_empty() && !b.is_empty() && (a == b
        || a.strip_prefix(b).is_some_and(|rest| rest.starts_with(' '))
        || b.strip_prefix(a).is_some_and(|rest| rest.starts_with(' ')))
}

#[derive(Clone, Debug)]
pub struct Conflict {
    pub sequence: String,
    pub owner: Recording,
    pub origin: &'static str,
}

impl Recording {
    pub fn configured(self, b: &Bindings) -> Option<&file::Configured> {
        let Self::Configured(id, index) = self else {
            return None;
        };
        b.file
            .0
            .as_ref()
            .filter(|p| p.id == id)?
            .configured
            .get(index)
    }
    pub fn tab_index(self) -> Option<i32> {
        match self {
            Self::BuiltIn(Action { command: ChooseTab(i), .. }) => Some(if i == -1 { -1 } else { i + 1 }),
            _ => None,
        }
    }
    pub fn can_record(self, b: &Bindings) -> bool {
        match self {
            Self::BuiltIn(_) => self.tab_index().is_none(),
            _ => self.configured(b).is_some_and(|item| {
                !item.rule.args.is_null()
                    || b.file
                        .0
                        .as_ref()
                        .is_some_and(|p| p.doc.actions[item.definition].args.is_none())
            }),
        }
    }
    pub fn id(self, b: &Bindings) -> &str {
        match self {
            Self::BuiltIn(a) => a.id,
            Self::Configured(id, i) => b
                .file
                .0
                .as_ref()
                .filter(|p| p.id == id)
                .and_then(|p| p.configured.get(i))
                .map_or("", |c| c.id.as_str()),
        }
    }
    pub fn title(self, b: &Bindings, lang: Language) -> String {
        match self {
            Self::BuiltIn(a) => match a.command {
                ChooseTab(i) if i >= 0 => format!("{} {}", lang.text("Go to Tab"), i + 1),
                _ => lang.text(a.title).to_owned(),
            },
            Self::Configured(id, i) => b
                .file
                .0
                .as_ref()
                .filter(|p| p.id == id)
                .and_then(|p| p.configured.get(i).map(|c| c.title(&p.doc)))
                .unwrap_or_default(),
        }
    }
    pub fn section(self) -> &'static str {
        match self {
            Self::BuiltIn(a) => a.section,
            Self::Configured(..) => "Configuration",
        }
    }
    pub fn keys(self, b: &Bindings) -> Vec<&str> {
        match self {
            Self::BuiltIn(a) => b.keys(a),
            _ => b
                .configured_keys(self.id(b))
                .iter()
                .map(String::as_str)
                .collect(),
        }
    }
    pub fn custom(self, b: &Bindings) -> bool {
        b.edits.contains_key(self.id(b))
    }
    // ShortcutOverride.bindings counts additions only. Built-in keys,
    // file bindings and the list of removed sequences do not use slots.
    pub fn recorded_count(self, b: &Bindings) -> usize {
        match b.edits.get(self.id(b)) {
            Some(EditRecord::Delta { added, .. }) => added.len(),
            Some(EditRecord::Snapshot(keys)) => keys.len(),
            None => 0,
        }
    }
    pub fn conflicts(self, b: &Bindings, edit: &Edit) -> Vec<Conflict> {
        let candidates = match edit {
            Edit::Bind(_, k) => vec![k.clone()],
            Edit::Reset => b.base().remove(self.id(b)).unwrap_or_default(),
            _ => return Vec::new(),
        };
        let configured = b.file.0.iter().flat_map(|p| {
            (0..p.configured.len()).map(move |i| Recording::Configured(p.id, i))
        });
        let mut sources = Vec::new();
        for owner in ACTIONS.iter().copied().map(Recording::from).chain(configured) {
            if owner == self {
                continue;
            }
            let id = owner.id(b);
            for sequence in owner.keys(b) {
                if !candidates.iter().any(|key| match edit {
                    Edit::Bind(..) => overlaps(key, sequence),
                    _ => key == sequence,
                }) {
                    continue;
                }
                let origin = if matches!(b.edits.get(id), Some(EditRecord::Delta { added, .. })
                    if added.iter().any(|k| k == sequence))
                {
                    "Recorded here"
                } else if b.file.original_binding(id, sequence).is_some() {
                    "Configuration file"
                } else {
                    "Default"
                };
                sources.push(Conflict { sequence: sequence.to_owned(), owner, origin });
            }
        }
        sources
    }

}
impl Bindings {
    pub fn configured_keys(&self, id: &str) -> &[String] {
        self.effective
            .get(id)
            .map(Vec::as_slice)
            .unwrap_or_default()
    }
    pub fn configured_for_key(&self, key: &str) -> Option<Recording> {
        let p = self.file.0.as_ref()?;
        p.configured
            .iter()
            .position(|c| self.configured_keys(&c.id).iter().any(|k| k == key))
            .map(|i| Recording::Configured(p.id, i))
    }
    pub fn settings_actions(&self, filter: &str, lang: Language) -> Vec<Recording> {
        let mut rows = self
            .matches(filter, lang, false)
            .into_iter()
            .map(Recording::from)
            .collect::<Vec<_>>();
        if let Some(p) = &self.file.0 {
            let q = file::Search::new(filter);
            rows.extend(
                p.configured
                    .iter()
                    .enumerate()
                    .filter(|(_, item)| item.searchable(&p.doc, &q, self.configured_keys(&item.id)))
                    .map(|(i, _)| Recording::Configured(p.id, i)),
            );
        }
        rows
    }
}

#[derive(Clone, Debug)]
pub enum Edit {
    Bind(Option<usize>, String),
    Remove(usize),
    Reset,
}

#[test]
fn multi_stroke_prefixes_are_exact_and_deduplicated() {
    let b:Bindings=serde_json::from_str(r#"{"largerFont":["ctrl-j f u"],"smallerFont":["ctrl-j f d"],"newTab":["ctrl-j t"],"toggleVisibility":["ctrl-j h"],"unknown":["ctrl-j b"]}"#).unwrap();
    assert!(b.continuations("ctrl").is_empty());
    let keys = b.continuations("ctrl-j");
    assert_eq!(keys.len(), 2);
    assert!(keys.iter().any(|c| c.stroke == "f" && c.continues));
    assert_eq!(b.continuations("ctrl-j f").len(), 2);
    assert_eq!(b.lookup("ctrl-j f u").unwrap().command, FontLarger);
    assert_eq!(label("ctrl-j f u"), "Ctrl+J F U");
    assert_eq!(b.lookup("ctrl-t"), None);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn numbered_tabs_are_argument_rows_only_in_settings() {
        let b = Bindings::default();
        for (lang, query) in [(Language::English, "Go to Tab"), (Language::SimplifiedChinese, "前往标签页")] {
            let rows = b.settings_actions(query, lang);
            assert_eq!(rows.iter().filter_map(|r| r.tab_index()).collect::<Vec<_>>(), [1,2,3,4,5,6,7,8,-1]);
            assert!(rows.iter().all(|r| !r.can_record(&b)));
            assert!(b.matches("", lang, true).iter().all(|a| !matches!(a.command, ChooseTab(_))));
        }
    }

    fn action(cmd: AppCommand) -> Action {
        *ACTIONS.iter().find(|a| a.command == cmd).unwrap()
    }
    #[test]
    fn shift_g_follows_the_focused_pane_and_explicit_overrides() {
        let b = Bindings::default();
        let key = "ctrl-shift-g";
        assert_eq!(b.lookup_workspace(key, false), Some(action(GoToDirectory)));
        assert_eq!(b.lookup_workspace(key, true), Some(action(FindStep(-1))));
        assert_eq!(b.display(FindStep(-1), ""), "Ctrl+Shift+G");
        let custom = b.edited(action(FindStep(-1)), Edit::Bind(None, "alt-g".into()));
        assert_eq!(
            custom.lookup_workspace(key, true),
            Some(action(GoToDirectory))
        );
        assert_eq!(
            custom.lookup_workspace("alt-g", true),
            Some(action(FindStep(-1)))
        );
        let transfer = b.edited(action(NewTab), Edit::Bind(None, key.into()));
        assert_eq!(transfer.lookup_workspace(key, true), Some(action(NewTab)));
    }
    #[test]
    fn refresh_sessions_keeps_reverse_search_available_to_the_shell() {
        let bindings = Bindings::default();
        assert_eq!(bindings.lookup("ctrl-shift-r"), Some(action(RefreshSessions)));
        assert_eq!(bindings.display(RefreshSessions, ""), "Ctrl+Shift+R");
        assert!(bindings.lookup("ctrl-r").is_none());
    }

    #[test]
    fn defaults_are_unambiguous_and_round_trip_gpui_keys() {
        let defaults = Bindings::default();
        for a in ACTIONS {
            assert_eq!(
                ACTIONS
                    .iter()
                    .filter(|b| b.id == a.id || b.command == a.command)
                    .count(),
                1
            );
            if a.default.is_empty() {
                continue;
            }
            let key = gpui::Keystroke::parse(a.default).unwrap();
            #[cfg(not(target_os = "macos"))]
            assert_eq!(stroke(&key), a.default);
            assert_eq!(defaults.lookup(a.default), Some(*a));
        }
    }
    #[test]
    fn change_add_transfer_and_reset_preserve_unrelated_bindings() {
        let original = Bindings::default();
        let tab = action(NewTab);
        let window = action(NewWindow);
        let updated = original.edited(window, Edit::Bind(None, "alt-n".into()));
        let change = Edit::Bind(Some(0), "ctrl-n".into());
        let sources = Recording::from(tab).conflicts(&updated, &change);
        assert_eq!(sources.len(), 1);
        assert_eq!(sources[0].owner, window.into());
        assert_eq!(sources[0].origin, "Default");
        assert_eq!(updated.lookup("ctrl-n"), Some(window));
        let taken = updated.edited(tab, change);
        assert_eq!(taken.lookup("ctrl-n"), Some(tab));
        assert_eq!(taken.lookup("ctrl-t"), None);
        assert_eq!(taken.keys(window), ["alt-n"]);
        let restored = taken.edited(window, Edit::Reset);
        assert_eq!(restored.lookup("ctrl-n"), Some(window));
        assert_eq!(restored.keys(tab), Vec::<&str>::new());
        let disk = serde_json::to_string(&restored).unwrap();
        assert_eq!(
            serde_json::from_str::<Bindings>(&disk)
                .unwrap()
                .edited(tab, Edit::Reset),
            original
        );
    }
    #[test]
    fn recorded_prefix_matches_only_whole_strokes_and_preserves_siblings() {
        assert!(overlaps("ctrl-j f", "ctrl-j"));
        assert!(!overlaps("ctrl-f1", "ctrl-f10"));
        assert!(!overlaps("ctrl-j f", "ctrl-j g"));
        let b: Bindings = serde_json::from_str(
            r#"{"largerFont":["ctrl-j f u"],"smallerFont":["ctrl-j f d"],"newTab":["ctrl-j t"]}"#
        ).unwrap();
        let destination = Recording::from(action(NewWindow));
        let change = Edit::Bind(None, "ctrl-j f".into());
        let conflicts = destination.conflicts(&b, &change);
        assert_eq!(conflicts.len(), 2);
        assert!(conflicts.iter().all(|c| c.origin == "Recorded here"));
        let moved = b.edit_recording(destination, change);
        assert!(moved.continuations("ctrl-j f").is_empty());
        assert_eq!(moved.lookup("ctrl-j t"), Some(action(NewTab)));
        assert_eq!(moved.lookup("ctrl-j f"), Some(action(NewWindow)));
        assert_eq!(b.continuations("ctrl-j f").len(), 2);
    }
    #[test]
    fn palette_filters_titles_and_settings_also_match_chords() {
        let b = Bindings::default();
        assert_eq!(b.matches("", Language::English, true)[0].command, NewWindow);
        assert!(b.matches("Ctrl+K", Language::English, true).is_empty());
        assert!(b
            .matches("pane split right", Language::English, true)
            .is_empty());
        assert_eq!(
            b.matches("", Language::English, false)[0].command,
            ToggleVisibility
        );
        assert_eq!(
            b.matches("ctrl+K", Language::English, false)[0].command,
            OpenSessionSwitcher
        );
        assert_eq!(
            b.matches("split pane right", Language::English, true)[0].command,
            SplitColumns
        );
    }
}
