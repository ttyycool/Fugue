//! File keymaps share Fugue's AppKit Lua runtime and binding names.
use super::*;
use serde_json::{json, Value};
use std::{
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};
#[path = "lua.rs"]
mod lua;

pub fn path() -> PathBuf {
    #[cfg(debug_assertions)]
    if let Some(dir) = std::env::var_os("FUGUE_GPUI_DEV_DIR") {
        return PathBuf::from(dir).join("fugue").join("init.lua");
    }
    let env = |name: &str| {
        std::env::var_os(name)
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
    };
    let home = dirs::home_dir().unwrap_or_default();
    if let Some(custom) = env("FUGUE_CONFIG") {
        let file = custom
            .strip_prefix("~")
            .map_or_else(|_| custom.clone(), |rest| home.join(rest));
        return std::path::absolute(&file).unwrap_or(file);
    }
    env("XDG_CONFIG_HOME")
        .unwrap_or_else(|| home.join(".config"))
        .join("fugue")
        .join("init.lua")
}

fn canonical(key: &str) -> Result<String, String> {
    if key.is_empty() || key.len() > 2048 {
        return Err("Expected a key of at most 2048 bytes".into());
    }
    let mut out = String::new();
    let mut strokes = key;
    if let Some((mode, rest)) = key
        .split_once('/')
        .filter(|(s, _)| !s.is_empty() && !s.contains('+'))
    {
        if mode == "root"
            || !mode
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'-')
        {
            return Err(format!("Invalid mode {mode}"));
        }
        out.push_str(mode);
        out.push('/');
        strokes = rest;
    }
    for (i, k) in strokes.split('>').enumerate() {
        if i == 32 {
            return Err("A sequence can contain at most 32 keys".into());
        }
        if i != 0 {
            out.push('>');
        }
        let (mods, name) = if k == "+" || k.ends_with("++") {
            (&k[..k.len().saturating_sub(2)], "+")
        } else {
            k.rsplit_once('+').unwrap_or(("", k))
        };
        let mut flags = [false; 4];
        if !mods.is_empty() {
            for m in mods.split('+') {
                flags[match m.to_ascii_lowercase().as_str() {
                    "ctrl" | "control" => 0,
                    "alt" | "option" | "opt" => 1,
                    "shift" => 2,
                    "cmd" | "command" | "super" | "win" | "meta" => 3,
                    _ => return Err(format!("unknown modifier \"{m}\"")),
                }] = true;
            }
        }
        for (on, m) in flags.into_iter().zip(["ctrl+", "alt+", "shift+", "cmd+"]) {
            if on {
                out.push_str(m)
            }
        }
        let lower = name.to_lowercase();
        let name = if lower == "esc" { "escape" } else { &lower };
        if let Some(physical) = PHYSICAL.iter().find(|s| s.eq_ignore_ascii_case(name)) {
            out.push_str(physical);
        } else if name.chars().count() == 1
            || matches!(
                name,
                "enter"
                    | "escape"
                    | "tab"
                    | "space"
                    | "backspace"
                    | "delete"
                    | "left"
                    | "right"
                    | "up"
                    | "down"
                    | "home"
                    | "end"
                    | "pageup"
                    | "pagedown"
            )
            || name
                .strip_prefix('f')
                .and_then(|s| s.parse::<u8>().ok())
                .is_some_and(|n| (1..=25).contains(&n))
        {
            out.push_str(name);
        } else {
            return Err(format!("unknown key \"{name}\""));
        }
    }
    Ok(out)
}
fn translated(path: &str) -> String {
    path.split('>')
        .map(|key| {
            let mut k = key;
            let mut flags = [false; 4];
            while let Some((prefix, rest)) = k.split_once('+') {
                let idx = match prefix {
                    "ctrl" => 0,
                    "alt" => 1,
                    "shift" => 2,
                    "cmd" => 3,
                    _ => break,
                };
                flags[idx] = true;
                k = rest;
            }
            let mut out = String::new();
            if flags[0] || flags[3] {
                out.push_str("ctrl-");
            }
            if flags[1] {
                out.push_str("alt-");
            }
            if flags[3] && flags[0] {
                out.push_str("win-");
            }
            let question = k == "?" && (flags[0] || flags[3]) && !flags[1];
            if (flags[2] && k != "+") || question {
                out.push_str("shift-");
            }
            let raw = k
                .strip_prefix('[')
                .and_then(|s| s.strip_suffix(']'))
                .unwrap_or(k);
            let raw = raw
                .strip_prefix("Key")
                .or_else(|| raw.strip_prefix("Digit"))
                .or_else(|| raw.strip_prefix("Arrow"))
                .unwrap_or(raw);
            out.push_str(match raw {
                "+" if flags[0] || flags[3] => "=",
                "?" if question => "/",
                "Semicolon" => ";",
                "Comma" => ",",
                "Period" => ".",
                "Slash" => "/",
                "Quote" => "'",
                "Backslash" => "\\",
                "BracketLeft" => "[",
                "BracketRight" => "]",
                "Minus" => "-",
                "Equal" => "=",
                "Backquote" => "\u{60}",
                _ => return out + &raw.to_lowercase(),
            });
            out
        })
        .collect::<Vec<_>>()
        .join(" ")
}
pub(crate) fn lua_key(path: &str) -> String {
    path.split_whitespace()
        .map(|mut k| {
            let mut out = String::new();
            for (src, to) in [
                ("ctrl-", "ctrl+"),
                ("alt-", "alt+"),
                ("win-", "cmd+"),
                ("shift-", "shift+"),
            ] {
                if let Some(rest) = k.strip_prefix(src) {
                    out.push_str(to);
                    k = rest;
                }
            }
            out + k
        })
        .collect::<Vec<_>>()
        .join(">")
}
// client.tab.goto uses one-based positions. Its ninth position is
// different from the default Ctrl+9 action, whose index is always -1.
fn tab_tag(name: &str, args: &Value) -> Option<i32> {
    if name == "client.tab.goto" {
        let fields = args.as_object()?;
        if fields.len() != 1 {
            return None;
        }
        let value = fields.get("index")?.as_f64()?;
        return match value {
            -1.0 => Some(-1),
            n if n.fract() == 0. && (1.0..=f64::from(i32::MAX)).contains(&n) => Some(n as i32 - 1),
            _ => None,
        };
    }
    if !args.is_null() && !args.as_object().is_some_and(|f| f.is_empty()) {
        return None;
    }
    let tag = name
        .strip_prefix("fugue.")
        .unwrap_or(name)
        .strip_prefix("chooseTab.")?
        .parse::<i32>()
        .ok()?;
    (-1..i32::MAX).contains(&tag).then_some(tag)
}

