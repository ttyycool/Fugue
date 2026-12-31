//! Slash completion for terminal and pending tabs. A selected command edits
//! the draft. Only a subsequent submit can write to the active terminal.
use super::*;
use crate::terminal::agent_prompt::commands::{builtins, cli};
use std::path::{Path, PathBuf};
mod custom;

#[derive(Clone, Debug, PartialEq, Eq)]
enum Source {
    Builtin,
    User,
    Project,
    Plugin(String),
}
impl Source {
    fn label(&self, zh: bool) -> String {
        match self {
            Source::Builtin => {
                if zh {
                    "内置"
                } else {
                    "Built-in"
                }
            }
            Source::Project => {
                if zh {
                    "项目"
                } else {
                    "Project"
                }
            }
            Source::User => {
                if zh {
                    "个人"
                } else {
                    "Personal"
                }
            }
            Source::Plugin(name) => {
                return if zh {
                    format!("插件 {name}")
                } else {
                    format!("Plugin {name}")
                }
            }
        }
        .into()
    }
}
#[derive(Clone, Debug, PartialEq, Eq)]
struct Command {
    name: String,
    description: String,
    hint: Option<String>,
    source: Source,
}
impl Command {
    fn insertion(&self) -> String {
        format!(
            "/{}{}",
            self.name,
            if self.hint.is_some() { " " } else { "" }
        )
    }
}

fn query(draft: &str) -> Option<&str> {
    let word = draft.trim_start_matches([' ', '\n']).strip_prefix('/')?;
    (!word.contains([' ', '\n'])).then_some(word)
}

fn matches_for(program: &str, zh: bool, extra: &[Command], query: &str) -> Vec<Command> {
    let language = usize::from(zh);
    let builtin = builtins(program);
    let all = builtin
        .iter()
        .map(|c| Command {
            name: c.name.into(),
            description: c.description[language].into(),
            hint: c.hint.map(|h| h[language].into()),
            source: Source::Builtin,
        })
        .chain(
            extra
                .iter()
                .filter(|c| !builtin.iter().any(|b| b.name == c.name))
                .cloned(),
        );
    if query.is_empty() {
        return all.collect();
    }
    let q = query.to_lowercase();
    let needle: Vec<_> = q.chars().collect();
    let mut result = Vec::new();
    for c in all {
        if c.name == query && c.hint.is_none() {
            return Vec::new();
        }
        let rank = if c.name.to_lowercase().starts_with(&q) {
            3000 - c.name.chars().count() as i32
        } else if let Some(score) = mentions::score(&needle, &c.name) {
            1000 + score
        } else if c.description.to_lowercase().contains(&q) {
            0
        } else {
            continue;
        };
        result.push((-rank, c));
    }
    result.sort_by_key(|(rank, _)| *rank);
    result.into_iter().map(|(_, c)| c).collect()
}

#[derive(Default)]
pub(super) struct Slash {
    cache: HashMap<(String, PathBuf), (Instant, Vec<Command>)>,
    loading: HashSet<(String, PathBuf)>,
    current: Option<(String, bool, String, Option<PathBuf>)>,
    rows: Vec<Command>,
    selected: usize,
    navigated: bool,
    list_id: Uuid,
    scroll: gpui::UniformListScrollHandle,
}
impl Slash {
    pub(super) fn list(&self) -> Option<scroll::List> {
        (!self.rows.is_empty()).then(|| scroll::List {
            id: self.list_id,
            count: self.rows.len(),
            selected: self.selected,
            handle: self.scroll.0.borrow().base_handle.clone(),
        })
    }

    pub(super) fn dismiss(&mut self) {
        if self.current.take().is_some() || !self.rows.is_empty() {
            self.rows.clear();
            self.selected = 0;
            self.navigated = false;
            self.scroll = Default::default();
        }
    }

    // The scanner can finish after the user has navigated the built-ins,
    // or after the query has changed. Only update the currently visible list.
    fn refresh_results(&mut self, lookup: &(String, PathBuf), extra: &[Command]) -> bool {
        let Some((program, zh, word, Some(dir))) = self.current.as_ref() else {
            return false;
        };
        if program != &lookup.0 || dir != &lookup.1 {
            return false;
        }
        let rows = matches_for(program, *zh, extra, word);
        if rows == self.rows {
            return false;
        }
        let previous = self.rows.get(self.selected).filter(|_| self.navigated);
        let position = previous.and_then(|old| {
            rows.iter().position(|c| c.name == old.name && c.source == old.source)
        });
        self.navigated = position.is_some();
        self.selected = position.unwrap_or(0);
        self.rows = rows;
        self.list_id = Uuid::new_v4();
        true
    }
}

