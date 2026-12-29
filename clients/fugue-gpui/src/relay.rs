//! AgentRelay.swift packet format and command palette semantics.
use crate::agents::Agent;
use anyhow::{ensure, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{fs, io::Write, path::Path, time::Duration};
use time::{format_description::well_known::Rfc3339, OffsetDateTime};
use uuid::Uuid;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Role {
    #[default]
    ContinueTask,
    ImplementPlan,
    ReviewAndTest,
    DebugFailure,
}
impl Role {
    pub const ALL: [Self; 4] = [
        Self::ContinueTask,
        Self::ImplementPlan,
        Self::ReviewAndTest,
        Self::DebugFailure,
    ];
    pub fn label(self) -> &'static str {
        [
            "Continue Task",
            "Implement Plan",
            "Review & Verify",
            "Diagnose & Fix",
        ][self as usize]
    }
    pub fn badge(self) -> &'static str {
        [
            "Relay · Continue",
            "Plan → Code",
            "Code → Review",
            "Debug → Fix",
        ][self as usize]
    }
    fn directive(self) -> &'static str {
        match self {
            Self::ContinueTask=>"Continue the task from the handoff context. Review what the previous agent completed and carry the remaining work to completion.",
            Self::ImplementPlan=>"Implement the architecture/plan produced by the previous agent. Write clean, production-ready code and run targeted verification.",
            Self::ReviewAndTest=>"Review the previous agent's changes and findings for correctness, edge cases, and regressions, then run targeted tests.",
            Self::DebugFailure=>"Diagnose the error or blocker captured in the handoff context and terminal viewport, identify the root cause, and apply a minimal fix."
        }
    }
}

pub struct Query<'a> {
    pub target: Agent,
    // A leading agent filters new destinations and Export. It never changes
    // which agent a sibling shell would start (CommandPaletteView).
    suggested: Agent,
    pub note: &'a str,
    pub only_target: bool,
}
impl<'a> Query<'a> {
    pub fn parse(input: &'a str, current: Option<Agent>) -> Self {
        let input = input.trim();
        let (first, rest) = input.split_once(' ').unwrap_or((input, ""));
        let explicit = Agent::parse(first);
        let note = if explicit.is_some() {
            rest.trim()
        } else {
            input
        };
        let suggested = if current == Some(Agent::Codex) {
            Agent::Claude
        } else {
            Agent::Codex
        };
        Self {
            target: explicit.unwrap_or(suggested),
            suggested,
            note,
            only_target: explicit.is_some() && note.is_empty(),
        }
    }
    pub fn sibling_target(&self, detected: Option<Agent>) -> Agent {
        detected.unwrap_or(self.suggested)
    }

    pub fn agents(&self) -> impl Iterator<Item = Agent> + '_ {
        std::iter::once(self.target).chain(
            Agent::ALL
                .into_iter()
                .filter(|a| !self.only_target && *a != self.target),
        )
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Destination {
    Split,
    Below,
    Tab,
    Existing(Uuid),
    Copy,
}
fn harness(agent: Agent) -> &'static str {
    if agent == Agent::Agy {
        "antigravity"
    } else {
        agent.id()
    }
}

impl Destination {
    fn disposition(self) -> &'static str {
        match self {
            Self::Split | Self::Below | Self::Copy => "splitRight",
            Self::Tab => "newTab",
            Self::Existing(_) => "siblingPane",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Split | Self::Below | Self::Copy => "Split Right",
            Self::Tab => "New Tab",
            Self::Existing(_) => "Sibling Pane",
        }
    }
}
pub struct Snapshot {
    pub session: String,
    pub source: String,
    pub block: String,
    pub cwd: String,
    pub role: Role,
    pub note: String,
    pub viewport: String,
}
async fn git(cwd: &str, args: &[&str]) -> Option<String> {
    let mut command = tokio::process::Command::new("git");
    #[cfg(windows)]
    command.creation_flags(0x08000000); // CREATE_NO_WINDOW
    command
        .current_dir(cwd)
        .args([
            "--no-pager",
            "--no-optional-locks",
            "-c",
            "core.fsmonitor=false",
        ])
        .args(args)
        .kill_on_drop(true)
        .env("GIT_TERMINAL_PROMPT", "0");
    let out = tokio::time::timeout(Duration::from_millis(800), command.output())
        .await
        .ok()?
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&out.stdout);
    Some(text.lines().take(120).collect::<Vec<_>>().join("\n"))
}
impl Snapshot {
    pub async fn prepare_on_host(
        &self,
        client: &crate::remote::FugueClient,
        targets: &[(Agent, Destination)],
    ) -> Result<Vec<Packet>> {
        let plans = targets
            .iter()
            .map(
                |&(agent, dest)| json!({"target":harness(agent), "disposition":dest.disposition()}),
            )
            .collect::<Vec<_>>();
        let response = client
            .call_rpc_async(
                "relay.prepare",
                json!({
                    "block_id": self.block, "cwd": self.cwd, "role": self.role,
                    "instruction": self.note, "targets": plans,
                    "copy": matches!(targets, [(_, Destination::Copy)])
                }),
            )
            .await?;
        self.prepared(targets, &response)
    }

