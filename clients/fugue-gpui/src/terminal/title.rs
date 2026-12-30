//! A shell can leave its OSC title behind when a program starts. Remember
//! the owner of each title, just like TerminalTitleState on macOS.
use super::*;
use std::time::Duration;

#[derive(Default)]
pub(super) struct Title {
    reported: String,
    last_server_title: Option<String>,
    pub(super) streaming: bool,
    pub(super) server_managed: bool,
    // An agent may have no conversation title, and the same executable
    // can run a noninteractive subcommand. Preserve the server's answer.
    server_agent: Option<&'static str>,
    pub(super) own_account: bool,
    pub(super) command: Option<Arc<fugue_protocol::AgentCommandRun>>,
    command_initial: Option<gpui::SharedString>,
    pub(super) command_dismissed: bool,
    pub(super) command_retrying: bool,
    pub(super) restore: restore_agent::Restore,
    shell: bool,
    pub(super) group: i32,
    owner: Option<i32>,
    pending: bool,
    prefer_generated: bool,
    agent: Option<String>,
}

// DeckBlockSnapshot.agentDisplayName, including aliases used by older servers.
fn deck_name(id: &str) -> Option<&'static str> {
    Some(match id.to_ascii_lowercase().as_str() {
        "claude" => "Claude Code",
        "codex" => "Codex",
        "trae" | "traex" => "TRAE",
        "agy" => "Antigravity",
        "cursor" => "Cursor",
        "grok" => "Grok",
        "gemini" => "Gemini",
        _ => return None,
    })
}

impl Title {
    pub(super) fn initial(program: &str, reported: String) -> Self {
        let mut title = Self {
            prefer_generated: true,
            ..Default::default()
        };
        title.foreground(program, 0);
        if !reported.eq_ignore_ascii_case(program) {
            title.report(reported);
        }
        title
    }

    pub(super) fn set_command(&mut self, run: Option<&fugue_protocol::AgentCommandRun>) -> bool {
        if self.command.as_deref() == run { return false; }
        self.command_initial = run.map(|r| crate::program::command_letter(&r.name));
        self.command = run.cloned().map(Arc::new);
        self.command_dismissed = false;
        self.command_retrying = false;
        true
    }
    pub(super) fn set_own_account(&mut self, own: bool) -> bool {
        std::mem::replace(&mut self.own_account, own) != own
    }

    pub(super) fn set_agent(&mut self, managed:bool, name:Option<&str>)->bool{
        let agent = name.and_then(deck_name);
        let changed = (self.server_managed, self.server_agent) != (managed, agent);
        self.server_managed = managed;
        self.server_agent = agent;
        changed
    }

    pub(super) fn server_update(
        &mut self,
        program: &str,
        program_changed: bool,
        group: i32,
        raw: &str,
        agent_title: Option<String>,
    ) -> bool {
        let group_changed = self.group != group;
        let before = self.visible().map(str::to_owned);
        self.foreground(program, group);
        self.agent = agent_title;
        // An unrelated status, label or resize frame can carry the previous
        // title while a more recent OSC title is already on the PTY stream.
        if self.last_server_title.as_deref() != Some(raw) {
            self.last_server_title = Some(raw.to_owned());
            let placeholder = raw.trim().is_empty()
                || crate::program::normalize(raw) == crate::program::normalize(program)
                || (!self.shell && shell_prompt(raw));
            self.reported = if placeholder {
                String::new()
            } else {
                raw.to_owned()
            };
            self.owner = (!self.shell && !placeholder).then_some(group);
            self.pending = false;
        } else if group_changed || (program_changed && (self.shell || shell_prompt(raw))) {
            self.reported.clear();
            self.owner = None;
            self.pending = false;
        }
        group_changed || before.as_deref() != self.visible()
    }

    pub(super) fn report(&mut self, text: String) {
        self.reported = text;
        self.owner = (!self.shell).then_some(self.group);
        self.pending = true;
    }

    pub(super) fn foreground(&mut self, program: &str, group: i32) {
        self.group = group;
        self.shell = fugue_pty::is_known_shell(program);
        // An OSC update can precede the first process observation of the
        // program which wrote it. Bind it to that observation once.
        if self.pending {
            self.owner = (!self.shell).then_some(group);
            self.pending = false;
        }
    }