fn action(name: &str, args: &Value) -> Option<Action> {
    if name == "client.tab.goto" {
        let tag = tab_tag(name, args)?;
        return ACTIONS
            .iter()
            .find(|a| a.command == ChooseTab(tag))
            .copied();
    }
    let direction = args.get("direction").and_then(Value::as_str);
    let reference = match (name, direction) {
        ("pane.split" | "pane.focus" | "pane.move", Some(d)) => format!("{name}.{d}"),
        ("client.tab.move", Some(d)) => format!("{name}.{d}"),
        _ if args.is_null() || args.as_object().is_some_and(|o| o.is_empty()) => name.to_owned(),
        _ => return None,
    };
    let id = reference
        .strip_prefix("fugue.")
        .or_else(|| ACTIONS.iter().find(|a| a.id == reference).map(|a| a.id))
        .or_else(|| NAMES.iter().find(|(n, _)| *n == reference).map(|x| x.1))?;
    ACTIONS.iter().find(|a| a.id == id).copied()
}
pub(super) fn reference(id: &str) -> String {
    if id.starts_with("chooseTab.") {
        return "client.tab.goto".into();
    }
    NAMES
        .iter()
        .find(|(_, native)| *native == id)
        .map(|(name, _)| name.to_string())
        .unwrap_or_else(|| format!("fugue.{id}"))
}