    fn prepared(&self, targets: &[(Agent, Destination)], response: &Value) -> Result<Vec<Packet>> {
        let rows = response["packets"]
            .as_array()
            .context("Missing handoff packets")?;
        ensure!(rows.len() == targets.len(), "Incomplete handoff");
        targets
            .iter()
            .zip(rows)
            .map(|(&(agent, dest), row)| {
                let body = if dest == Destination::Copy {
                    row["markdown"]
                        .as_str()
                        .filter(|s| !s.is_empty())
                        .context("Missing handoff text")?
                } else {
                    ""
                };
                let archive = row["archive"].as_str().unwrap_or("");
                // Only a generated basename can be interpolated into the shell command.
                // Never interpolate a path, instruction or launch line from an RPC.
                if dest != Destination::Copy {
                    let (stamp, id) = archive
                        .strip_prefix("handoff-")
                        .and_then(|s| s.strip_suffix(".md"))
                        .and_then(|s| s.split_once('-'))
                        .context("Invalid handoff name")?;
                    ensure!(
                        (1..=20).contains(&stamp.len())
                            && stamp.bytes().all(|b| b.is_ascii_digit())
                            && id.len() == 6
                            && id.bytes().all(|b| b.is_ascii_hexdigit()),
                        "Invalid handoff name"
                    );
                }
                Ok(Packet {
                    agent,
                    dest,
                    body: body.to_owned(),
                    archive: archive.to_owned(),
                    source_label: row["source_label"]
                        .as_str()
                        .unwrap_or(&self.source)
                        .to_owned(),
                    instruction: self.note.clone(),
                })
            })
            .collect()
    }

    pub async fn git_context(&self) -> String {
        let (branch, status, diff) = tokio::join!(
            git(&self.cwd, &["branch", "--show-current"]),
            git(&self.cwd, &["status", "--short"]),
            git(
                &self.cwd,
                &["diff", "--no-ext-diff", "--no-textconv", "--stat"]
            )
        );
        let mut text = String::new();
        if let Some(branch) = branch.filter(|s| !s.is_empty()) {
            text += &format!("- **Branch**: `{branch}`\n");
        }
        for (name, result) in [("git status --short", status), ("git diff --stat", diff)] {
            if let Some(body) = result.filter(|s| !s.is_empty()) {
                text += &format!("\n### `{name}`\n```text\n{body}\n```\n");
            }
        }
        text
    }
    pub fn packet(
        &self,
        agent: Agent,
        dest: Destination,
        git: &str,
        local: bool,
    ) -> Result<Packet> {
        let now = OffsetDateTime::now_utc().replace_nanosecond(0)?;
        let mut body=format!("# Fugue Multi-Agent Relay Packet\n\n- **Session**: `{}`\n- **From Agent / Pane**: {} (`{}`)\n- **To Agent**: {}\n- **Relay Mode**: {} (`{}`) · {}\n- **Working Directory**: `{}`\n- **Created At**: `{}`\n\n## 1. Handoff Objective\n\n{}\n",self.session,self.source,self.block,agent.display_name(),self.role.label(),self.role.badge(),dest.label(),self.cwd,now.format(&Rfc3339)?,self.role.directive());
        if !self.note.trim().is_empty() {
            body += &format!("\n### User Relay Instruction\n{}\n", self.note.trim());
        }
        if !git.is_empty() {
            body += &format!("\n## 3. Git Workspace State\n{git}");
        }
        if !self.viewport.trim().is_empty() {
            body += &format!(
                "\n## 4. Terminal Viewport Snapshot (Track B)\n```text\n{}\n```\n",
                self.viewport.trim_end()
            );
        }
        let archive = format!(
            "handoff-{}-{:.6}.md",
            now.unix_timestamp(),
            Uuid::new_v4().simple().to_string()
        );
        if local {
            save(Path::new(&self.cwd), &archive, &body)?;
        } else {
            ensure!(
                dest == Destination::Copy,
                "Remote handoffs require a writable server workspace"
            );
        }
        Ok(Packet {
            agent,
            dest,
            body,
            archive,
            source_label: self.source.clone(),
            instruction: self.note.clone(),
        })
    }
}

