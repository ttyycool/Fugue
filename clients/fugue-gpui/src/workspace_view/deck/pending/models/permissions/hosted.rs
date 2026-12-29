//! Per-turn permissions for Codex and TRAE. A user's choice and the last
//! settings reported by the host can legitimately disagree.
use super::*;
use fugue_agents::app_server::ThreadPermissions;

#[derive(Clone, PartialEq, Eq, Hash)]
pub(super) struct Thread {
    host: Option<Uuid>,
    provider: String,
    id: String,
}

pub(super) struct Display {
    pub shown: Mode,
    pub label: String,
    pub compact: String,
    pub tip: String,
    pub header: String,
    pub amber: bool,
}

impl Display {
    fn new(actual: Option<&ThreadPermissions>, picked: Option<AccessMode>, zh: bool) -> Self {
        let now = actual.and_then(ThreadPermissions::mode);
        let selected = picked.or(now);
        let current = match (now, actual.is_some(), zh) {
            (Some(mode), _, _) => Mode::Hosted(mode).label(),
            (None, true, true) => "自定义",
            (None, true, false) => "Custom",
            (None, false, true) => "权限模式",
            (None, false, false) => "Permissions",
        };
        let compact = selected.map_or(current, |m| Mode::Hosted(m).label());
        let header = match actual {
            Some(settings) => {
                let title = if zh { "当前" } else { "Current" };
                format!("{title} · {current} · {} · {}", settings.approval_policy, settings.sandbox)
            }
            None => if zh { "权限模式（随下一轮生效）" } else { "Permissions for the next turn" }.into(),
        };
        let pending = picked.is_some() && picked != now;
        let label = if pending && actual.is_some() {
            format!("{current} → {compact}")
        } else {
            compact.to_string()
        };
        let mut tip = header.clone();
        if pending {
            let next = if zh { "下一轮" } else { "Next turn" };
            tip.push_str(&format!("\n{next} · {compact}"));
        }
        if let Some(mode) = selected {
            tip.push('\n');
            tip.push_str(Mode::Hosted(mode).detail(zh));
        }
        tip.push_str(if zh {
            "\n每一轮都可以切换，审批请求会显示在输入框上方"
        } else {
            "\nChange permissions each turn. Approval requests appear above the editor."
        });
        Self {
            shown: selected.map_or(Mode::Default, Mode::Hosted),
            label, compact: compact.to_string(), header, tip,
            amber: now == Some(AccessMode::FullAccess) || selected == Some(AccessMode::FullAccess),
        }
    }
}

impl Agents {
    pub(super) fn permission_thread(&self) -> Option<Thread> {
        let state = &self.thread.snapshot;
        if self.launch_tab().is_some() {
            return None;
        }
        let provider = state.access_provider.as_ref()?;
        if self.model_tab()?.cli() != provider.as_str() {
            return None;
        }
        Some(Thread {
            host: self.selection?.host,
            provider: provider.clone(),
            id: state.hosted.clone()?,
        })
    }

    pub(in crate::workspace_view::deck::pending::models) fn picked_access(&self) -> Option<AccessMode> {
        self.pending.permission.picks.get(&self.permission_thread()?).copied()
    }

    pub(super) fn hosted_display(&self) -> Option<Display> {
        let key = self.permission_thread()?;
        Some(Display::new(
            self.thread.snapshot.permissions.as_ref(),
            self.pending.permission.picks.get(&key).copied(),
            self.language.is_chinese(),
        ))
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn access_fixture(&self, picker: bool) -> (f32, f32, bool, String, Value) {
        let control = &self.pending.permission;
        let frame = if picker { &control.picker_anchor } else { &control.anchor };
        let anchor = frame.get().expect("hosted permission trigger").center();
        let label = self.hosted_display().unwrap().label;
        let (_, params) = self.hosted_target().unwrap().request("fixture", Some("review"), false);
        (anchor.x.into(), anchor.y.into(), self.permission_menu_open(), label, params)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn presentation_waits_for_readback_and_keeps_full_access_highlighted() {
        let actual = ThreadPermissions { approval_policy: "never".into(), sandbox: "dangerFullAccess".into() };
        let pending = Display::new(Some(&actual), Some(AccessMode::ReadOnly), false);
        assert_eq!(pending.label, "Full Access → Read Only");
        assert_eq!(pending.compact, "Read Only");
        assert!(pending.amber);
        let read = ThreadPermissions { approval_policy: "on-request".into(), sandbox: "readOnly".into() };
        let confirmed = Display::new(Some(&read), Some(AccessMode::ReadOnly), false);
        assert_eq!(confirmed.label, "Read Only");
        assert!(!confirmed.amber);
        let custom = ThreadPermissions { approval_policy: "granular".into(), sandbox: "workspaceWrite".into() };
        assert_eq!(Display::new(Some(&custom), None, true).label, "自定义");
        assert_eq!(Display::new(None, None, false).label, "Permissions");
        assert!(Display::new(Some(&read), Some(AccessMode::FullAccess), true).amber);
    }

    #[test]
    fn provider_host_and_thread_identity_are_all_required() {
        let original = Thread { host: None, provider: "codex".into(), id: "id".into() };
        let mut state = Control::default();
        state.picks.insert(original.clone(), AccessMode::ReadOnly);
        for other in [
            Thread { host: Some(Uuid::new_v4()), ..original.clone() },
            Thread { provider: "traex".into(), ..original.clone() },
            Thread { id: "new".into(), ..original.clone() },
        ] {
            assert!(!state.picks.contains_key(&other));
        }
    }
}