    pub(super) fn current_report(&self) -> &str {
        if self.owner == Some(self.group) { &self.reported } else { "" }
    }

    fn visible(&self) -> Option<&str> {
        if let Some(agent) = self.agent.as_deref().filter(|s| !s.trim().is_empty()) {
            return Some(agent);
        }
        let text = self.reported.trim();
        if text.is_empty() || (self.prefer_generated && self.owner != Some(self.group)) {
            return None;
        }
        Some(text)
    }
}

pub(super) fn server_program<'a>(reported: &'a str, agent: Option<&str>) -> &'a str {
    match agent {
        Some("claude") => "claude",
        Some("codex") => "codex",
        Some("traex") => "traex",
        Some("agy") => "agy",
        Some("cursor") => "cursor-agent",
        _ => reported,
    }
}

// Match TerminalAgentTitleCoordinator.showServerTitle. An unnamed
// Codex thread can emit an OSC title containing only a folder and an ID.
// Preserve that raw value for transcript lookup, never show it as the name.
pub(super) fn server_identity<'a>(
    managed: bool,
    reported: &'a str,
    agent: Option<&str>,
    conversation: Option<String>,
) -> (&'a str, Option<String>) {
    let Some(agent) = agent.filter(|a| managed && !a.is_empty()) else {
        return (reported, None);
    };
    // Older servers can promote the ConPTY launch path to agent_title.
    // Check both the actual host process and the displayed agent.
    let program = server_program(reported, Some(agent));
    let title = conversation.filter(|title| !title.trim().is_empty()
        && !agent_titles::is_executable_title(title, reported)
        && !agent_titles::is_executable_title(title, program)).or_else(|| {
        match agent {
            "claude" => Some("Claude Code".into()),
            "codex" => Some("Codex".into()),
            "traex" => Some("TRAE".into()),
            _ => None,
        }
    });
    (program, title)
}

fn shell_prompt(raw: &str) -> bool {
    let text = raw.trim().to_ascii_lowercase();
    if matches!(
        text.as_str(),
        "windows powershell"
            | "administrator: windows powershell"
            | "command prompt"
            | "administrator: command prompt"
    ) || [r"\powershell.exe", r"\pwsh.exe", r"\cmd.exe"]
        .iter()
        .any(|exe| text.ends_with(exe))
    {
        return true;
    }
    let Some((host, path)) = text.split_once(':') else {
        return false;
    };
    let path = path.trim();
    !host.contains(' ')
        && host.find('@').is_some_and(|i| i > 0)
        && (path == "~"
            || path.starts_with("~/")
            || path.starts_with("~\\")
            || path.starts_with('/')
            || path.as_bytes().get(1) == Some(&b':'))
}

// Match CodingAgent.exact and AgentTitleNormalizer on macOS. Windows
// process names may include a directory with spaces and an .exe suffix.
pub(super) fn coding_agent(program: &str) -> bool {
    let file = program
        .trim()
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or_default();
    fugue_pty::is_coding_agent_program(file.split_whitespace().next().unwrap_or_default())
}

use fugue_agents::titles::normalize as agent_titles;

fn local_agent_title(program: &str, raw: &str, cwd: &str, abbreviated: &str) -> Option<String> {
    use unicode_segmentation::UnicodeSegmentation;

    let program = crate::program::normalize(program);
    let mut title = match program.as_str() {
        "codex" | "traex" | "trae" | "trae-cli" | "trae-agent" => {
            agent_titles::codex_title_text(raw, cwd, abbreviated)
                .unwrap_or_else(|| if program == "codex" { "Codex".into() } else { "TRAE".into() })
        }
        "claude" => agent_titles::claude_title_text(raw),
        _ if agent_titles::has_claude_dingbat_prefix(raw) => agent_titles::claude_title_text(raw),
        _ => return None,
    };
    // Swift's String.count counts grapheme clusters, including joined emoji.
    let mut clusters = title.grapheme_indices(true);
    if let Some((cut, _)) = clusters.nth(79) {
        if clusters.next().is_some() {
            let prefix = title[..cut].trim();
            title = format!("{prefix}…");
        }
    }
    Some(title)
}