fn save(cwd: &Path, archive: &str, body: &str) -> Result<()> {
    ensure!(
        cwd.is_absolute() && cwd.is_dir(),
        "Workspace folder no longer exists"
    );
    let root = cwd.join(".fugue");
    let dir = root.join("relay");
    for folder in [&root, &dir] {
        if let Err(err) = fs::create_dir(folder) {
            if err.kind() != std::io::ErrorKind::AlreadyExists {
                return Err(err.into());
            }
        }
        let meta = fs::symlink_metadata(folder)?;
        ensure!(
            meta.is_dir() && !meta.is_symlink(),
            "Invalid handoff folder"
        );
        #[cfg(windows)]
        {
            use std::os::windows::fs::MetadataExt;
            ensure!(
                meta.file_attributes() & 0x400 == 0,
                "Invalid handoff folder"
            );
        }
    }
    match fs::File::create_new(root.join(".gitignore")) {
        Ok(mut file) => file.write_all(b"*\n")?,
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
        Err(e) => return Err(e.into()),
    }
    let mut latest = tempfile::NamedTempFile::new_in(&dir)?;
    latest.write_all(body.as_bytes())?;
    fs::File::create_new(dir.join(archive))?.write_all(body.as_bytes())?;
    latest.persist(dir.join("latest.md"))?;
    Ok(())
}
pub struct Packet {
    pub dest: Destination,
    pub agent: Agent,
    pub body: String,
    archive: String,
    source_label: String,
    instruction: String,
}
impl Packet {
    // The source host shares the handoff link with other attached views.
    // Viewport text and Git output stay in the workspace file.
    pub fn note(&self, role: Role, source: &str, target: &str) -> Option<serde_json::Value> {
        if self.dest == Destination::Copy {
            return None;
        }
        let disposition = self.dest.disposition();
        let harness = harness(self.agent);
        Some(serde_json::json!({
            "sourceBlockId":source, "targetBlockId":target,
            "sourceAgentLabel":self.source_label, "targetHarness":harness,
            "role":role, "disposition":disposition, "customInstruction":self.instruction,
            "packetPath":format!(".fugue/relay/{}",self.archive),
        }))
    }