#[derive(Debug, Clone, Deserialize)]
pub struct Rule {
    #[serde(skip)]
    pub spelling: String,
    pub key: String,
    pub mode: Option<String>,
    pub action: Option<String>,
    pub callback: Option<i32>,
    #[serde(default)]
    pub args: Value,
    pub source: String,
}
#[derive(Debug, Deserialize)]
pub struct Definition {
    pub category: String,
    pub name: String,
    pub title: String,
    pub description: Option<String>,
    pub keywords: Option<String>,
    pub callback: i32,
    pub repeats: bool,
    pub args: Option<Value>,
}
#[derive(Debug, Deserialize)]
pub struct Mode {
    pub name: String,
    pub exclusive: bool,
}
#[derive(Debug, Deserialize)]
pub struct Document {
    format: String,
    pub bindings: Vec<Rule>,
    pub removals: Vec<Rule>,
    pub modes: Vec<Mode>,
    pub actions: Vec<Definition>,
    diagnostics: Vec<Value>,
}
/// IDs follow ShortcutFileReference.identity. A title can be renamed and
/// declarations reordered without moving a recording to another action.
fn identity(name: &str, args: &Value) -> String {
    use sha2::{Digest, Sha256};
    let mut reference = json!({"name":name});
    if !args.is_null() && !args.as_object().is_some_and(|o| o.is_empty()) {
        reference["args"] = args.clone();
    }
    reference.sort_all_objects();
    let serialized = reference.to_string().replace('/', "\\/");
    let digest = format!("{:x}", Sha256::digest(serialized.as_bytes()));
    format!("configured.{}", &digest[..40])
}
#[derive(Debug)]
pub struct Configured {
    pub id: String,
    pub definition: usize,
    pub rule: Rule,
}
impl Configured {
    fn collect(doc: &Document) -> Vec<Self> {
        let mut records = Vec::new();
        let mut seen = std::collections::HashSet::new();
        for (definition, def) in doc.actions.iter().enumerate() {
            if def.name.len() > 512 {
                continue;
            }
            {
                let id = identity(&def.name, &Value::Null);
                seen.insert(id.clone());
                records.push(Self {
                    id,
                    definition,
                    rule: Rule {
                        spelling: String::new(),
                        key: String::new(),
                        mode: None,
                        action: Some(def.name.clone()),
                        callback: None,
                        args: Value::Null,
                        source: String::new(),
                    },
                });
            }
            for r in doc
                .bindings
                .iter()
                .filter(|r| r.mode.is_none() && r.action.as_ref() == Some(&def.name))
            {
                if r.args.is_null() || r.args.as_object().is_some_and(|o| o.is_empty()) {
                    continue;
                }
                let id = identity(&def.name, &r.args);
                if seen.insert(id.clone()) {
                    records.push(Self {
                        id,
                        definition,
                        rule: r.clone(),
                    });
                }
            }
        }
        records
    }
    pub fn title(&self, doc: &Document) -> String {
        let base = &doc.actions[self.definition].title;
        if self.rule.args.is_null() {
            return base.clone();
        }
        let mut args = self.rule.args.clone();
        args.sort_all_objects();
        format!("{base} ({args})")
    }
    // The shared prelude expands Lua shorthand into this object schema.
    // As on macOS, a warning never prevents a configured invocation.
    pub fn argument_warning(&self, doc: &Document) -> Option<String> {
        let def = &doc.actions[self.definition];
        let schema = def.args.as_ref()?;
        let properties = schema.get("properties")?.as_object()?;
        let fields = self.rule.args.as_object()?;
        let message = |detail: String| format!("arguments for \"{}\": {detail}", def.name);
        for required in schema["required"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
        {
            if !fields.contains_key(required) {
                return Some(message(format!("missing required property \"{required}\"")));
            }
        }
        for (name, value) in fields {
            let Some(property) = properties.get(name) else {
                if schema["additionalProperties"] == false {
                    return Some(message(format!("unexpected property \"{name}\"")));
                }
                continue;
            };
            if let Some(kind) = property["type"].as_str() {
                let valid = match kind {
                    "integer" => value.as_f64().is_some_and(|x| x.fract() == 0.),
                    "number" => value.is_number(),
                    "string" => value.is_string(),
                    "boolean" => value.is_boolean(),
                    "object" => value.is_object(),
                    "array" => value.is_array(),
                    "null" => value.is_null(),
                    _ => true,
                };
                if !valid {
                    return Some(message(format!("expected {kind} for \"{name}\"")));
                }
            }
            if property["enum"]
                .as_array()
                .is_some_and(|options| !options.contains(value))
            {
                return Some(message(format!("invalid choice for \"{name}\"")));
            }
        }
        None
    }
    pub fn matches(&self, r: &Rule) -> bool {
        let empty = |v: &Value| v.is_null() || v.as_object().is_some_and(|o| o.is_empty());
        self.rule.action == r.action
            && (self.rule.args == r.args || empty(&r.args) && empty(&self.rule.args))
    }
    pub(crate) fn searchable(&self, doc: &Document, query: &Search, keys: &[String]) -> bool {
        let def = &doc.actions[self.definition];
        query.scope(None)
            && (query.text(&format!(
                "{} {} {} {} {}",
                def.name,
                def.title,
                def.category,
                def.description.as_deref().unwrap_or_default(),
                def.keywords.as_deref().unwrap_or_default()
            )) || keys.iter().any(|k| query.keys(k)))
    }
}
#[derive(Debug)]
pub struct Program {
    pub configured: Vec<Configured>,
    configured_names: std::collections::HashSet<String>,
    configured_roots: std::collections::HashMap<String, usize>,
    pub id: uuid::Uuid,
    pub doc: Document,
    vm: Arc<Mutex<lua::Vm>>,
}
impl Program {
    pub fn configured_root(&self, r: &Rule) -> Option<&Configured> {
        let item = &self.configured[*self.configured_roots.get(&r.key)?];
        item.matches(r).then_some(item)
    }
    // Both native and named root actions use the effective GUI bindings.
    // Never scan every argument variant for each rule on a PTY keystroke.
    pub fn managed(&self, r: &Rule) -> bool {
        r.action
            .as_ref()
            .is_some_and(|name| self.configured_names.contains(name))
            || r.native().is_some()
    }
}
#[derive(Clone, Debug, Default)]
pub struct Layer(pub Option<Arc<Program>>);
impl PartialEq for Layer {
    fn eq(&self, other: &Self) -> bool {
        match (&self.0, &other.0) {
            (Some(a), Some(b)) => Arc::ptr_eq(a, b),
            (None, None) => true,
            _ => false,
        }
    }
}
impl Eq for Layer {}
impl Layer {
    pub fn load(path: &Path) -> Result<Self, String> {
        match path.try_exists() {
            Ok(false) => return Ok(Self::default()),
            Err(e) => return Err(e.to_string()),
            _ => {}
        }
        let (vm, result) = lua::Vm::load(path)?;
        Self::from_document(Arc::new(Mutex::new(vm)), result)
    }
    fn from_document(vm: Arc<Mutex<lua::Vm>>, result: Value) -> Result<Self, String> {
        let mut doc: Document = serde_json::from_value(result).map_err(|e| e.to_string())?;
        if doc.format != "fugue-file-keymap-v1"
            || doc.bindings.len() > 4096
            || doc.removals.len() > 4096
            || doc.actions.len() > 1024
            || doc.modes.len() > 128
        {
            return Err("Invalid configuration or too many declarations".into());
        }
        for r in doc.bindings.iter_mut().chain(&mut doc.removals) {
            if !r.key.is_empty() {
                r.spelling = canonical(&r.key)?;
                r.key = translated(&r.spelling);
            }
        }
        // A stale name must never grab printable input or displace a built-in.
        // Resolve names after the whole file has loaded to allow forward references.
        doc.bindings.retain(|rule| {
            let ok = rule.supported(&doc.modes, &doc.actions);
            if !ok {
                let name = rule.action.as_deref().unwrap_or_default();
                doc.diagnostics.push(json!({
                    "severity": "error",
                    "source": rule.source,
                    "message": format!("Unsupported shortcut target {name}")
                }));
            }
            ok
        });
        let configured = Configured::collect(&doc);
        let configured_names: std::collections::HashSet<_> = configured
            .iter()
            .filter_map(|c| c.rule.action.clone())
            .collect();
        // Resolve argument variants once on load, not for every candidate
        // each time a shared prefix is typed. Later declarations win.
        let configured_roots = doc.bindings.iter()
            .filter(|r| r.mode.is_none() && r.action.as_ref().is_some_and(|n| configured_names.contains(n)))
            .filter_map(|r| configured.iter().position(|c| c.matches(r)).map(|i| (r.key.clone(), i)))
            .collect();
        Ok(Self(Some(Arc::new(Program {
            id: uuid::Uuid::new_v4(),
            configured,
            configured_names,
            configured_roots,
            doc,
            vm,
        }))))
    }
    pub fn warning(&self) -> Option<String> {
        let d = self
            .0
            .as_ref()?
            .doc
            .diagnostics
            .iter()
            .find(|v| v["severity"] == "error")?;
        Some(format!(
            "{} {}",
            d["source"].as_str().unwrap_or_default(),
            d["message"].as_str().unwrap_or_default()
        ))
    }
    pub fn bindings(&self) -> impl Iterator<Item = &Rule> {
        self.0.iter().flat_map(|p| p.doc.bindings.iter())
    }
    pub(super) fn apply(&self, map: &mut KeyMap) {
        let Some(program) = &self.0 else { return };
        for r in program.doc.removals.iter().filter(|r| r.mode.is_none()) {
            if r.action.as_deref() == Some("client.tab.goto") {
                for (_, keys) in map
                    .iter_mut()
                    .filter(|(id, _)| id.starts_with("chooseTab."))
                {
                    keys.retain(|k| k != &r.key);
                }
                continue;
            }
            let target = r.action.as_ref().and_then(|s| action(s, &Value::Null));
            if r.action.is_some() && target.is_none() {
                continue;
            }
            for (_, keys) in map
                .iter_mut()
                .filter(|(id, _)| target.is_none_or(|a| a.id == id.as_str()))
            {
                keys.retain(|k| k != &r.key);
            }
        }
        for item in &program.configured {
            map.entry(item.id.clone()).or_default();
        }
        for r in program.doc.bindings.iter().filter(|r| r.mode.is_none()) {
            remove_key(map, &r.key);
            if let Some(a) = r.native() {
                map.entry(a.id.into()).or_default().push(r.key.clone());
            } else if let Some(item) = program.configured_root(r) {
                map.entry(item.id.clone()).or_default().push(r.key.clone());
            }
        }
    }
    // The VM unbinds by the original spelling. Both cmd+y and ctrl+y
    // translate to Ctrl+Y on Windows, but are distinct declarations in Lua.
    pub fn original_binding(&self, id: &str, key: &str) -> Option<(&str, &str)> {
        let p = self.0.as_ref()?;
        let item = p.configured.iter().find(|c| c.id == id);
        let rule = p.doc.bindings.iter().rev().find(|r| {
            r.mode.is_none()
                && r.key == key
                && (r.native().is_some_and(|a| a.id == id) || item.is_some_and(|c| c.matches(r)))
        })?;
        Some((&rule.spelling, rule.action.as_deref()?))
    }
    pub fn export_target(&self, id: &str, remove: bool) -> Option<String> {
        if let Some(tag) = id.strip_prefix("chooseTab.") {
            if remove {
                return Some(quote(&format!("fugue.{id}")));
            }
            let tag = tag.parse::<i32>().ok()?;
            let index = if tag == -1 { -1 } else { tag + 1 };
            return Some(format!("{}, {{index = {index}}}", quote("client.tab.goto")));
        }
        if !id.starts_with("configured.") {
            return Some(quote(&reference(id)));
        }
        let r = &self
            .0
            .as_ref()?
            .configured
            .iter()
            .find(|item| item.id == id)?
            .rule;
        let mut target = quote(r.action.as_deref()?);
        if !remove && !r.args.is_null() {
            target.push_str(", ");
            target.push_str(lua::expression(&r.args).ok()?.to_str().ok()?);
        }
        Some(target)
    }
    pub fn invoke(&self, rule: &Rule, context: &Value) -> Result<Invocation, String> {
        let p = self.0.as_ref().ok_or("No configuration loaded")?;
        let id = rule.callback.or_else(|| {
            p.doc
                .actions
                .iter()
                .find(|d| Some(&d.name) == rule.action.as_ref())
                .map(|d| d.callback)
        });
        let Some(id) = id else {
            return Err(format!(
                "Unknown action {}",
                rule.action.as_deref().unwrap_or_default()
            ));
        };
        let mut path = rule.key.split_whitespace().map(lua_key).collect::<Vec<_>>();
        let last = path.pop().unwrap_or_default();
        let event = json!({"keybinding":last,"prefix":path});
        let reply =
            p.vm.lock()
                .map_err(|_| "Lua configuration unavailable")?
                .call(id, rule.callback.is_none(), context, &rule.args, &event)?;
        if let Some(error) = reply["error"].as_str() {
            return Err(error.into());
        }
        let updated = reply
            .get("updated")
            .filter(|v| !v.is_null())
            .map(|v| Self::from_document(p.vm.clone(), v.clone()))
            .transpose()?;
        let mut queued = Vec::new();
        for entry in reply["queued"].as_array().into_iter().flatten() {
            let name = entry["action"].as_str().ok_or("Missing action name")?;
            let r = Rule {
                spelling: String::new(),
                key: String::new(),
                mode: None,
                action: Some(name.into()),
                args: entry["args"].clone(),
                callback: None,
                source: rule.source.clone(),
            };
            if !r.supported(&p.doc.modes, &[]) {
                return Err(format!("Unsupported queued action {name}"));
            }
            queued.push(r);
        }
        Ok(Invocation {
            queued,
            updated,
            handled: reply["handled"].as_bool().unwrap_or(true),
        })
    }
}
pub struct Invocation {
    pub queued: Vec<Rule>,
    pub updated: Option<Layer>,
    pub handled: bool,
}
impl Rule {
    pub(crate) fn appearance_mode(&self) -> Option<bool> {
        if self.action.as_deref() != Some("client.appearance.switch_mode")
            || self.args.as_object()?.len() != 1
        {
            return None;
        }
        match self.args["mode"].as_str()? {
            "light" => Some(false),
            "dark" => Some(true),
            _ => None,
        }
    }
    pub(crate) fn tab_tag(&self) -> Option<i32> {
        tab_tag(self.action.as_deref()?, &self.args)
    }
    // pane.resize is parameterized. Preserve the amount when a rule is
    // repeated, invoked from a mode, or queued by a Lua callback.
    pub(crate) fn resize_args(&self) -> Option<(Direction, f64)> {
        let fields = self.args.as_object()?;
        if fields
            .keys()
            .any(|key| !matches!(key.as_str(), "direction" | "amount"))
        {
            return None;
        }
        let name = fields.get("direction")?.as_str()?;
        let direction = Direction::ALL.into_iter().find(|d| d.wire() == name)?;
        let amount = match fields.get("amount") {
            None => 5.,
            Some(value) => value.as_f64()?,
        };
        (amount.is_finite() && amount > 0.).then_some((direction, amount))
    }