fn local_root(cli: &str, local: bool, cwd: &str) -> Option<PathBuf> {
    (local && matches!(cli, "claude" | "cursor") && Path::new(cwd).is_absolute())
        .then(|| PathBuf::from(cwd))
}

impl Agents {
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn sample_command_list(&mut self, cx: &mut Context<Self>) {
        // An isolated catalogue without depending on the user's installed plugins.
        let s = &mut self.composer.slash;
        assert_eq!(s.rows.len(), 4);
        s.rows.extend((1..=12).map(|i| Command {
            name: format!("build-{i:02}"),
            description: format!("Build target {i}"),
            hint: None,
            source: Source::Project,
        }));
        s.list_id = Uuid::new_v4();
        cx.notify();
    }

    fn composer_cli(&self) -> &str {
        if let Some(t) = self.handoff_tab().or_else(|| self.pending_tab()) {
            return t.cli();
        }
        self.composer
            .active
            .as_ref()
            .and_then(|d| d.agent.as_ref())
            .map_or("", |a| cli(&a.program))
    }
    pub(super) fn offers_commands(&self) -> bool {
        !builtins(self.composer_cli()).is_empty()
    }
    pub(super) fn can_open_commands(&self) -> bool {
        self.composer.draft().is_some_and(|d| {
            !d.pending && d.line.composition_id().is_none() && d.text.trim().is_empty()
        })
    }
    pub(super) fn set_command(&mut self, text: &str, cx: &mut Context<Self>) {
        let Some(d) = self.composer.draft_mut() else {
            return;
        };
        if d.pending || d.line.composition_id().is_some() {
            return;
        }
        let end = d.text.encode_utf16().count();
        d.line.commit(&mut d.text, Some(0..end), text, false);
        d.edited();
        self.drawer.blur();
        self.inspector.blur();
        self.composer.focused = true;
        self.composer.slash.dismiss();
        cx.notify();
    }
    pub(super) fn refresh_slash(&mut self, cx: &mut Context<Self>) {
        let word = self
            .composer
            .draft()
            .filter(|d| self.composer.focused && !d.pending && d.line.composition_id().is_none())
            .and_then(|d| query(&d.text));
        let Some(word) = word else {
            self.composer.slash.dismiss();
            return;
        };
        let program = self.composer_cli().to_owned();
        let zh = self.language.is_chinese();
        let root = local_root(
            &program,
            self.composer
                .active
                .as_ref()
                .is_some_and(|d| d.key.host.is_none()),
            self.inspector.workspace_root(),
        );
        let key = (program, zh, word.to_owned(), root);
        let s = &mut self.composer.slash;
        let extra = if let Some(root) = &key.3 {
            let lookup = (key.0.clone(), root.clone());
            let cached = s.cache.get(&lookup);
            if cached.is_none_or(|(at, _)| at.elapsed() > Duration::from_secs(30))
                && s.loading.insert(lookup.clone())
            {
                let target = lookup.clone();
                let task = crate::remote::runtime().spawn_blocking(move || {
                    let home = if cfg!(feature = "visual-tests") {
                        None
                    } else {
                        dirs::home_dir()
                    };
                    custom::scan(&target.0, &target.1, home.as_deref())
                });
                cx.spawn(async move |weak, cx| {
                    let result = task.await;
                    let _ = weak.update(cx, |v, cx| {
                        let s = &mut v.composer.slash;
                        s.loading.remove(&lookup);
                        let Ok(rows) = result else { return };
                        if s.cache.len() >= 32 {
                            s.cache
                                .retain(|_, (at, _)| at.elapsed() < Duration::from_secs(30))
                        }
                        if s.refresh_results(&lookup, &rows) {
                            cx.notify();
                        }
                        s.cache.insert(lookup, (Instant::now(), rows));
                    });
                })
                .detach();
            }
            cached.map_or(&[][..], |(_, rows)| rows.as_slice())
        } else {
            &[]
        };
        if s.current.as_ref() == Some(&key) {
            return;
        }
        let rows = matches_for(&key.0, zh, extra, &key.2);
        s.current = Some(key);
        s.list_id = Uuid::new_v4();
        s.selected = 0;
        s.navigated = false;
        s.scroll = Default::default();
        s.rows = rows;
    }