    // Keep every user string (including viewport text) in the file, out of the shell.
    pub fn input(&self, running: bool) -> String {
        let prompt = format!(
            "Read .fugue/relay/{} first and follow the handoff objective in that packet.",
            self.archive
        );
        if running {
            return prompt;
        }
        let flag = match self.agent {
            Agent::Agy => "-i",
            _ => "--",
        };
        format!("{} {flag} \"{prompt}\"", self.agent.launch_executable())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn relay_order_aliases_and_instructions() {
        let q = Query::parse("", None);
        assert_eq!(q.agents().count(), Agent::ALL.len());
        assert_eq!(q.target, Agent::Codex);
        assert_eq!(Query::parse("", Some(Agent::Codex)).target, Agent::Claude);
        assert_eq!(
            Query::parse("trae ", None).agents().collect::<Vec<_>>(),
            [Agent::Traex]
        );
        let q = Query::parse("agy  检查结果", None);
        assert_eq!(q.agents().count(), Agent::ALL.len());
        assert_eq!(q.target, Agent::Agy);
        assert_eq!(q.note, "检查结果");
        assert_eq!(Query::parse("finish this", None).note, "finish this");
    }
    #[test]
    fn filters_only_reorder_new_destinations_and_export() {
        for input in ["trae", "trae  核对更改"] {
            let q = Query::parse(input, Some(Agent::Codex));
            assert_eq!(q.target, Agent::Traex);
            assert_eq!(q.agents().next(), Some(Agent::Traex));
            assert_eq!(q.sibling_target(None), Agent::Claude);
            assert_eq!(q.sibling_target(Some(Agent::Cursor)), Agent::Cursor);
        }
        let q = Query::parse("  agy  更新文档  ", Some(Agent::Claude));
        assert_eq!(q.note, "更新文档");
        assert_eq!(q.agents().count(), Agent::ALL.len());
        assert_eq!(q.sibling_target(None), Agent::Codex);
        // A pasted newline is part of a note, not the agent-token delimiter.
        let pasted = Query::parse("agy\nnotes", None);
        assert_eq!(pasted.note, "agy\nnotes");
        assert_eq!(pasted.target, Agent::Codex);
    }

    #[test]
    fn host_packets_require_a_generated_name_and_one_reply_per_destination() {
        let snapshot = Snapshot {
            session: "test".into(),
            source: "shell".into(),
            block: "block:A".into(),
            role: Role::ContinueTask,
            note: "test instruction".into(),
            cwd: "/var/project".into(),
            viewport: String::new(),
        };
        let targets = [(Agent::Claude, Destination::Tab)];
        let row = json!({"archive":"handoff-1798312345-a123ef.md", "source_label":"PowerShell"});
        let response = json!({"packets":[row]});
        let packets = snapshot.prepared(&targets, &response).unwrap();
        assert_eq!(packets[0].source_label, "PowerShell");
        assert!(packets[0]
            .input(false)
            .contains(".fugue/relay/handoff-1798312345-a123ef.md"));
        assert!(!packets[0].input(false).contains("test instruction"));
        assert!(snapshot
            .prepared(&[targets[0], targets[0]], &response)
            .is_err());
        for name in [
            "",
            "../latest.md",
            "handoff-1-a123ef.md\n",
            "handoff-2-a!2345.md",
            "handoff-2-abcde$.md",
        ] {
            assert!(snapshot
                .prepared(&targets, &json!({"packets":[{"archive": name}]}))
                .is_err());
        }
        let copy = [(Agent::Claude, Destination::Copy)];
        let packet = snapshot
            .prepared(&copy, &json!({"packets":[{"markdown":"copy only"}]}))
            .unwrap();
        assert_eq!(packet[0].body, "copy only");
        assert!(snapshot.prepared(&copy, &response).is_err());
    }

    #[test]
    fn parallel_packets_have_stable_distinct_references() {
        let tmp = tempfile::tempdir().unwrap();
        let source = Snapshot {
            session: "Test".into(),
            source: "Codex".into(),
            block: "A".into(),
            cwd: tmp.path().to_str().unwrap().into(),
            role: Role::ReviewAndTest,
            note: "\"; echo user-input\r\n$env:PATH".into(),
            viewport: "visible".into(),
        };
        let dir = tmp.path().join(".fugue/relay");
        let a = source
            .packet(Agent::Claude, Destination::Split, "branch", true)
            .unwrap();
        let b = source
            .packet(Agent::Agy, Destination::Tab, "branch", true)
            .unwrap();
        assert!(a.body.contains("visible") && a.body.contains("user-input"));
        assert!(a.input(false).starts_with("claude -- \"Read "));
        assert!(b.input(false).starts_with("agy -i "));
        assert!(!a.input(false).contains("user-input"));
        assert!(!a.input(true).contains("claude"));
        assert_ne!(a.archive, b.archive);
        let note = a.note(source.role, "block:a", "block:b").unwrap();
        assert_eq!(note["sourceBlockId"], "block:a");
        assert_eq!(note["targetBlockId"], "block:b");
        assert_eq!(note["role"], "reviewAndTest");
        assert_eq!(note["disposition"], "splitRight");
        assert_eq!(note["targetHarness"], "claude");
        assert_eq!(note["customInstruction"], source.note);
        assert!(!note.to_string().contains("visible"));
        assert!(!note.to_string().contains("branch"));
        assert_eq!(
            b.note(source.role, "a", "b").unwrap()["disposition"],
            "newTab"
        );
        let peer = source
            .packet(Agent::Agy, Destination::Existing(Uuid::new_v4()), "", true)
            .unwrap();
        let peer_note = peer.note(source.role, "a", "b").unwrap();
        assert_eq!(peer_note["targetHarness"], "antigravity");
        assert_eq!(peer_note["disposition"], "siblingPane");
        assert!(source
            .packet(Agent::Codex, Destination::Copy, "", false)
            .unwrap()
            .note(source.role, "a", "b")
            .is_none());
        assert_eq!(fs::read_to_string(dir.join(a.archive)).unwrap(), a.body);
        assert_eq!(
            fs::read_to_string(dir.join("latest.md")).unwrap(),
            peer.body
        );
        assert_eq!(
            fs::read_to_string(tmp.path().join(".fugue/.gitignore")).unwrap(),
            "*\n"
        );
        assert!(source
            .packet(Agent::Codex, Destination::Tab, "", false)
            .is_err());
    }
}
