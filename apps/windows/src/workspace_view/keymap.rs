//! Configuration commands and key routing for local Lua keymaps.
use super::*;
use crate::shortcuts::{
    file::{self, Layer, Rule},
    Bindings, NextKey, Recording,
};
#[derive(Default)]
pub(super) struct State {
    pub loading: bool,
    pub error: Option<String>,
    generation: u64,
    pub(super) modes: Vec<ActiveMode>,
    pub(super) hint: Option<sequence_ui::Pending>,
}
#[derive(Clone, PartialEq, Eq)]
pub(super) struct ActiveMode {
    pub id: Uuid,
    pub name: String,
    once: bool,
}
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(super) enum Scope {
    Root,
    Mode(Uuid),
}
pub(super) enum Hit {
    Block,
    Exit,
    Run(Rule),
    Native(crate::shortcuts::Action),
    Prefix,
    Miss,
}
impl State {
    // Match the single shortcut controller across workspace windows. Pending
    // strokes and the animated indicator belong to the active responder only.
    pub(super) fn mirror(&self) -> Self {
        Self {
            modes: self.modes.clone(),
            error: self.error.clone(),
            ..Default::default()
        }
    }
    pub(super) fn sync_modes(&mut self, other: &Self) -> bool {
        if self.modes == other.modes && self.error == other.error {
            return false;
        }
        self.modes.clone_from(&other.modes);
        self.error.clone_from(&other.error);
        self.hint = None;
        true
    }
    fn entered(&mut self, name: String, once: bool) {
        self.modes.push(ActiveMode {
            id: Uuid::new_v4(),
            name,
            once,
        });
    }
    pub fn name(&self, scope: Scope) -> Option<&str> {
        match scope {
            Scope::Mode(id) => self
                .modes
                .iter()
                .find(|m| m.id == id)
                .map(|m| m.name.as_str()),
            Scope::Root => None,
        }
    }
    fn finish(&mut self, scope: Scope) {
        if let Scope::Mode(id) = scope {
            self.modes.retain(|m| m.id != id || !m.once);
        }
    }
    // Both dispatch and the preview traverse declarations newest first.
    // A removed or reassigned file binding must not reappear in either.
    fn available(&self, bindings: &Bindings, r: &Rule) -> bool {
        if self.modes.is_empty() && matches!(
            r.action.as_deref(), Some("client.mode.exit" | "client.mode.exit_all")
        ) {
            return false;
        }
        if r.mode.is_some() {
            return true;
        }
        if let Some(action) = r.native() {
            return bindings.keys(action).contains(&r.key.as_str());
        }
        let Some(program) = &bindings.file.0 else { return false };
        !program.managed(r) || program.configured_root(r)
            .is_some_and(|item| bindings.configured_keys(&item.id).contains(&r.key))
    }
    // A continuation belongs to the mode that accepted the first stroke.
    // Never let a different mode or a root binding complete its sequence.
    pub fn route(
        &self,
        bindings: &crate::shortcuts::Bindings,
        path: &str,
        pending: Option<Scope>,
    ) -> (Scope, Hit) {
        let Some(p) = &bindings.file.0 else {
            return (Scope::Root, Hit::Miss);
        };
        let probe = |name: Option<&str>| {
            for r in p
                .doc
                .bindings
                .iter()
                .rev()
                .filter(|r| r.mode.as_deref() == name && r.key.starts_with(path))
            {
                if !self.available(bindings, r) {
                    continue;
                }
                if r.key == path {
                    if name.is_none() {
                        if let Some(action) = r.native() {
                            return Hit::Native(action);
                        }
                    }
                    return Hit::Run(r.clone());
                }
                if r.key.strip_prefix(path).is_some_and(|s| s.starts_with(' ')) {
                    return Hit::Prefix;
                }
            }
            if name.is_some() {
                for r in p
                    .doc
                    .removals
                    .iter()
                    .filter(|r| r.mode.as_deref() == name && r.action.is_none())
                {
                    if r.key == path {
                        return Hit::Block;
                    }
                    if r.key.strip_prefix(path).is_some_and(|s| s.starts_with(' ')) {
                        return Hit::Prefix;
                    }
                }
            }
            Hit::Miss
        };
        if let Some(scope @ Scope::Mode(_)) = pending {
            return (
                scope,
                self.name(scope).map_or(Hit::Miss, |n| probe(Some(n))),
            );
        }
        if pending.is_none() {
            for mode in self.modes.iter().rev() {
                let scope = Scope::Mode(mode.id);
                let hit = probe(Some(&mode.name));
                if !matches!(hit, Hit::Miss) {
                    return (scope, hit);
                }
                if path == "escape" {
                    return (scope, Hit::Exit);
                }
                if p.doc
                    .modes
                    .iter()
                    .any(|m| m.name == mode.name && m.exclusive)
                {
                    return (scope, Hit::Block);
                }
            }
        }
        if bindings.recorded(path) {
            if let Some(action) = bindings.lookup(path) {
                return (Scope::Root, Hit::Native(action));
            }
            if let Some(Recording::Configured(_, i)) = bindings.configured_for_key(path) {
                let mut r = p.configured[i].rule.clone();
                r.key = path.to_owned();
                return (Scope::Root, Hit::Run(r));
            }
        }
        (Scope::Root, probe(None))
    }
}
impl FugueWorkspace {
    pub(super) fn copy_config_path(&self, cx: &mut gpui::App) {
        cx.write_to_clipboard(ClipboardItem::new_string(
            file::path().to_string_lossy().into_owned(),
        ));
    }
    pub(super) fn reload_keymap(&mut self, cx: &mut Context<Self>) {
        let path = file::path();
        self.keymap.generation += 1;
        self.keymap.loading = true;
        let generation = self.keymap.generation;
        let job = cx
            .background_executor()
            .spawn(async move { Layer::load(&path) });
        cx.spawn(async move |weak, cx| {
            let result = job.await;
            let _ = weak.update(cx, |v, cx| {
                if v.keymap.generation != generation {
                    return;
                }
                v.keymap.loading = false;
                let result = result.and_then(|file| v.apply_file(file, cx));
                v.keymap.error = result.err().or_else(|| v.prefs.shortcuts.file.warning());
                if let Some(err) = &v.keymap.error {
                    v.status_toast =
                        Some((err.chars().take(180).collect(), std::time::Instant::now()));
                }
                cx.notify();
            });
        })
        .detach();
        cx.notify();
    }
    fn apply_file(&mut self, file: Layer, cx: &mut Context<Self>) -> Result<(), String> {
        let next = self.prefs.shortcuts.with_file(file);
        hotkey::sync(&next, cx).map_err(str::to_owned)?;
        self.keymap.modes.retain(|m| {
            next.file
                .0
                .as_ref()
                .is_some_and(|p| p.doc.modes.iter().any(|new| new.name == m.name))
        });
        self.prefs.shortcuts = next;
        self.sequence = None;
        self.keymap.hint = None;
        Ok(())
    }
    fn file_command(
        &mut self,
        r: &Rule,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> Result<bool, String> {
        if let Some(a) = r.native() {
            self.execute_command(a.command, w, cx);
            return Ok(true);
        }
        if let Some(tag) = r.tab_tag() {
            self.execute_command(AppCommand::ChooseTab(tag), w, cx);
            return Ok(true);
        }
        match r.action.as_deref() {
            Some("client.appearance.switch_mode") => {
                let dark = r
                    .appearance_mode()
                    .ok_or("Expected light or dark appearance")?;
                self.execute_command(AppCommand::SetColorScheme(Some(dark)), w, cx);
            }
            Some("client.mode.enter") => {
                let name = r.args["name"].as_str().ok_or("Missing mode")?;
                self.keymap
                    .entered(name.to_owned(), r.args["once"].as_bool().unwrap_or(false));
            }
            Some("client.mode.exit") => {
                self.keymap.modes.pop();
            }
            Some("client.mode.exit_all") => self.keymap.modes.clear(),
            Some("pane.resize") => {
                let (direction, amount) = r.resize_args().ok_or("Invalid pane resize")?;
                if self.resizing.is_none()
                    && !self.settings_sheet_visible()
                    && self.close_prompt.is_none()
                    && self.paste_prompt.is_none()
                {
                    if let Some(session) = self.active_session_mut() {
                        if session
                            .active_tab_mut()
                            .is_some_and(|tab| tab.resize_from_key(direction, amount))
                        {
                            session.save_layers();
                        }
                    }
                }
            }
            Some("pane.send_key") => {
                let key = r.args["key"].as_str().ok_or("Missing terminal key")?;
                let Some(pane) = self.focused_pane().filter(|p| p.send_configured_key(key)) else {
                    return Err(format!("Cannot send {key}"));
                };
                self.retain_local_drag(None);
                self.copy_shine.remove(&pane.id);
            }
            Some("client.key.forward") => return Ok(false),
            _ => {
                static CLIENT_ID: std::sync::OnceLock<String> = std::sync::OnceLock::new();
                let mut context = serde_json::json!({
                    "origin":if r.key.is_empty(){"palette"}else{"key"},
                    "client_id":CLIENT_ID.get_or_init(||format!("client:{}",Uuid::new_v4())),
                    "server":"local"
                });
                if let Some(session) = self.active_session() {
                    context["session_id"] = format!("session:{}", session.id).into();
                }
                if let Some(pane) = self.focused_pane() {
                    context["block_id"] = format!("block:{}", pane.id).into();
                }
                let result = self.prefs.shortcuts.file.invoke(r, &context)?;
                if let Some(updated) = result.updated {
                    self.apply_file(updated, cx)?;
                }
                for command in result.queued {
                    self.file_command(&command, w, cx)?;
                }
                return Ok(result.handled);
            }
        }
        Ok(true)
    }
    pub(super) fn run_file_key(
        &mut self,
        scope: Scope,
        r: &Rule,
        held: bool,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> sequence_ui::Resolution {
        use sequence_ui::Resolution;
        if held
            && !self
                .prefs
                .shortcuts
                .file
                .0
                .as_ref()
                .is_some_and(|p| r.repeats(&p.doc))
        {
            return Resolution::Wait;
        }
        let result = self.file_command(r, w, cx);
        cx.notify();
        match result {
            Ok(handled) => {
                self.keymap.finish(scope);
                if handled {
                    Resolution::Wait
                } else {
                    Resolution::Forward
                }
            }
            Err(e) => {
                self.keymap.error = Some(e.clone());
                self.status_toast = Some((e, std::time::Instant::now()));
                Resolution::Wait
            }
        }
    }
}
impl State {
    pub(super) fn choices(&self, bindings: &Bindings, scope: Scope, path: &str) -> Vec<NextKey> {
        let mut out = Vec::<NextKey>::new();
        if let Some(p) = &bindings.file.0 {
            let name = self.name(scope);
            if scope != Scope::Root && name.is_none() {
                return out;
            }
            for r in p
                .doc
                .bindings
                .iter()
                .rev()
                .filter(|r| r.mode.as_deref() == name && r.key.starts_with(path))
            {
                if !self.available(bindings, r) {
                    continue;
                }
                let rest = if path.is_empty() {
                    r.key.as_str()
                } else if let Some(rest) =
                    r.key.strip_prefix(path).and_then(|s| s.strip_prefix(' '))
                {
                    rest
                } else {
                    continue;
                };
                let (k, continues) = rest
                    .split_once(' ')
                    .map_or((rest, false), |(s, _)| (s, true));
                if k.is_empty() || (k == "escape" && !path.is_empty())
                    || out.iter().any(|c| c.stroke == k)
                {
                    continue;
                }
                out.push(NextKey {
                    stroke: k.into(),
                    title: r.title(&p.doc).to_owned(),
                    continues,
                });
            }
        }
        if scope == Scope::Root {
            for choice in bindings.continuations(path) {
                if !out.iter().any(|c| c.stroke == choice.stroke) {
                    out.push(choice);
                }
            }
        }
        out.sort_by(|a, b| path_catalog::natural(&a.stroke, &b.stroke));
        out
    }
}
impl FugueWorkspace {
    pub(super) fn select_lua_action(
        &mut self,
        generation: Uuid,
        index: usize,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(p) = self
            .prefs
            .shortcuts
            .file
            .0
            .clone()
            .filter(|p| p.id == generation)
        else {
            return;
        };
        let Some(def) = p.doc.actions.get(index).filter(|a| a.args.is_none()) else {
            return;
        };
        self.overlay = ActiveOverlay::None;
        self.palette_query.blur();
        self.run_file_key(
            Scope::Root,
            &Rule {
                spelling: String::new(),
                key: String::new(),
                mode: None,
                action: Some(def.name.clone()),
                callback: None,
                args: serde_json::Value::Null,
                source: String::new(),
            },
            false,
            w,
            cx,
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::shortcuts::Bindings;
    fn fixture() -> Bindings {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("init.lua");
        std::fs::write(
            &path,
            r#"
            fugue.mode("nav",{exclusive=true})
            fugue.bind("nav/g>g","pane.send_key",{key="ctrl+u"})
            fugue.bind("nav/escape","client.mode.exit_all")
            fugue.bind("nav/f10","pane.send_key",{key="down"})
            fugue.bind("nav/f2","pane.send_key",{key="up"})
            fugue.bind("ctrl+alt+f7>c","client.tab.new")
            fugue.bind("ctrl+alt+f7>f5","client.mode.exit")
            fugue.bind("g>g","client.tab.new")
            fugue.bind("above/g>h","client.key.forward")
            fugue.unbind("above/ctrl+w")
            fugue.bind("above/ctrl+j","pane.send_key",{key="down"})
        "#,
        )
        .unwrap();
        let layer = Layer::load(&path).unwrap();
        assert_eq!(layer.warning(), None);
        Bindings::default().with_file(layer)
    }
    #[test]
    fn choices_use_natural_order_and_exclude_inactive_mode_commands() {
        let b = fixture();
        let mut state = State::default();
        let keys = |state: &State, scope, path: &str| {
            state.choices(&b, scope, path).into_iter().map(|c| c.stroke).collect::<Vec<_>>()
        };
        assert_eq!(keys(&state, Scope::Root, "ctrl-alt-f7"), ["c"]);
        assert!(matches!(state.route(&b, "ctrl-alt-f7 f5", Some(Scope::Root)).1, Hit::Miss));
        state.entered("nav".into(), false);
        let mode = Scope::Mode(state.modes[0].id);
        assert_eq!(keys(&state, mode, ""), ["escape", "f2", "f10", "g"]);
        assert_eq!(keys(&state, Scope::Root, "ctrl-alt-f7"), ["c", "f5"]);
        state.modes.clear();
        assert!(keys(&state, mode, "").is_empty());
    }

    #[test]
    fn reloaded_sequence_cannot_take_a_recorded_stroke_or_restore_a_removed_key() {
        use crate::shortcuts::Edit;
        let state = State::default();
        let base = Bindings::default();
        let window = base.lookup("ctrl-n").unwrap();
        let recorded = base.edited(window, Edit::Bind(None, "ctrl-alt-f7".into()));
        let file = fixture().file;
        let reloaded = recorded.with_file(file);
        assert!(matches!(state.route(&reloaded, "ctrl-alt-f7", None).1, Hit::Native(a) if a == window));
        let reset = reloaded.reset_all();
        assert!(matches!(state.route(&reset, "ctrl-alt-f7", None).1, Hit::Prefix));
        let tab = reset.lookup("ctrl-alt-f7 c").unwrap();
        let index = reset.keys(tab).iter().position(|k| *k == "ctrl-alt-f7 c").unwrap();
        let removed = reset.edited(tab, Edit::Remove(index));
        assert!(state.choices(&removed, Scope::Root, "ctrl-alt-f7").is_empty());
        assert!(matches!(state.route(&removed, "ctrl-alt-f7", None).1, Hit::Miss));
        assert!(matches!(state.route(&removed, "g g", Some(Scope::Root)).1, Hit::Native(a) if a == tab));
    }

    #[test]
    fn pending_sequence_is_scoped_and_cannot_fall_through_to_a_different_binding() {
        let b = fixture();
        let mut state = State::default();
        state.entered("nav".into(), false);
        state.entered("above".into(), true);
        let (scope, hit) = state.route(&b, "g", None);
        assert!(matches!(hit, Hit::Prefix));
        assert!(matches!(state.route(&b, "g g", Some(scope)).1, Hit::Miss));
        assert!(
            matches!(state.route(&b,"g h",Some(scope)).1,Hit::Run(r) if r.action.as_deref()==Some("client.key.forward"))
        );
        assert!(matches!(state.route(&b, "ctrl-w", None).1, Hit::Block));
        assert!(matches!(state.route(&b, "escape", None).1, Hit::Exit));
        state.finish(scope);
        assert_eq!(state.modes.len(), 1);
        assert!(matches!(state.route(&b, "x", None).1, Hit::Block));
        assert!(
            matches!(state.route(&b,"escape",None).1,Hit::Run(r) if r.action.as_deref()==Some("client.mode.exit_all"))
        );
        let (outer, _) = state.route(&b, "g", None);
        assert!(
            matches!(state.route(&b,"g g",Some(outer)).1,Hit::Run(r) if r.args["key"]=="ctrl+u")
        );
    }
    #[test]
    fn once_removes_only_the_handling_instance_even_after_another_push() {
        let b = fixture();
        let mut state = State::default();
        state.entered("above".into(), true);
        let (old, _) = state.route(&b, "ctrl-j", None);
        state.entered("above".into(), false);
        state.finish(old);
        assert_eq!(state.modes.len(), 1);
        assert_ne!(old, Scope::Mode(state.modes[0].id));
    }
}