    pub(super) fn slash_key(&mut self, e: &KeyDownEvent, cx: &mut Context<Self>) -> bool {
        let k = &e.keystroke;
        self.refresh_slash(cx);
        let s = &mut self.composer.slash;
        let n = s.rows.len();
        if n == 0 {
            return false;
        }
        match k.key.as_str() {
            "escape" => self.set_command("", cx),
            "up" | "down" => {
                let up = k.key == "up";
                s.selected = (s.selected + if up { n - 1 } else { 1 }) % n;
                s.navigated = true;
            }
            _ if !e.is_held => {
                let insertion = s.rows[s.selected].insertion();
                self.set_command(&insertion, cx)
            }
            _ => {}
        }
        cx.notify();
        true
    }
    pub(super) fn slash_popup(
        &self,
        width: f32,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let s = &self.composer.slash;
        let count = s.rows.len();
        if count == 0 || self.composer.attachments.menu {
            return None;
        }
        let zh = self.language.is_chinese();
        let mut list = gpui::uniform_list(
            "agents-command-rows",
            count,
            cx.processor(move |v, range: std::ops::Range<usize>, _, cx| {
                let state = &v.composer.slash;
                range
                    .filter_map(|i| {
                        let cmd = state.rows.get(i)?;
                        let list_id = state.list_id;
                        let insertion = cmd.insertion();
                        let selected = state.selected == i;
                        let owner = v.composer.active.clone();
                        let query = state.current.clone();
                        Some(
                            div()
                                .id(gpui::ElementId::named_usize(
                                    format!("slash-{list_id}"),
                                    i,
                                ))
                                .w_full()
                                .h(px(scroll::ROW))
                                .flex()
                                .items_center()
                                .gap(px(8.))
                                .px(px(10.))
                                .rounded(px(7.))
                                .cursor_pointer()
                                .when(selected, |s| s.bg(p.selected))
                                .active(|s| s.opacity(0.68))
                                .child(
                                    div()
                                        .max_w(px(width * 0.43))
                                        .flex_shrink_0()
                                        .truncate()
                                        .font_family("Consolas")
                                        .font_weight(gpui::FontWeight::SEMIBOLD)
                                        .text_size(px(12.))
                                        .text_color(p.ink)
                                        .child(format!("/{}", cmd.name)),
                                )
                                .when_some(cmd.hint.clone(), |s, h| {
                                    s.child(
                                        div()
                                            .max_w(px(width * 0.25))
                                            .truncate()
                                            .font_family("Consolas")
                                            .text_size(px(11.))
                                            .text_color(p.tertiary())
                                            .child(h),
                                    )
                                })
                                .child(
                                    div()
                                        .flex_1()
                                        .min_w_0()
                                        .truncate()
                                        .text_size(px(12.))
                                        .text_color(p.muted)
                                        .child(cmd.description.clone()),
                                )
                                .child(
                                    div()
                                        .flex_shrink_0()
                                        .max_w(px(width * 0.24))
                                        .truncate()
                                        .px(px(6.))
                                        .py(px(1.5))
                                        .rounded_full()
                                        .bg(p.pill())
                                        .text_size(px(10.5))
                                        .font_weight(gpui::FontWeight::MEDIUM)
                                        .text_color(p.tertiary())
                                        .child(cmd.source.label(zh)),
                                )
                                .on_click(cx.listener(move |v, _, _, cx| {
                                    if v.composer.focused
                                        && !v.composer.attachments.menu
                                        && v.composer.active == owner
                                        && v.composer.slash.current == query
                                        && v.composer.slash.list_id == list_id
                                        && v.composer.draft().and_then(|d| self::query(&d.text))
                                            == query.as_ref().map(|q| q.2.as_str())
                                    {
                                        v.set_command(&insertion, cx)
                                    }
                                })),
                        )
                    })
                    .collect::<Vec<_>>()
            }),
        )
        .track_scroll(s.scroll.clone())
        .w_full()
        .h(self.composer.indicator.height());
        list.style().restrict_scroll_to_axis = Some(true);
        Some(self.completion_list(width, list, p, w, cx))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn delayed_commands_follow_the_selected_command_not_its_old_row() {
        let lookup = ("claude".to_owned(), PathBuf::from("project"));
        let custom = |name: &str| Command {
            name: name.into(),
            description: String::new(),
            hint: None,
            source: Source::Project,
        };
        let a = custom("project-a");
        let b = custom("project-b");
        let mut s = Slash {
            current: Some((lookup.0.clone(), true, String::new(), Some(lookup.1.clone()))),
            ..Default::default()
        };
        assert!(s.refresh_results(&lookup, std::slice::from_ref(&b)));
        s.selected = s.rows.len() - 1;
        s.navigated = true;
        assert!(!s.refresh_results(&lookup, std::slice::from_ref(&b)));
        assert!(s.refresh_results(&lookup, &[a.clone(), b.clone()]));
        assert_eq!(s.rows[s.selected], b);
        assert!(!s.refresh_results(&("claude".into(), "elsewhere".into()), &[]));
        assert_eq!(s.rows[s.selected], b);
        assert!(s.refresh_results(&lookup, &[a]));
        assert_eq!(s.selected, 0);
        assert!(!s.navigated);
        s.dismiss();
        assert!(!s.refresh_results(&lookup, &[b]));
        assert!(s.rows.is_empty());
    }

    #[test]
    fn slash_requires_a_single_leading_token_and_finishes_bare_commands() {
        assert_eq!(query(" \n /cmp"), Some("cmp"));
        for s in ["text /cmp", "/cmp ", "/cmp\nnext", "quote @abc"] {
            assert_eq!(query(s), None)
        }
        assert!(matches_for("codex", false, &[], "compact").is_empty());
        assert_eq!(
            matches_for("claude", true, &[], "compact")[0].insertion(),
            "/compact "
        );
        assert_eq!(
            matches_for("codex", true, &[], "cmp")[0].insertion(),
            "/compact"
        );
        assert_eq!(
            matches_for("claude", false, &[], "btw")[0].insertion(),
            "/btw "
        );
        assert_eq!(matches_for("codex", true, &[], "审查")[0].name, "review");
        assert_eq!(matches_for("codex", false, &[], "in")[0].name, "init");
        assert!(matches_for("pi", false, &[], "").is_empty());
    }

    #[test]
    fn never_index_a_remote_host_or_a_relative_root() {
        let dir = tempfile::tempdir().unwrap();
        let cwd = dir.path().to_str().unwrap();
        assert!(local_root("claude", false, cwd).is_none());
        assert!(local_root("cursor", true, "project").is_none());
        assert!(local_root("codex", true, cwd).is_none());
        assert_eq!(local_root("cursor", true, cwd).unwrap(), dir.path());
    }

    fn write(root: &Path, path: &str, value: &str) {
        let file = root.join(path);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(file, value).unwrap()
    }
    #[test]
    fn claude_prefers_project_commands_and_lists_only_enabled_plugins() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let home = root.join("home");
        write(root,".claude/commands/sub/check.md","---\r\ndescription: >-\r\n  verify\r\n  staging\r\nargument-hint: '<branch>'\r\n---\r\nbody");
        write(root, ".claude/commands/clear.md", "# hidden by built-in");
        write(
            root,
            ".claude/skills/local/SKILL.md",
            "---\nname: local-test\n---\n# a test",
        );
        write(
            root,
            ".claude/skills/hidden/SKILL.md",
            "---\nuser-invocable: false\n---",
        );
        write(&home, ".claude/commands/check.md", "wrong source");
        write(&home, ".claude/commands/helpme.md", "personal");
        write(
            &home,
            ".claude/settings.json",
            r#"{"enabledPlugins":{"test@user":true,"ignored@user":false}}"#,
        );
        let plugin = home.join("plugin");
        write(&plugin, "commands/run.md", "# plugin command");
        let installed = serde_json::json!({"plugins":{"test@user":[{"installPath":plugin}],"ignored@user":{"installPath":plugin}}});
        write(
            &home,
            ".claude/plugins/installed_plugins.json",
            &installed.to_string(),
        );
        let extra = custom::scan("claude", root, Some(&home));
        let list = matches_for("claude", false, &extra, "");
        assert_eq!(
            list[5..]
                .iter()
                .map(|c| c.name.as_str())
                .collect::<Vec<_>>(),
            ["check", "local-test", "helpme", "test:run"]
        );
        assert_eq!(list[5].description, "verify staging");
        assert_eq!(list[5].insertion(), "/check ");
        assert_eq!(list[5].source, Source::Project);
        assert_eq!(list[6].description, "a test");
        assert_eq!(list[8].source.label(true), "插件 test");
    }
    #[test]
    fn cursor_follows_cli_override_order_and_disambiguates_skill_folders() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let home = root.join("home");
        write(root, ".claude/commands/check.md", "project");
        write(root, ".claude/commands/sub/nested.md", "skip");
        write(&home, ".cursor/commands/check.md", "personal");
        write(root, ".agents/skills/check/SKILL.md", "hidden by command");
        write(root, ".agents/skills/first/test/SKILL.md", "first");
        write(root, ".agents/skills/second/test/SKILL.md", "second");
        write(root, ".agents/skills/build/skip/SKILL.md", "skip");
        write(root, ".cursor/skills/goal/SKILL.md", "shadowed by goal");
        let extra = custom::scan("cursor", root, Some(&home));
        let list = matches_for("cursor", false, &extra, "");
        assert_eq!(
            list[8..]
                .iter()
                .map(|c| c.name.as_str())
                .collect::<Vec<_>>(),
            ["check", "first-test", "second-test"]
        );
        assert_eq!(list[8].source, Source::User);
        assert_eq!(list[8].description, "personal");
    }
}