pub(super) fn display_program(program: &str) -> String {
    let base = program
        .trim()
        .rsplit(['\\', '/'])
        .next()
        .unwrap_or_default();
    let name = if base.to_ascii_lowercase().ends_with(".exe") {
        &base[..base.len() - 4]
    } else {
        base
    };
    match name.to_ascii_lowercase().as_str() {
        "" => "Terminal".into(),
        "pwsh" | "powershell" => "PowerShell".into(),
        "claude" => "Claude Code".into(),
        "codex" => "Codex".into(),
        "cursor" => "Cursor".into(),
        "trae" | "traex" => "TRAE".into(),
        "agy" | "antigravity" => "Antigravity".into(),
        _ => crate::program::display_name(name)
            .unwrap_or(name)
            .to_owned(),
    }
}

impl TerminalPane {
    pub fn prefer_generated(&self, prefer: bool) {
        self.title.lock().unwrap().prefer_generated = prefer;
    }
    pub(crate) fn is_deck_agent(&self) -> bool {
        self.deck_agent_name().is_some()
    }

    pub(crate) fn deck_agent_name(&self) -> Option<&'static str> {
        use fugue_agents::detect::{self, ProcessFacts};
        if self.exit.finished() { return None; }
        let title = {
            let state = self.title.lock().unwrap();
            if state.server_managed { return state.server_agent; }
            state.reported.clone()
        };
        // Older servers and local PTYs need the same fallback as the
        // server. In particular, stale reports must not revive a shell.
        let program_name = crate::program::normalize(&self.program_name.lock().unwrap());
        if detect::is_shell(&program_name) { return None; }
        let process = ProcessFacts { program_name, title, ..Default::default() };
        let known = detect::agent_by_program(&process.program_name);
        if known.is_some() || process.program_name == "gemini" {
            return detect::canonical_agent(known.as_ref(), &process).and_then(deck_name);
        }
        let mut apps=Vec::new();
        if let Some(records)=self.reports.lock().unwrap().as_ref() {
            for r in records.values(){
                apps.extend([&r.app,&r.id].into_iter().filter(|s|!s.is_empty()).cloned());
            }
        }
        if let Some(agent)=self.activity.lock().unwrap().as_ref().and_then(|a|a.agent.as_ref()){
            apps.push(agent.as_str().to_owned());
        }
        let agent=detect::detect_agent(&process,&apps);
        detect::canonical_agent(agent.as_ref(), &process).and_then(deck_name)
    }

    pub(crate) fn command_initial(&self) -> Option<gpui::SharedString> {
        self.title.lock().unwrap().command_initial.clone()
    }
    pub(crate) fn agent_command(&self) -> Option<(String, String)> {
        self.title.lock().unwrap().command.as_ref().map(|r| (r.id.clone(), r.name.clone()))
    }
    pub(crate) fn own_account(&self) -> bool {
        self.title.lock().unwrap().own_account
    }

    pub fn reported_title(&self) -> String {
        self.title.lock().unwrap().reported.clone()
    }
    // A pane label belongs to its header. A tab has its own label and
    // otherwise follows the focused program, even after a pane rename.
    pub fn display_title(&self) -> String {
        if let Some(label) = self
            .label
            .lock()
            .unwrap()
            .as_ref()
            .filter(|s| !s.is_empty())
        {
            return label.clone();
        }
        self.program_title()
    }
    pub fn program_title(&self) -> String {
        let reported = {
            let state = self.title.lock().unwrap();
            if let Some(seed) = state.restore.title() {
                return seed.to_owned();
            }
            if let Some(agent) = state.agent.as_ref().filter(|s| !s.trim().is_empty()) {
                return agent.clone();
            }
            state.visible().map(|text| (text.to_owned(), !state.server_managed && !state.shell))
        };
        if let Some((text, local)) = reported {
            let program = self.program_name.lock().unwrap().clone();
            if agent_titles::is_executable_title(&text, &program) {
                return display_program(&program);
            }
            if local {
                if coding_agent(&program) || agent_titles::has_claude_dingbat_prefix(&text) {
                    let cwd = self.cwd.lock().unwrap().clone();
                    if let Some(clean) = local_agent_title(&program, &text, &cwd, &self.homes.display(&cwd)) {
                        return clean;
                    }
                }
            }
            return text;
        }
        display_program(&self.program_name.lock().unwrap())
    }
    pub fn title_directory(&self) -> String {
        if self.shows_title_directory() {
            self.short_cwd()
        } else {
            String::new()
        }
    }

    pub(crate) fn shows_title_directory(&self) -> bool {
        let ordinary_report = {
            let state = self.title.lock().unwrap();
            state.restore.title().is_none() && state.visible().is_some_and(|text| {
                !state
                    .agent
                    .as_ref()
                    .is_some_and(|agent| !agent.trim().is_empty())
                    && !agent_titles::has_claude_dingbat_prefix(text)
            })
        };
        !ordinary_report || coding_agent(&self.program_name.lock().unwrap())
    }
    // One watcher per PTY, shared by mirrored windows. Hold no PTY handles
    // during sleeps or network calls, and never block the GPUI render thread.
    pub(super) fn watch_program(&self, pid: Option<i32>) {
        let backend = Arc::downgrade(&self.backend);
        let child = match self.backend.lock().unwrap().as_ref() {
            Some(Backend::Local { child, .. }) => Some(Arc::downgrade(child)),
            _ => None,
        };
        let program = self.program_name.clone();
        let cwd = self.cwd.clone();
        let title = self.title.clone();
        let dirty = self.dirty_rev.clone();
        let exited = self.exit.clone();
        crate::remote::runtime().spawn(async move {
            let mut seen = 0;
            let mut idle = 0;
            loop {
                tokio::time::sleep(Duration::from_millis(if pid.is_some() {
                    700
                } else {
                    1200
                }))
                .await;
                if backend.strong_count() == 0 {
                    break;
                }
                // ConPTY can keep its output pipe open after the command has
                // exited. Reap the child even when there is no new terminal data.
                if let Some(child) = &child {
                    let Some(child) = child.upgrade() else { break };
                    // The reader may already have seen EOF. Reap anyway so
                    // that the header receives the actual process status.
                    let status = child.lock().ok().and_then(|mut c| c.try_wait().ok().flatten());
                    if let Some(status) = status {
                        if exited.record(status.exit_code() as i32) {
                            dirty.fetch_add(1, Ordering::Relaxed);
                        }
                        let local = backend.upgrade().and_then(|b| b.lock().ok()?.take());
                        // ClosePseudoConsole may wait for the reader to drain.
                        tokio::task::spawn_blocking(move || drop(local));
                        break;
                    }
                }
                if exited.finished() {
                    if child.is_some() {
                        continue;
                    }
                    break;
                }
                // A server providing BlockMeta already pushes these fields in
                // stream order. Keep inspection only for legacy subscriptions.
                if pid.is_none() && title.lock().unwrap().streaming {
                    break;
                }
                let rev = dirty.load(Ordering::Relaxed);
                if seen == rev && idle < 5 {
                    idle += 1;
                    continue;
                }
                idle = 0;
                seen = rev;
                let (name, group, folder, server) = if let Some(pid) = pid {
                    let Ok(info) =
                        tokio::task::spawn_blocking(move || fugue_pty::inspect_process(None, pid))
                            .await
                    else {
                        break;
                    };
                    if info.program_name.is_empty() {
                        continue;
                    }
                    // A shell's OSC 7 is authoritative. PowerShell's process
                    // working directory need not follow its prompt location.
                    let folder = if info.program_name.eq_ignore_ascii_case("cmd") {
                        info.cwd
                    } else {
                        String::new()
                    };
                    (info.program_name, info.foreground_group, folder, None)
                } else {
                    let Some((client, id)) = backend.upgrade().and_then(|b| {
                        let guard = b.lock().ok()?;
                        match guard.as_ref()? {
                            Backend::Server {
                                client, block_id, ..
                            } => Some((client.clone(), block_id.clone())),
                            _ => None,
                        }
                    }) else {
                        break;
                    };
                    if !client.is_connected() {
                        break;
                    }
                    let Ok(raw) = client
                        .call_rpc_async("block.inspect", serde_json::json!({"block_id":id}))
                        .await
                    else {
                        continue;
                    };
                    let Ok(block) = serde_json::from_value::<fugue_protocol::BlockSnapshot>(raw)
                    else {
                        continue;
                    };
                    if title.lock().unwrap().streaming {
                        break;
                    }
                    if let Some(code) = block.exited {
                        if exited.record(code) {
                            dirty.fetch_add(1, Ordering::Relaxed);
                        }
                        break;
                    }
                    let (name, title) = server_identity(
                        client.supports_agent_meta(), &block.program_name,
                        block.agent.as_deref(), block.agent_title,
                    );
                    (
                        name.to_owned(),
                        block.foreground_group,
                        block.cwd,
                        Some((block.title, title, client.supports_agent_meta(), block.agent, block.own_account, block.agent_command)),
                    )
                };
                let mut changed = false;
                if !folder.is_empty() {
                    let mut path = cwd.lock().unwrap();
                    if std::path::Path::new(&*path) != std::path::Path::new(&folder) {
                        *path = folder;
                        changed = true;
                    }
                }
                let switched = {
                    let mut prog = program.lock().unwrap();
                    let switched = *prog != name;
                    if switched {
                        *prog = name.clone();
                    }
                    switched
                };
                changed |= switched;
                {
                    let mut t = title.lock().unwrap();
                    if let Some((raw, agent, managed, identity, own_account, command)) = server {
                        if t.streaming { break; }
                        changed |= t.set_agent(managed, identity.as_deref());
                        changed |= t.set_own_account(own_account);
                        changed |= t.set_command(command.as_ref());
                        changed |= t.server_update(&name, switched, group, &raw, agent);
                    } else {
                        let old = t.visible().map(str::to_owned);
                        t.foreground(&name, group);
                        let agent = crate::agents::Agent::parse(&crate::program::normalize(&name));
                        let prior = t.restore.title().map(str::to_owned);
                        t.restore.report(&name, agent.map(|a| a.id()), None, None);
                        changed |= prior.as_deref() != t.restore.title();
                        changed |= old.as_deref() != t.visible();
                    }
                }
                if changed {
                    dirty.fetch_add(1, Ordering::Relaxed);
                }
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn account_changes_in_the_same_shell_invalidate_the_badge() {
        let mut title = Title::initial("pwsh.exe", String::new());
        assert!(!title.set_own_account(false));
        assert!(title.set_own_account(true));
        assert!(!title.set_own_account(true));
        assert!(title.set_own_account(false));
        assert!(!title.own_account);
    }

    #[test]
    fn shell_titles_and_program_titles_have_distinct_owners() {
        let mut t = Title::initial("pwsh.exe", "Shell title".into());
        t.foreground("pwsh", 2);
        assert_eq!(t.visible(), None);
        t.prefer_generated = false;
        assert_eq!(t.visible(), Some("Shell title"));
        t.prefer_generated = true;
        t.foreground("vim", 3);
        assert_eq!(t.visible(), None);
        t.report("Editing README".into());
        t.foreground("vim", 3);
        assert_eq!(t.visible(), Some("Editing README"));
        t.foreground("vim", 4);
        assert_eq!(t.visible(), None);
        t.agent = Some("Refine tabs".into());
        assert_eq!(t.visible(), Some("Refine tabs"));
    }
    #[test]
    fn pane_rename_preserves_generated_path_and_independent_tab_title() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mut tab = crate::model::TabModel::single(pane.id);
        let panes = HashMap::from([(pane.id, pane.clone())]);
        *pane.cwd.lock().unwrap() = "/work/repo".into();
        *pane.label.lock().unwrap() = Some("build logs".into());
        assert_eq!(pane.display_title(), "build logs");
        assert_eq!(pane.title_directory(), "/work/repo");
        assert_eq!(tab.display_title(&panes), "Codex");
        tab.label = Some("Release".into());
        assert_eq!(tab.display_title(&panes), "Release");
        assert_eq!(pane.display_title(), "build logs");
    }

    #[test]
    fn reported_agent_titles_retain_paths_without_matching_unrelated_programs() {
        for name in [
            "-claude",
            "codex",
            "traex",
            "trae",
            "trae-cli",
            "trae-agent",
            "agy",
            "antigravity",
            "cursor-agent",
            r"C:\Program Files\Codex.EXE",
        ] {
            assert!(coding_agent(name), "{name}");
        }
        for name in ["codex-helper", "cursor", "vim", "pi-tool", "not-claude"] {
            assert!(!coding_agent(name), "{name}");
        }
        let (pane, _wire) = TerminalPane::fixture_focus();
        *pane.cwd.lock().unwrap() = "/work/repo".into();
        pane.title.lock().unwrap().report("Build".into());
        assert_eq!(pane.title_directory(), "/work/repo");
        *pane.program_name.lock().unwrap() = "vim".into();
        assert_eq!(pane.title_directory(), "");
        pane.title.lock().unwrap().report("✳ Task".into());
        assert_eq!(pane.title_directory(), "/work/repo");
        pane.title.lock().unwrap().report("✳Task".into());
        assert_eq!(pane.title_directory(), "");
        pane.title.lock().unwrap().agent = Some("Review".into());
        assert_eq!(pane.title_directory(), "/work/repo");
    }

    #[test]
    fn generated_titles_use_product_names_and_respect_reset() {
        assert_eq!(display_program(r"C:\bin\PowerShell.EXE"), "PowerShell");
        assert_eq!(display_program("claude"), "Claude Code");
        assert_eq!(display_program("cmd.exe"), "cmd");
        let mut t = Title::initial("cmd", "".into());
        t.report("File editor".into());
        t.foreground("vim", 1337);
        assert_eq!(t.visible(), Some("File editor"));
        t.report(String::new());
        assert_eq!(t.visible(), None);
    }
    #[test]
    fn server_titles_preserve_live_osc_and_clear_stale_shell_prompts() {
        let mut t = Title::initial("pwsh", String::new());
        for prompt in [
            r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe",
            "Administrator: Command Prompt",
            "dev@host: ~/workspace",
            "dev@host: D:\\Work",
        ] {
            t.server_update("codex", true, 7, prompt, None);
            assert_eq!(t.visible(), None);
        }
        t.server_update("codex", false, 7, "Codex.exe", None);
        assert_eq!(t.visible(), None);
        t.server_update("codex", false, 7, "Task A", None);
        t.report("Live task".into());
        t.server_update("codex", false, 7, "Task A", None);
        assert_eq!(t.visible(), Some("Live task"));
        t.server_update("codex", false, 7, "Task A", Some("Server thread".into()));
        assert_eq!(t.visible(), Some("Server thread"));
        t.server_update("vim", true, 8, "Task A", None);
        assert_eq!(t.visible(), None);
        assert_eq!(server_program("node", Some("codex")), "codex");
        assert_eq!(server_program("node", Some("cursor")), "cursor-agent");
        assert_eq!(server_program("node", Some("new-agent")), "node");
    }

    #[test]
    fn legacy_titles_strip_noise_and_count_joined_emoji_once() {
        let title = |program, raw| local_agent_title(program, raw, "/home/me/repo", "~/repo");
        let raw = "⠋ Working… | ~/repo | 中文  对话 | 01a24b98-088d-7c7b-84ac-56aa7...";
        assert_eq!(title("codex.exe", raw).as_deref(), Some("中文 对话"));
        assert_eq!(title("traex", "Working | repo").as_deref(), Some("TRAE"));
        assert_eq!(title("node", "✳ Fix UI").as_deref(), Some("Fix UI"));
        assert_eq!(title("claude", "✻").as_deref(), Some("Claude Code"));
        assert_eq!(title("vim", "Working | file"), None);
        let emoji = "👩‍💻".repeat(80);
        assert_eq!(title("claude", &emoji), Some(emoji.clone()));
        assert_eq!(title("claude", &format!("{emoji}!")), Some(format!("{}…", "👩‍💻".repeat(79))));
    }

    #[test]
    fn conpty_paths_are_not_agent_names_or_pane_labels() {
        let path = r"C:\Program Files\OpenAI\CODEX.exe";
        for (program, raw) in [("codex", path), ("node", r"C:\Program Files\nodejs\node.exe")] {
            let (_, title) = server_identity(true, program, Some("codex"), Some(raw.into()));
            assert_eq!(title.as_deref(), Some("Codex"));
        }
        let (pane, _wire) = TerminalPane::fixture_focus();
        *pane.program_name.lock().unwrap() = "codex".into();
        pane.title.lock().unwrap().report(path.into());
        assert_eq!(pane.program_title(), "Codex");
        assert_eq!(pane.reported_title(), path);
        *pane.label.lock().unwrap() = Some("Build logs".into());
        pane.title.lock().unwrap().report(r"Review D:\release\installer.exe".into());
        assert_eq!(pane.program_title(), r"Review D:\release\installer.exe");
        assert_eq!(pane.display_title(), "Build logs");
    }

    #[test]
    fn server_unnamed_thread_hides_osc_but_keeps_it_for_lookup() {
        for (agent, expected) in [("claude", "Claude Code"), ("codex", "Codex"), ("traex", "TRAE")] {
            let (program, override_title) = server_identity(true, "node", Some(agent), Some("  ".into()));
            let raw = "repo | 01a25e98-f090-7c9c-bb16-d264e...";
            let mut state = Title::initial(program, String::new());
            state.server_update(program, false, 8, raw, override_title);
            assert_eq!(state.current_report(), raw);
            state.report("Working".into());
            assert_eq!(state.visible(), Some(expected));
        }
        assert_eq!(server_identity(true, "node", Some("cursor"), None), ("cursor-agent", None));
        assert_eq!(server_identity(true, "pwsh", None, Some("old".into())), ("pwsh", None));
    }

    async fn server_pane(managed: bool) -> (Arc<TerminalPane>, tokio::io::DuplexStream) {
        use fugue_protocol::{Frame, FrameKind};
        let (client, mut wire) = tokio::io::duplex(65536);
        let (client, _) = FugueClient::from_async_stream(client, None, None);
        let features = if managed { vec![fugue_protocol::AGENT_META_FEATURE] } else { vec![] };
        let (reply, _) = tokio::join!(client.call_rpc_async("server.info", serde_json::json!({})), async {
            let req = Frame::read_from(&mut wire).await.unwrap().unwrap();
            let body: serde_json::Value = serde_json::from_slice(&req.payload).unwrap();
            Frame::json(FrameKind::RpcResponse, req.stream_id, &serde_json::json!({
                "id":body["id"], "ok":true, "result":{"features":features}
            })).unwrap().write_to(&mut wire).await.unwrap();
        });
        reply.unwrap();
        assert_eq!(client.supports_agent_meta(), managed);
        let block = serde_json::from_value(serde_json::json!({
            "block_id":"block:focus", "window_id":"window:test", "session_id":"session:test",
            "title":"", "program_name":"2.1.340", "agent":"claude", "agent_title":"移动端首页加载优化",
            "cwd":"D:/work", "cols":100, "rows":24, "cell_width":0, "cell_height":0,
            "pid":101, "foreground_group":8, "starting":false, "output_seq":0
        })).unwrap();
        (TerminalPane::attach_server_block(client, &block).unwrap(), wire)
    }

    #[test]
    fn legacy_snapshot_ignores_unadvertised_agent_metadata() {
        crate::remote::runtime().block_on(async {
            let (pane, _wire) = server_pane(false).await;
            assert_eq!(pane.program_title(), "2.1.340");
        });
    }

    #[test]
    fn ordered_block_meta_updates_a_live_pane_and_its_mirror() {
        use fugue_protocol::{Frame, FrameKind, SubscribeBlockPayload};
        crate::remote::runtime().block_on(async {
            let (pane, mut wire) = server_pane(true).await;
            assert_eq!(*pane.program_name.lock().unwrap(), "claude");
            assert_eq!(pane.program_title(), "移动端首页加载优化");
            #[cfg(windows)]
            { *pane.cwd.lock().unwrap() = r"D:\work".into(); }
            let mirror = pane.mirror();
            let sub = Frame::read_from(&mut wire).await.unwrap().unwrap();
            let id = serde_json::from_slice::<SubscribeBlockPayload>(&sub.payload)
                .unwrap()
                .stream_id;
            for (label, program, agent, expected, code) in [
                (Some("Build logs"), "node", Some("codex"), "Codex", None),
                (None, "powershell.exe", None, "PowerShell", None),
                (None, "powershell.exe", None, "PowerShell", Some(-1)),
                (None, "powershell.exe", None, "PowerShell", Some(37)),
            ] {
                let rev = pane.dirty_rev.load(Ordering::Relaxed);
                let meta = serde_json::json!({"block_id":"block:focus", "label":label,
                    "title":"Windows PowerShell","cwd":"D:/work","agent":agent,"exited":code,
                    "program_name":program,"pid":101,"foreground_group":14});
                Frame::json(FrameKind::BlockMeta, id, &meta)
                    .unwrap()
                    .write_to(&mut wire)
                    .await
                    .unwrap();
                tokio::time::timeout(Duration::from_secs(2), async {
                    while pane.dirty_rev.load(Ordering::Relaxed) == rev {
                        tokio::task::yield_now().await;
                    }
                })
                .await
                .unwrap();
                for p in [&pane, &mirror] {
                    assert_eq!(p.display_title(), label.unwrap_or(expected));
                    assert_eq!(p.program_title(), expected);
                    assert_eq!(p.exit.code(), code);
                    assert_eq!(p.accepts_input(), code.is_none());
                    assert_eq!(*p.cwd.lock().unwrap(), if cfg!(windows) { r"D:\work" } else { "D:/work" });
                }
            }
        });
    }
}

#[cfg(test)]
mod deck_tests {
    use super::*;

    #[test]
    fn agent_labels_follow_server_identity_even_if_the_wrapper_does_not_change() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        *pane.program_name.lock().unwrap() = "node.exe".into();
        for (id, label) in [("claude", "Claude Code"), ("cursor", "Cursor"), ("trae", "TRAE"),
                            ("Agy", "Antigravity"), ("gemini", "Gemini")] {
            assert!(pane.title.lock().unwrap().set_agent(true, Some(id)));
            assert_eq!(pane.deck_agent_name(), Some(label));
            assert!(!pane.title.lock().unwrap().set_agent(true, Some(id)));
        }
        pane.title.lock().unwrap().set_agent(true, None);
        assert_eq!(pane.deck_agent_name(), None);
    }

    #[test]
    fn explicit_identity_wins_even_when_program_and_title_suggest_an_agent() {
        let (pane,_wire)=TerminalPane::fixture_focus();
        *pane.program_name.lock().unwrap()="codex.exe".into();
        {
            let mut title=pane.title.lock().unwrap();
            title.set_agent(true,None);
            title.reported="Claude Code".into();
        }
        assert!(!pane.is_deck_agent());
        for id in ["claude","codex","traex","agy","cursor","grok","gemini"] {
            pane.title.lock().unwrap().set_agent(true,Some(id));
            assert!(pane.is_deck_agent(),"{id}");
        }
        pane.title.lock().unwrap().set_agent(true,Some("unknown"));
        assert!(!pane.is_deck_agent());
        pane.title.lock().unwrap().set_agent(true,Some("codex"));
        pane.exit.record(0);
        assert!(!pane.is_deck_agent());
    }

    #[test]
    fn fallback_recognizes_wrappers_and_never_inherits_an_exited_agents_title() {
        let (pane,_wire)=TerminalPane::fixture_focus();
        {
            let mut title=pane.title.lock().unwrap();
            title.set_agent(false,None);
            title.reported="✳ Review changes".into();
        }
        for (program,expected) in [(r"C:\Program Files\Tools\CODEX.EXE",true),
            ("node.exe",true),("powershell.exe",false),("cmd",false),("zsh",false),("rg.exe",false)]{
            *pane.program_name.lock().unwrap()=program.into();
            assert_eq!(pane.is_deck_agent(),expected,"{program}");
        }
        pane.title.lock().unwrap().reported.clear();
        *pane.program_name.lock().unwrap()="node.exe".into();
        assert!(!pane.is_deck_agent());
        let mut a=fugue_protocol::BlockActivity::idle(100);
        a.agent=Some(fugue_protocol::AgentId::Cursor);
        *pane.activity.lock().unwrap()=Some(a);
        assert!(pane.is_deck_agent());
        *pane.program_name.lock().unwrap()="pwsh".into();
        assert!(!pane.is_deck_agent());
    }
}