    fn supported(&self, modes: &[Mode], actions: &[Definition]) -> bool {
        if self.callback.is_some() || self.native().is_some() || self.tab_tag().is_some() {
            return true;
        }
        let fields = self.args.as_object();
        let empty = self.args.is_null() || fields.is_some_and(|f| f.is_empty());
        match self.action.as_deref() {
            Some("client.mode.enter") => fields.is_some_and(|f| {
                f.keys().all(|s| matches!(s.as_str(), "name" | "once"))
                    && f.get("once").is_none_or(Value::is_boolean)
                    && self.args["name"]
                        .as_str()
                        .is_some_and(|n| modes.iter().any(|m| m.name == n))
            }),
            Some("client.mode.exit" | "client.mode.exit_all") => empty,
            Some("client.key.forward") => empty && !self.key.is_empty(),
            Some("client.appearance.switch_mode") => self.appearance_mode().is_some(),
            Some("pane.resize") => self.resize_args().is_some(),
            Some("pane.send_key") => {
                fields.is_some_and(|f| f.len() == 1)
                    && self.args["key"]
                        .as_str()
                        .and_then(crate::terminal::configured_key)
                        .is_some()
            }
            Some(name) => actions.iter().any(|d| d.name == name),
            None => false,
        }
    }
    pub fn title<'a>(&'a self, doc: &'a Document) -> &'a str {
        if let Some(a) = self.native() {
            return a.title;
        }
        match self.action.as_deref() {
            Some("client.mode.enter") => "Enter Mode",
            Some("client.mode.exit") => "Exit Mode",
            Some("client.mode.exit_all") => "Exit All Modes",
            Some("client.key.forward") => "Send Key to Server",
            _ if self.tab_tag().is_some() => "Go to Tab",
            Some("client.appearance.switch_mode") => "Switch Color Scheme",
            Some("pane.resize") => "Resize Pane",
            Some("pane.send_key") => "Send Key",
            Some(n) => doc
                .actions
                .iter()
                .find(|a| a.name == n)
                .map_or(n, |a| a.title.as_str()),
            None => "Lua Function",
        }
    }
    pub fn repeats(&self, doc: &Document) -> bool {
        let Some(name) = self.action.as_deref() else {
            return self.callback.is_some();
        };
        if let Some(a) = doc.actions.iter().find(|a| a.name == name) {
            return a.repeats;
        }
        matches!(
            name,
            "client.key.forward"
                | "client.tab.next"
                | "client.tab.previous"
                | "client.tab.move"
                | "client.tab.move.backward"
                | "client.tab.move.forward"
                | "pane.focus"
                | "pane.focus.left"
                | "pane.focus.right"
                | "pane.focus.up"
                | "pane.focus.down"
                | "pane.focus_next"
                | "pane.focus_previous"
                | "pane.move"
                | "pane.move.left"
                | "pane.move.right"
                | "pane.move.up"
                | "pane.move.down"
                | "pane.resize"
                | "pane.send_key"
                | "client.find.next"
                | "client.find.previous"
                | "client.font.increase"
                | "client.font.decrease"
        )
    }
    pub fn native(&self) -> Option<Action> {
        action(self.action.as_ref()?, &self.args)
    }
}
pub(super) use lua::quote;

/// Search keeps the scope separate from the key path. A sequence must
/// match consecutive strokes of one binding, never two different aliases.
pub(crate) struct Search {
    scope: Option<String>,
    text: String,
    strokes: Vec<String>,
}
impl Search {
    pub fn new(q: &str) -> Self {
        let q = crate::language::search_key(q.trim());
        let (scope, text) = q
            .split_once('/')
            .filter(|(s, _)| {
                !s.is_empty()
                    && s.bytes().all(|b| {
                        b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_'
                    })
            })
            .map_or((None, q.as_str()), |(s, t)| (Some(s.to_owned()), t.trim()));
        let mut expanded = text
            .replace("page up", "pageup")
            .replace("page down", "pagedown");
        for (symbol, name) in [
            ('⌘', "cmd+"),
            ('⌃', "ctrl+"),
            ('⌥', "alt+"),
            ('⇧', "shift+"),
            ('←', "left"),
            ('→', "right"),
            ('↑', "up"),
            ('↓', "down"),
            ('↩', "enter"),
            ('⇥', "tab"),
            ('⎋', "escape"),
            ('⌫', "backspace"),
        ] {
            expanded = expanded.replace(symbol, name);
        }
        let strokes = expanded
            .split(|c: char| c == '>' || c.is_whitespace())
            .filter(|s| !s.is_empty())
            .map(|s| {
                let modifier = |m: &str| match m {
                    "ctrl" | "control" | "cmd" | "command" | "super" | "meta" | "win" => {
                        Some("ctrl-")
                    }
                    "shift" => Some("shift-"),
                    "alt" | "option" | "opt" => Some("alt-"),
                    _ => None,
                };
                if let Some(mods) = s.split('+').map(modifier).collect::<Option<Vec<_>>>() {
                    return Some(mods.concat());
                }
                let key = s.rsplit_once('+').map_or(s, |(_, key)| key);
                let normalized = match key {
                    "return" => format!("{}enter", &s[..s.len() - key.len()]),
                    "plus" => format!("{}+", &s[..s.len() - key.len()]),
                    _ => s.to_owned(),
                };
                canonical(&normalized).ok().map(|value| translated(&value))
            })
            .collect::<Option<Vec<_>>>()
            .unwrap_or_default();
        Self {
            scope,
            text: text.to_owned(),
            strokes,
        }
    }
    pub fn scope(&self, mode: Option<&str>) -> bool {
        self.scope
            .as_deref()
            .is_none_or(|s| s == mode.unwrap_or("root"))
    }
    pub fn whole_mode(&self, name: &str) -> bool {
        self.text.is_empty() || self.scope.is_none() && self.text(name)
    }
    pub fn text(&self, value: &str) -> bool {
        let haystack = crate::language::search_key(value);
        self.text
            .split_whitespace()
            .all(|word| haystack.contains(word))
    }
    pub fn keys(&self, value: &str) -> bool {
        if self.strokes.is_empty() {
            return false;
        }
        let path = value.split_whitespace().collect::<Vec<_>>();
        path.windows(self.strokes.len()).any(|slice| {
            slice.iter().zip(&self.strokes).all(|(key, query)| {
                if matches!(query.as_str(), "-" | "ctrl--" | "alt--" | "shift--")
                    || !query.ends_with('-')
                {
                    return *key == query;
                }
                query
                    .split_terminator('-')
                    .all(|m| key.split('-').any(|part| part == m))
            })
        })
    }
}

// ConfigurationKey.swift and ShortcutFileLayer.swift.
const PHYSICAL: &[&str] = &[
    "[KeyA]",
    "[KeyS]",
    "[KeyD]",
    "[KeyF]",
    "[KeyH]",
    "[KeyG]",
    "[KeyZ]",
    "[KeyX]",
    "[KeyC]",
    "[KeyV]",
    "[KeyB]",
    "[KeyQ]",
    "[KeyW]",
    "[KeyE]",
    "[KeyR]",
    "[KeyY]",
    "[KeyT]",
    "[Digit1]",
    "[Digit2]",
    "[Digit3]",
    "[Digit4]",
    "[Digit6]",
    "[Digit5]",
    "[Equal]",
    "[Digit9]",
    "[Digit7]",
    "[Minus]",
    "[Digit8]",
    "[Digit0]",
    "[BracketRight]",
    "[KeyO]",
    "[KeyU]",
    "[BracketLeft]",
    "[KeyI]",
    "[KeyP]",
    "[Enter]",
    "[KeyL]",
    "[KeyJ]",
    "[Quote]",
    "[KeyK]",
    "[Semicolon]",
    "[Backslash]",
    "[Comma]",
    "[Slash]",
    "[KeyN]",
    "[KeyM]",
    "[Period]",
    "[Tab]",
    "[Space]",
    "[Backquote]",
    "[Backspace]",
    "[Escape]",
    "[NumpadDecimal]",
    "[NumpadMultiply]",
    "[NumpadAdd]",
    "[NumpadDivide]",
    "[NumpadEnter]",
    "[NumpadSubtract]",
    "[NumpadEqual]",
    "[Numpad0]",
    "[Numpad1]",
    "[Numpad2]",
    "[Numpad3]",
    "[Numpad4]",
    "[Numpad5]",
    "[Numpad6]",
    "[Numpad7]",
    "[Numpad8]",
    "[Numpad9]",
    "[NumpadComma]",
    "[F1]",
    "[F2]",
    "[F3]",
    "[F4]",
    "[F5]",
    "[F6]",
    "[F7]",
    "[F8]",
    "[F9]",
    "[F10]",
    "[F11]",
    "[F12]",
    "[F13]",
    "[F14]",
    "[F15]",
    "[F16]",
    "[F17]",
    "[F18]",
    "[F19]",
    "[F20]",
    "[Home]",
    "[PageUp]",
    "[Delete]",
    "[End]",
    "[PageDown]",
    "[ArrowLeft]",
    "[ArrowRight]",
    "[ArrowDown]",
    "[ArrowUp]",
];
const NAMES: &[(&str, &str)] = &[
    ("client.window.new", "newWindow"),
    ("client.window.close", "closeWindow"),
    ("client.window.fullscreen.toggle", "toggleFullScreen"),
    ("client.close", "closePane"),
    ("client.settings", "settings"),
    ("client.palette.toggle", "palette"),
    ("client.notice.dismiss", "dismissNotice"),
    ("client.update.accept", "installUpdate"),
    ("client.update.accept_when_idle", "relaunchUpdateWhenIdle"),
    ("session.new", "newSession"),
    ("session.switch", "changeSession"),
    ("session.next", "nextSession"),
    ("session.previous", "previousSession"),
    ("session.rename", "renameWorkspace"),
    ("session.close", "closeSession"),
    ("session.collapse", "collapseSession"),
    ("session.collapse_others", "collapseOtherSessions"),
    ("client.tab.rename", "renameTab"),
    ("client.theme.picker", "changeTheme"),
    ("client.version.copy", "copyVersionInfo"),
    ("client.debug.copy", "copyDebugInfo"),
    ("client.tab.new", "newTab"),
    ("client.tab.close", "closeTab"),
    ("client.tab.next", "nextTab"),
    ("client.tab.previous", "previousTab"),
    ("client.tab.move.backward", "moveTabLeft"),
    ("client.tab.move.forward", "moveTabRight"),
    ("client.tab.move_to_new_window", "moveTabToWindow"),
    ("pane.split.left", "splitLeft"),
    ("pane.split.right", "splitColumns"),
    ("pane.split.up", "splitUp"),
    ("pane.split.down", "splitRows"),
    ("pane.split.auto", "splitBestFit"),
    ("pane.zoom", "zoomPane"),
    ("pane.float", "floatPane"),
    ("pane.close", "closePaneOnly"),
    ("pane.balance", "balanceSplits"),
    ("pane.focus_next", "nextPane"),
    ("pane.focus_previous", "previousPane"),
    ("pane.go_to_directory", "goToDirectory"),
    ("pane.insert_path", "insertPath"),
    ("client.find.open", "find"),
    ("client.find.next", "findOlder"),
    ("client.find.previous", "findNewer"),
    ("client.font.increase", "largerFont"),
    ("client.font.decrease", "smallerFont"),
    ("client.font.reset", "resetFont"),
    ("client.sidebar.toggle", "toggleSidebar"),
    ("client.sidebar.activity.toggle", "activity"),
    ("client.tab_style.toggle", "toggleTabStyle"),
    ("client.config.copy_path", "copyConfigurationPath"),
    ("client.config.reload", "reloadConfiguration"),
    ("client.key.forward", "forwardKey"),
    ("client.diagnostics", "diagnostics"),
    ("session.refresh", "refreshSessions"),
    ("pane.minimize_floating", "minimizeFloating"),
    ("pane.minimize_all_floating", "minimizeAllFloating"),
    ("client.prompt.previous", "jumpToPreviousPrompt"),
    ("client.prompt.next", "jumpToNextPrompt"),
    ("client.sidebar.filter.focus", "focusTabFilter"),
    (
        "client.sidebar.activity.by_session",
        "showActivityBySession",
    ),
    (
        "client.sidebar.activity.by_priority",
        "showActivityByPriority",
    ),
    ("pane.copy_id", "copyPaneID"),
    ("com.superlogical.terminal.clear", "clearTerminal"),
    ("com.superlogical.terminal.reset", "resetTerminal"),
    ("client.theme.change", "changeTheme"),
    ("client.theme.import", "importThemeFile"),
    ("client.help", "showFugueHelp"),
    ("client.onboarding", "openOnboarding"),
    ("client.permissions", "grantPermissions"),
    ("client.shortcuts.edit", "changeShortcut"),
    ("client.agents.setup", "installAgents"),
    ("client.visibility.toggle", "toggleVisibility"),
    ("session.expand", "expandSession"),
    ("client.scroll.page_up", "scrollFocusedPageUp"),
    ("client.scroll.page_down", "scrollFocusedPageDown"),
    ("client.tab.close_others", "closeOtherTabs"),
    ("pane.close_others", "closeOtherPanes"),
    ("pane.new_floating", "newFloatingPane"),
    ("pane.rename", "renamePane"),
    ("pane.copy", "copyFromPane"),
    ("pane.paste", "pasteIntoPane"),
    ("pane.select_all", "selectAllInPane"),
    ("pane.move_to_new_tab", "movePaneToNewTab"),
    ("pane.move_to_tab", "movePaneToTab"),
    ("pane.go_to", "goToAnything"),
    ("session.select", "changeSession"),
    ("pane.view_activity", "activity"),
    ("pane.focus.left", "focusPaneDirection.0"),
    ("pane.move.left", "movePaneDirection.0"),
    ("pane.focus.right", "focusPaneDirection.1"),
    ("pane.move.right", "movePaneDirection.1"),
    ("pane.focus.up", "focusPaneDirection.2"),
    ("pane.move.up", "movePaneDirection.2"),
    ("pane.focus.down", "focusPaneDirection.3"),
    ("pane.move.down", "movePaneDirection.3"),
];

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn direct_close_and_update_bindings_round_trip_without_changing_ctrl_w() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("init.lua");
        let cases = [
            ("pane.close", "ctrl-f7", ClosePaneOnly),
            ("client.update.accept", "ctrl-f8", InstallUpdate),
            (
                "client.update.accept_when_idle",
                "ctrl-f9",
                RelaunchUpdateWhenIdle,
            ),
        ];
        let mut edited = Bindings::default();
        for (name, key, command) in cases {
            let target = action(name, &Value::Null).unwrap();
            assert_eq!(target.command, command);
            edited = edited.edited(target, Edit::Bind(None, key.into()));
        }
        let lua = edited.export_lua();
        std::fs::write(&path, &lua).unwrap();
        let layer = Layer::load(&path).unwrap();
        assert_eq!(layer.warning(), None);
        let loaded = Bindings::default().with_file(layer);
        for (name, key, command) in cases {
            assert!(lua.contains(name), "{lua}");
            assert_eq!(loaded.lookup(key).unwrap().command, command);
        }
        assert_eq!(loaded.lookup("ctrl-w").unwrap().command, ClosePane);
        assert_eq!(
            action("client.close", &Value::Null).unwrap().command,
            ClosePane
        );
    }

    #[test]
    fn help_uses_the_shared_action_name_and_keeps_sidebar_separate() {
        let defaults = Bindings::default();
        for key in ["ctrl-shift-/", "ctrl-?"] {
            let key = stroke(&gpui::Keystroke::parse(key).unwrap());
            assert_eq!(defaults.lookup(&key).unwrap().command, ShowHelp);
        }
        assert_eq!(defaults.lookup("ctrl-/").unwrap().command, ToggleSidebar);
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("init.lua");
        std::fs::write(&path, r#"fugue.bind("ctrl+f8","client.help")"#).unwrap();
        let b = defaults.with_file(Layer::load(&path).unwrap());
        assert_eq!(b.lookup("ctrl-f8").unwrap().command, ShowHelp);
        assert_eq!(b.lookup("ctrl-shift-/").unwrap().command, ShowHelp);
        std::fs::write(&path, r#"
            fugue.unbind("cmd+?", "client.help")
            fugue.bind("ctrl+f8", "client.help")
        "#).unwrap();
        let b = defaults.with_file(Layer::load(&path).unwrap());
        assert!(b.lookup("ctrl-shift-/").is_none());
        assert_eq!(b.lookup("ctrl-/").unwrap().command, ToggleSidebar);
        assert_eq!(b.display(ShowHelp, ""), "Ctrl+F8");
    }

    #[test]
    fn file_bound_import_replaces_the_catalog_hint_without_losing_the_key() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("init.lua");
        std::fs::write(&path, r#"fugue.bind("ctrl+f8","client.theme.import")"#).unwrap();
        let b = Bindings::default().with_file(Layer::load(&path).unwrap());
        let import = b.lookup("ctrl-f8").unwrap();
        assert_eq!(import.command, ImportThemeFile);
        assert_eq!(b.settings_actions("ctrl+f8", Language::English), [import.into()]);
        assert!(matches!(b.settings_rows("Import Theme File", Language::English).as_slice(),
            [SettingsRow::Binding(_)]));
        assert!(!b.matches("", Language::English, true).contains(&import));
    }

    #[test]
    fn appearance_requires_a_single_explicit_color_scheme() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("init.lua");
        std::fs::write(
            &path,
            r#"
            fugue.bind("ctrl+f8","client.appearance.switch_mode",{mode="light"})
            fugue.bind("ctrl+f9","client.appearance.switch_mode",{mode="dark"})
        "#,
        )
        .unwrap();
        let layer = Layer::load(&path).unwrap();
        assert_eq!(layer.warning(), None);
        assert_eq!(
            layer
                .bindings()
                .map(Rule::appearance_mode)
                .collect::<Vec<_>>(),
            [Some(false), Some(true)]
        );
        let mut rule = layer.bindings().next().unwrap().clone();
        for bad in [
            json!(null),
            json!({}),
            json!({"mode":"system"}),
            json!({"mode":1}),
            json!({"mode":"dark","other":true}),
        ] {
            rule.args = bad;
            assert!(!rule.supported(&[], &[]));
        }
    }

    #[test]
    fn goto_tab_keeps_positions_separate_from_last_and_exports_recordings() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("init.lua");
        let original = r#"
            fugue.bind("ctrl+f8","client.tab.goto",{index=2})
            fugue.bind("ctrl+f9","client.tab.goto",{index=9})
            fugue.bind("ctrl+f10","client.tab.goto",{index=-1})
            fugue.unbind("ctrl+1","client.tab.goto")
        "#;
        std::fs::write(&path, original).unwrap();
        let layer = Layer::load(&path).unwrap();
        assert_eq!(layer.warning(), None);
        assert_eq!(
            layer.bindings().map(Rule::tab_tag).collect::<Vec<_>>(),
            [Some(1), Some(8), Some(-1)]
        );
        let bindings = Bindings::default().with_file(layer);
        assert!(bindings.lookup("ctrl-1").is_none());
        assert_eq!(bindings.lookup("ctrl-f8").unwrap().command, ChooseTab(1));
        assert_eq!(bindings.lookup("ctrl-f10").unwrap().command, ChooseTab(-1));
        let last = bindings.lookup("ctrl-9").unwrap();
        assert_eq!(last.command, ChooseTab(-1));
        assert_eq!(
            bindings.edited(last, Edit::Bind(Some(0), "alt-l".into())),
            bindings
        );
        // A previously saved override must still round-trip with its arguments.
        let edited: Bindings =
            serde_json::from_str(r#"{"chooseTab.-1":["alt-l"],"chooseTab.3":["alt-f"]}"#).unwrap();
        std::fs::write(&path, format!("{original}\n{}", edited.export_lua())).unwrap();
        let result = Bindings::default().with_file(Layer::load(&path).unwrap());
        assert!(result.lookup("ctrl-9").is_none());
        assert!(result.lookup("ctrl-4").is_none());
        assert_eq!(result.lookup("alt-l").unwrap().command, ChooseTab(-1));
        assert_eq!(result.lookup("alt-f").unwrap().command, ChooseTab(3));
    }

    #[test]
    fn tab_indices_require_one_integer_field_and_fit_menu_tags() {
        for args in [
            json!(null),
            json!({}),
            json!({"index":0}),
            json!({"index":-2}),
            json!({"index":1.5}),
            json!({"index":"3"}),
            json!({"index":true}),
            json!({"index":3,"other":4}),
            json!({"index":2147483648_i64}),
        ] {
            assert_eq!(tab_tag("client.tab.goto", &args), None);
        }
        assert_eq!(
            tab_tag("client.tab.goto", &json!({"index":2147483647})),
            Some(i32::MAX - 1)
        );
        assert_eq!(tab_tag("fugue.chooseTab.8", &Value::Null), Some(8));
    }

    #[test]
    fn resize_and_new_floating_are_supported_in_root_modes_and_callbacks() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("init.lua");
        std::fs::write(
            &path,
            r#"
            fugue.mode("resize",{exclusive=true})
            fugue.bind("ctrl+f8","pane.new_floating")
            fugue.bind("ctrl+f9","pane.resize",{direction="right"})
            fugue.bind("resize/left","pane.resize",{direction="left",amount=150})
            fugue.bind("resize/up","pane.resize",{direction="up",amount=2.5})
        "#,
        )
        .unwrap();
        let layer = Layer::load(&path).unwrap();
        assert_eq!(layer.warning(), None);
        let rules = layer.bindings().collect::<Vec<_>>();
        assert_eq!(rules.len(), 4);
        assert_eq!(
            rules[0].native().unwrap().command,
            AppCommand::NewFloatingPane
        );
        assert_eq!(rules[1].resize_args(), Some((Direction::Right, 5.)));
        assert_eq!(rules[2].resize_args(), Some((Direction::Left, 150.)));
        assert_eq!(rules[3].resize_args(), Some((Direction::Up, 2.5)));
        assert!(rules[2].repeats(&layer.0.as_ref().unwrap().doc));
        let mut r = rules[1].clone();
        for bad in [
            json!({}),
            json!({"direction":"back"}),
            json!({"direction":"up","amount":0}),
            json!({"direction":"up","amount":-3}),
            json!({"direction":"up","amount":"7"}),
            json!({"direction":"up","extra":true}),
        ] {
            r.args = bad;
            assert!(!r.supported(&[], &[]));
        }
    }

    #[test]
    fn gui_delta_roundtrip_reset_and_export_keep_unicode_module_bindings() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("快捷键");
        std::fs::create_dir(&root).unwrap();
        let path = root.join("init.lua");
        std::fs::write(root.join("map.lua"), "return {name='client.tab.new'}").unwrap();
        let src="local cfg=require('map')\nfugue.bind('ctrl+alt+f9',cfg.name)\nfugue.unbind('cmd+d','pane.split.right')\n";
        std::fs::write(&path, src).unwrap();
        let b = Bindings::default().with_file(Layer::load(&path).unwrap());
        let a = b.lookup("ctrl-t").unwrap();
        assert_eq!(b.lookup("ctrl-alt-f9"), Some(a));
        assert_eq!(b.lookup("ctrl-d"), None);
        let gui = b.edited(a, Edit::Bind(Some(0), "alt-y".into()));
        assert_eq!(gui.lookup("ctrl-t"), None);
        assert_eq!(gui.lookup("alt-y"), Some(a));
        assert_eq!(gui.changes(), 1);
        let data = serde_json::to_string(&gui).unwrap();
        assert!(!data.contains("f9"));
        let saved: Bindings = serde_json::from_str(&data).unwrap();
        assert_eq!(saved.with_file(b.file.clone()), gui);
        assert_eq!(gui.reset_all(), b);
        std::fs::write(&path, format!("{src}{}", gui.export_lua())).unwrap();
        let exported = Bindings::default().with_file(Layer::load(&path).unwrap());
        for k in ["ctrl-t", "alt-y", "ctrl-alt-f9", "ctrl-d"] {
            assert_eq!(exported.lookup(k), gui.lookup(k), "{k}");
        }
        std::fs::write(&path, src.replace("f9", "f8")).unwrap();
        let reload = gui.with_file(Layer::load(&path).unwrap());
        assert_eq!(reload.lookup("ctrl-alt-f8"), Some(a));
        assert_eq!(reload.lookup("ctrl-alt-f9"), None);
        assert_eq!(reload.lookup("alt-y"), Some(a));
    }
    #[test]
    fn unsupported_targets_cannot_capture_terminal_input_or_shadow_native_keys() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("init.lua");
        std::fs::write(
            &path,
            "fugue.bind('a','unknown') fugue.bind('ctrl+t','invalid') fugue.bind('ctrl+alt+f8','newTab')",
        )
        .unwrap();
        let layer = Layer::load(&path).unwrap();
        assert!(layer.warning().unwrap().contains("unknown"));
        assert_eq!(layer.bindings().count(), 1);
        let b = Bindings::default().with_file(layer);
        assert_eq!(b.lookup("ctrl-t").unwrap().command, NewTab);
        assert_eq!(b.lookup("ctrl-alt-f8").unwrap().command, NewTab);
        assert_eq!(b.lookup("a"), None);
    }
    #[test]
    fn missing_broken_and_runaway_configuration() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("init.lua");
        assert_eq!(Layer::load(&path).unwrap(), Layer::default());
        for text in ["fugue.bind(", "while true do end"] {
            std::fs::write(&path, text).unwrap();
            assert!(Layer::load(&path).is_err());
        }
    }
    #[test]
    fn scoped_search_keeps_strokes_together() {
        let search = Search::new("navigation/⌃b > ↓");
        assert!(search.scope(Some("navigation")));
        assert!(!search.scope(None));
        assert!(search.keys("alt-h ctrl-b down shift-b"));
        assert!(!search.keys("ctrl-b up down"));
        assert!(Search::new("control+shift").keys("ctrl-alt-shift-p"));
        assert!(Search::new("⌘k").keys("ctrl-k"));
        assert!(Search::new("root/ctrl+/").keys("ctrl-/"));
        assert!(Search::new("ctrl+").keys("ctrl-+") == false);
        assert!(Search::new("page up").keys("pageup"));
        let b = Bindings::default();
        assert!(b
            .matches("navigation/ctrl+k", Language::English, false)
            .is_empty());
        assert_eq!(
            b.matches("root/ctrl+k", Language::English, false)[0].command,
            OpenSessionSwitcher
        );
    }
    #[test]
    fn module_and_callback() {
        let path =
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../../docs/examples/keymap-module.lua");
        let layer = Layer::load(&path).unwrap();
        assert_eq!(layer.warning(), None);
        let b = Bindings::default().with_file(layer.clone());
        assert_eq!(b.lookup("ctrl-b c").unwrap().command, NewTab);
        assert_eq!(b.lookup("ctrl-d"), None);
        let r = layer.bindings().find(|r| r.key == "ctrl-alt-j").unwrap();
        assert_eq!(
            layer.invoke(r, &json!({})).unwrap().queued[0]
                .native()
                .unwrap()
                .command,
            FocusNextPane
        );
    }
    #[test]
    fn command_alias_physical_names_and_sequence_limits() {
        assert_eq!(
            canonical("nav/command+Alt+[keyz]>esc").unwrap(),
            "nav/alt+cmd+[KeyZ]>escape"
        );
        assert_eq!(translated("alt+cmd+[KeyZ]>escape"), "ctrl-alt-z escape");
        assert_eq!(translated("ctrl+]>ctrl+/"), "ctrl-] ctrl-/");
        assert!(canonical("ctrl+foo").is_err());
        assert!(canonical("root/j").is_err());
        assert!(canonical("ctrl+j>").is_err());
        assert!(canonical(&vec!["j"; 33].join(">")).is_err());
    }

    #[test]
    fn recording_survives_title_changes_and_does_not_migrate_between_arguments() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("init.lua");
        let src = include_str!("../../../../docs/examples/action-arguments.lua");
        std::fs::write(&path, src).unwrap();
        let b = Bindings::default().with_file(Layer::load(&path).unwrap());
        let first = b.configured_for_key("ctrl-u").unwrap();
        let second = b.configured_for_key("ctrl-y").unwrap();
        assert_ne!(first, second);
        let doc = &b.file.0.as_ref().unwrap().doc;
        assert!(first
            .configured(&b)
            .unwrap()
            .argument_warning(doc)
            .is_none());
        assert!(second
            .configured(&b)
            .unwrap()
            .argument_warning(doc)
            .unwrap()
            .contains("integer"));
        let id = first.id(&b).to_owned();
        let moved = b.edit_recording(first, Edit::Bind(Some(0), "alt-h".into()));
        assert_eq!(moved.configured_for_key("ctrl-u"), None);
        assert_eq!(moved.configured_for_key("alt-h"), Some(first));
        assert_eq!(moved.configured_for_key("ctrl-y"), Some(second));
        let saved = serde_json::to_string(&moved).unwrap();
        assert!(!saved.contains("work_tab") && !saved.contains("Work"));
        let updated = src
            .replace("Work Tab", "Renamed")
            .replace("index = 2, label = \"Work\"", "label = \"Work\", index = 2");
        std::fs::write(&path, &updated).unwrap();
        let reloaded = serde_json::from_str::<Bindings>(&saved)
            .unwrap()
            .with_file(Layer::load(&path).unwrap());
        assert_eq!(reloaded.configured_keys(&id), ["alt-h"]);
        assert_eq!(
            reloaded.edit_recording(first, Edit::Reset),
            reloaded,
            "stale row rejected"
        );
        let target = reloaded.configured_for_key("alt-h").unwrap();
        assert_eq!(
            target.title(&reloaded, Language::English),
            r#"Renamed ({"index":2,"label":"Work"})"#
        );
        let reset = reloaded.edit_recording(target, Edit::Reset);
        assert_eq!(reset.configured_keys(&id), ["ctrl-u"]);
        let exported = moved.export_lua();
        assert!(exported.contains("cmd+u"));
        assert!(exported.contains("work_tab") && exported.contains("index"));
        std::fs::write(&path, format!("{src}\n{exported}")).unwrap();
        let imported = Bindings::default().with_file(Layer::load(&path).unwrap());
        assert_eq!(imported.configured_keys(&id), ["alt-h"]);
    }
    #[test]
    fn configured_actions_transfer_keys_both_ways_and_disappear_when_unloaded() {
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../docs/examples/keymap-presentation.lua");
        let b = Bindings::default().with_file(Layer::load(&path).unwrap());
        let custom = b.configured_for_key("ctrl-y").unwrap();
        let new_tab = b.lookup("ctrl-t").unwrap();
        let edit = Edit::Bind(None, "ctrl-t".into());
        let sources = custom.conflicts(&b, &edit);
        assert_eq!(sources.len(), 1);
        assert_eq!(sources[0].owner, new_tab.into());
        assert_eq!(sources[0].sequence, "ctrl-t");
        let taken = b.edit_recording(custom, edit);
        assert_eq!(taken.lookup("ctrl-t"), None);
        assert_eq!(taken.configured_for_key("ctrl-t"), Some(custom));
        let edit = Edit::Bind(None, "ctrl-y".into());
        let sources = Recording::from(new_tab).conflicts(&taken, &edit);
        assert_eq!(sources.len(), 1);
        assert_eq!(sources[0].owner, custom);
        assert_eq!(sources[0].sequence, "ctrl-y");
        assert_eq!(sources[0].origin, "Configuration file");
        let native = taken.edited(new_tab, edit);
        assert_eq!(native.lookup("ctrl-y"), Some(new_tab));
        assert_eq!(native.configured_for_key("ctrl-y"), None);
        assert_eq!(native.reset_all(), b);
        let detached = native.with_file(Layer::default());
        assert_eq!(detached.configured_for_key("ctrl-t"), None);
        assert_eq!(detached.with_file(b.file.clone()), native);
    }

    #[test]
    fn taking_a_file_prefix_includes_native_and_configured_sequences() {
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../docs/examples/keymap-presentation.lua");
        let b = Bindings::default().with_file(Layer::load(&path).unwrap());
        let destination = Recording::from(b.lookup("ctrl-n").unwrap());
        let change = Edit::Bind(None, "ctrl-b".into());
        let sources = destination.conflicts(&b, &change);
        for key in ["ctrl-b c", "ctrl-b f12"] {
            assert!(sources.iter().any(|s| s.sequence == key && s.origin == "Configuration file"));
        }
        let moved = b.edit_recording(destination, change);
        assert!(moved.continuations("ctrl-b").is_empty());
        assert_eq!(moved.configured_for_key("ctrl-y"), b.configured_for_key("ctrl-y"));
        let saved = serde_json::to_string(&moved).unwrap();
        let restored = serde_json::from_str::<Bindings>(&saved).unwrap().with_file(b.file.clone());
        assert_eq!(restored, moved);
        assert_eq!(restored.reset_all(), b);
    }
}
