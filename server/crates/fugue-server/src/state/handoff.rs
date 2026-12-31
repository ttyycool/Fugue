//! A server handing its terminals to the next one, and the next one taking them.
//!
//! - **Handoff** (`server.restart {keep_terminals: true}`, SIGUSR1/SIGUSR2, `fugue-server stop
//!   --keep-terminals`): the stopping server freezes every holder block at a VT snapshot, writes
//!   `<runtime>/handoff/` (`handoff.json` and one `<block uuid>.ghostsnp` per block), detaches
//!   from the holders and exits. The next server reads it at startup: same session, window and
//!   block ids, layouts, labels, floating layers, focus order, each block's metadata and activity,
//!   its screen and scrollback from the snapshot, and from each holder the output made since the
//!   snapshot's sequence number.
//! - **Checkpoint** (`<runtime>/layout.json`, rewritten every few seconds when it changes): the
//!   same without snapshots. After a crash or SIGKILL the next server finds no handoff: it rebuilds
//!   each live holder's block from the checkpoint (or, for a block the checkpoint does not know,
//!   from the holder's metadata) and replays the holder's ring buffer into a fresh terminal.
//!
//! Both are in the runtime directory, which a reboot clears along with the holders.

use super::holders::{self, Attach, LOST_EXIT_CODE};
use super::{
    generate_default_session_label, Backend, BlockActor, BlockMetadata, ServerState, SessionRecord, VtState,
    WindowRecord, DEFAULT_SCROLLBACK_BYTES, SERVER_VERSION,
};
use anyhow::{anyhow, Context, Result};
use chrono::Utc;
use fugue_agents::{ActivityCarry, ActivityMachine, Signal};
use fugue_protocol::{FloatingLayerSnapshot, LayoutNode, ProgramStatusRecord};
#[cfg(unix)]
use fugue_pty::holder::{self as pty_holder, HolderError};
#[cfg(windows)]
use super::windows_holder as pty_holder;
use pty_holder::{FoundHolder, Hello};
use fugue_vt::HeadlessTerminal;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::Arc;
use tracing::{info, warn};

/// The format of `handoff.json` and `layout.json`. Fields are only added, with defaults.
pub const FORMAT: u32 = 1;
const HANDOFF_DIR: &str = "handoff";
const HANDOFF_FILE: &str = "handoff.json";
const CHECKPOINT_FILE: &str = "layout.json";
/// A handoff older than this is stale (its server stopped long ago and nobody started the next).
const HANDOFF_MAX_AGE_MS: i64 = 24 * 3600 * 1000;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct Carry {
    pub format: u32,
    /// "handoff" or "checkpoint".
    pub kind: String,
    pub written_at_ms: i64,
    pub server_pid: u32,
    #[serde(default)]
    pub server_version: String,
    #[serde(default)]
    pub sessions: Vec<SessionCarry>,
    #[serde(default)]
    pub blocks: Vec<BlockCarry>,
    /// The hosted app-server endpoints this server listened on, bound again by the next one so
    /// the CLIs in its terminals reconnect (`app_server`).
    #[serde(default)]
    pub app_server_endpoints: Vec<EndpointCarry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct SessionCarry {
    pub id: String,
    pub label: String,
    pub cwd: String,
    pub active_window_id: Option<String>,
    pub revision: u64,
    pub windows: Vec<WindowCarry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct WindowCarry {
    pub id: String,
    pub label: String,
    pub layout: LayoutNode,
    #[serde(default)]
    pub floating: Vec<FloatingLayerSnapshot>,
    pub focused_block_id: String,
    #[serde(default)]
    pub zoomed_block_id: Option<String>,
    #[serde(default)]
    pub muted: bool,
    #[serde(default)]
    pub recent_focus: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct HolderRef {
    pub holder_pid: i32,
    pub child_pid: i32,
    pub socket: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct EndpointCarry {
    pub provider: String,
    #[serde(default)]
    pub home: Option<String>,
    #[serde(default)]
    pub port: u16,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct BlockCarry {
    pub block_id: String,
    pub window_id: String,
    pub session_id: String,
    pub title: String,
    #[serde(default)]
    pub label: Option<String>,
    pub program_name: String,
    pub cwd: String,
    pub cols: u16,
    pub rows: u16,
    pub cell_width: u32,
    pub cell_height: u32,
    pub pid: i32,
    pub foreground_group: i32,
    #[serde(default)]
    pub exited: Option<i32>,
    #[serde(default)]
    pub statuses: BTreeMap<String, ProgramStatusRecord>,
    #[serde(default)]
    pub osc_title_group: i32,
    #[serde(default)]
    pub last_polled_cwd: String,
    #[serde(default)]
    pub osc7_cwd_seen: bool,
    #[serde(default)]
    pub argv: Vec<String>,
    #[serde(default)]
    pub program_shown: String,
    #[serde(default)]
    pub foreground_pid: i32,
    #[serde(default)]
    pub entered_tui: Option<bool>,
    #[serde(default)]
    pub agent_title: Option<(String, String)>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_resume: Option<(String, String)>,
    #[serde(default)]
    pub own_command: Option<super::own_command_run::CommandRun>,
    #[serde(default)]
    pub activity: Option<ActivityCarry>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_user_input_ms: Option<i64>,
    /// The output sequence number the snapshot is at.
    #[serde(default)]
    pub output_seq: u64,
    /// The snapshot's file in the handoff directory (handoffs only).
    #[serde(default)]
    pub snapshot: Option<String>,
    /// The holder that runs the program; None for a direct terminal or an ended one.
    #[serde(default)]
    pub holder: Option<HolderRef>,
}

impl BlockActor {
    fn carry(&self, output_seq: u64, snapshot: Option<String>) -> BlockCarry {
        let m = self.meta.read();
        let holder = self.holder.lock().as_ref().map(|h| HolderRef {
            holder_pid: h.holder_pid,
            child_pid: h.child_pid,
            socket: h.socket.to_string_lossy().into_owned(),
        });
        BlockCarry {
            block_id: m.block_id.clone(),
            window_id: m.window_id.clone(),
            session_id: m.session_id.clone(),
            title: m.title.clone(),
            label: m.label.clone(),
            program_name: m.program_name.clone(),
            cwd: m.cwd.clone(),
            cols: m.cols,
            rows: m.rows,
            cell_width: m.cell_width,
            cell_height: m.cell_height,
            pid: m.pid,
            foreground_group: m.foreground_group,
            exited: m.exited,
            statuses: m.statuses.clone(),
            osc_title_group: m.osc_title_group,
            last_polled_cwd: m.last_polled_cwd.clone(),
            osc7_cwd_seen: m.osc7_cwd_seen,
            argv: m.argv.clone(),
            program_shown: m.program_shown.clone(),
            foreground_pid: m.foreground_pid,
            entered_tui: m.entered_tui,
            agent_title: m.agent_title.clone(),
            agent_resume: m.agent_resume.clone(),
            own_command: m.own_command.launched.clone(),
            activity: Some(m.activity.carry()),
            last_user_input_ms: m.last_user_input_ms,
            output_seq,
            snapshot,
            holder,
        }
    }

    /// Stops taking output and snapshots the terminal: the snapshot and the sequence number it is
    /// at. Output after it is left to the holder for the next server.
    fn freeze(&self) -> (Result<Vec<u8>>, u64) {
        let vt = self.vt.lock();
        self.frozen.store(true, Ordering::Release);
        (vt.terminal.encode_snapshot().map_err(|e| anyhow!("{e}")), vt.output_seq)
    }

    /// Lets go of the holder without ending the program: it runs on for the next server.
    fn detach_holder(&self) {
        self.frozen.store(true, Ordering::Release);
        if self.closed.swap(1, Ordering::AcqRel) != 0 {
            return;
        }
        self.vt.lock().subscribers.clear();
        if let Some(h) = self.holder.lock().as_ref() {
            let _ = h.writer.detach();
            #[cfg(unix)]
            h.writer.shutdown();
        }
        *self.pty_writer.lock() = None;
        *self.pty_master.lock() = None;
    }
}

/// What a handoff kept and ended.
#[derive(Debug, Default, Clone, Serialize)]
pub struct HandoffReport {
    /// Terminals whose holders run on for the next server.
    pub kept: usize,
    /// Ended terminals carried as they were (their screens).
    pub ended: usize,
    /// Terminals the server ran itself, which end with it.
    pub direct: usize,
}

impl ServerState {
    /// The registry as the next server should see it (`snapshots`: with each block's screen).
    fn carry(&self, kind: &str) -> Carry {
        let reg = self.registry.read();
        let sessions = reg
            .sessions
            .iter()
            .map(|s| SessionCarry {
                id: s.id.clone(),
                label: s.label.clone(),
                cwd: s.cwd.clone(),
                active_window_id: s.active_window_id.clone(),
                revision: s.revision,
                windows: s
                    .windows
                    .iter()
                    .map(|w| WindowCarry {
                        id: w.id.clone(),
                        label: w.label.clone(),
                        layout: w.layout.clone(),
                        floating: w.floating.clone(),
                        focused_block_id: w.focused_block_id.clone(),
                        zoomed_block_id: w.zoomed_block_id.clone(),
                        muted: w.muted,
                        recent_focus: w.recent_focus.clone(),
                    })
                    .collect(),
            })
            .collect();
        let blocks = if kind == "checkpoint" {
            reg.blocks.values().map(|b| b.carry(0, None)).collect()
        } else {
            Vec::new()
        };
        Carry {
            format: FORMAT,
            kind: kind.to_string(),
            written_at_ms: Utc::now().timestamp_millis(),
            server_pid: std::process::id(),
            server_version: SERVER_VERSION.to_string(),
            sessions,
            blocks,
            app_server_endpoints: self.app_server_endpoints(),
        }
    }

    fn app_server_endpoints(&self) -> Vec<EndpointCarry> {
        self.app_server_if_started()
            .map(|hub| {
                hub.endpoints()
                    .iter()
                    .map(|ep| EndpointCarry {
                        provider: ep.provider().id().to_string(),
                        home: ep.home().map(|h| h.to_string_lossy().into_owned()),
                        port: ep.port(),
                    })
                    .collect()
            })
            .unwrap_or_default()
    }

    /// Rewrites `<runtime>/layout.json` when the registry changed since the last call: what a
    /// server started after a crash rebuilds the layout from. Called every few seconds.
    pub fn write_checkpoint(&self, last: &mut Vec<u8>) {
        let mut carry = self.carry("checkpoint");
        carry.written_at_ms = 0;
        let Ok(compare) = serde_json::to_vec(&carry) else { return };
        if compare == *last {
            return;
        }
        carry.written_at_ms = Utc::now().timestamp_millis();
        let Ok(bytes) = serde_json::to_vec(&carry) else { return };
        if write_atomically(&self.runtime_dir.join(CHECKPOINT_FILE), &bytes).is_ok() {
            *last = compare;
        }
    }

    /// After a real stop: nothing is left to restore.
    pub fn remove_checkpoint(&self) {
        let _ = std::fs::remove_file(self.runtime_dir.join(CHECKPOINT_FILE));
    }

    /// Writes the handoff and detaches from every holder (they and their programs run on for the
    /// next server). Terminals the server started itself are ended by `shutdown_keep_terminals`.
    pub fn hand_off(&self) -> Result<HandoffReport> {
        self.stop_retiring_app_server_endpoints();
        *self.accepting_terminals.write() = false;
        let mut carry = self.carry("handoff");
        let actors: Vec<Arc<BlockActor>> = self.registry.read().blocks.values().cloned().collect();
        let tmp = self.runtime_dir.join(format!("{HANDOFF_DIR}.tmp-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        create_private_dir(&tmp)?;
        let mut report = HandoffReport::default();
        let mut keep = Vec::new();
        let mut dropped = HashSet::new();
        for actor in &actors {
            let live_holder = actor.holder_backed && actor.holder.lock().is_some() && !actor.is_closed();
            let ended = actor.meta.read().exited.is_some();
            if !live_holder && !ended {
                report.direct += 1;
                dropped.insert(actor.id.clone());
                continue;
            }
            // Without its snapshot (it could not be made or saved) the next server replays the
            // holder's buffer instead.
            let (bytes, seq) = actor.freeze();
            let file = format!("{}.ghostsnp", file_stem(&actor.id));
            let saved = bytes.and_then(|b| std::fs::write(tmp.join(&file), &b).with_context(|| format!("snapshot of {}", actor.id)));
            if let Err(err) = &saved {
                warn!(block_id = %actor.id, error = %err, "no snapshot for the handoff");
            }
            let mut block = actor.carry(seq, saved.ok().map(|_| file));
            if live_holder {
                report.kept += 1;
                keep.push(Arc::clone(actor));
            } else {
                block.holder = None;
                report.ended += 1;
            }
            carry.blocks.push(block);
        }
        for session in &mut carry.sessions {
            for window in &mut session.windows {
                for id in &dropped {
                    remove_from_window(window, id);
                }
            }
            session.windows.retain(|w| w.layout.block_ids().iter().any(|b| !b.is_empty()));
        }
        carry.sessions.retain(|s| !s.windows.is_empty());
        let bytes = serde_json::to_vec_pretty(&carry)?;
        std::fs::write(tmp.join(HANDOFF_FILE), bytes)?;
        let dir = self.runtime_dir.join(HANDOFF_DIR);
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::rename(&tmp, &dir)?;
        for actor in keep {
            actor.detach_holder();
        }
        info!(kept = report.kept, ended = report.ended, direct = report.direct, "handed the terminals off");
        Ok(report)
    }

    /// What a stop that keeps the terminals ends: the hosted app-servers, remote links and ssh
    /// tunnels, and the terminals the server started itself. Holder blocks are let go (detached
    /// already by `hand_off`, or now if it failed): their programs always run on.
    pub fn shutdown_keep_terminals(&self) {
        self.stop_retiring_app_server_endpoints();
        let actors: Vec<Arc<BlockActor>> = {
            let mut reg = self.registry.write();
            reg.sessions.clear();
            reg.blocks.drain().map(|(_, v)| v).collect()
        };
        for actor in &actors {
            if actor.holder_backed {
                actor.detach_holder();
            } else {
                actor.close();
            }
        }
        self.shutdown_services(true);
    }

    /// At startup, before anything else: takes over the terminals a previous server left running
    /// in holders, from its handoff when it wrote one, else from its checkpoint and the holders'
    /// metadata. Returns what happened (`server.info.pty_holders.last_start`).
    pub fn restore_terminals(self: &Arc<Self>) -> Value {
        let started = std::time::Instant::now();
        let hello = Hello::current(SERVER_VERSION);
        let found = pty_holder::scan(&self.holders_dir(), &hello, holders::ATTACH_TIMEOUT);
        let mut live: HashMap<String, FoundHolder> = HashMap::new();
        let mut incompatible = Vec::new();
        for holder in found {
            match &holder.link {
                Ok(_) => {
                    live.insert(holder.meta.block_id.clone(), holder);
                }
                Err(err) => {
                    #[cfg(unix)]
                    let too_old = matches!(err, HolderError::TooOld { .. } | HolderError::Refused(_));
                    #[cfg(windows)]
                    let too_old = false;
                    warn!(block_id = %holder.meta.block_id, holder_pid = holder.meta.holder_pid, error = %err, "a holder this server cannot drive; left running");
                    incompatible.push(json!({
                        "block_id": holder.meta.block_id,
                        "holder_pid": holder.meta.holder_pid,
                        "protocol": holder.meta.protocol,
                        "error": err.to_string(),
                        "too_old": too_old,
                    }));
                }
            }
        }
        let handoff_dir = self.runtime_dir.join(HANDOFF_DIR);
        let handoff = load(&handoff_dir.join(HANDOFF_FILE));
        let (source, carry) = match handoff {
            Some(h) => match stale_reason(&h, &live) {
                None => ("handoff", Some(h)),
                Some(why) => {
                    warn!(reason = why, "ignoring the previous server's handoff");
                    ("checkpoint", load(&self.runtime_dir.join(CHECKPOINT_FILE)))
                }
            },
            None => ("checkpoint", load(&self.runtime_dir.join(CHECKPOINT_FILE))),
        };
        let had_carry = carry.is_some();
        let carry = carry.unwrap_or_else(|| Carry {
            format: FORMAT,
            kind: "none".into(),
            written_at_ms: 0,
            server_pid: 0,
            server_version: String::new(),
            sessions: Vec::new(),
            blocks: Vec::new(),
            app_server_endpoints: Vec::new(),
        });
        let from_handoff = source == "handoff";
        let mut counts = Counts::default();
        let mut blocks: HashMap<String, Arc<BlockActor>> = HashMap::new();
        let carried: HashMap<String, BlockCarry> = carry.blocks.iter().map(|b| (b.block_id.clone(), b.clone())).collect();

        // The layout's blocks, each from its holder or, ended, from its snapshot.
        let mut sessions: Vec<SessionRecord> = Vec::new();
        for s in &carry.sessions {
            let mut windows = Vec::new();
            for w in &s.windows {
                let mut window = WindowRecord {
                    id: w.id.clone(),
                    label: w.label.clone(),
                    layout: w.layout.clone(),
                    floating: w.floating.clone(),
                    focused_block_id: w.focused_block_id.clone(),
                    zoomed_block_id: w.zoomed_block_id.clone(),
                    muted: w.muted,
                    recent_focus: w.recent_focus.clone(),
                };
                for id in window.all_block_ids() {
                    let block = carried.get(&id);
                    let restored = match (live.remove(&id), block) {
                        (Some(holder), block) => self.adopt(holder, block, if from_handoff { Some(&handoff_dir) } else { None }, &s.id, &w.id, &mut counts),
                        (None, Some(b)) if from_handoff && b.snapshot.is_some() => {
                            counts.ended += 1;
                            self.restore_ended(b, &handoff_dir)
                        }
                        _ => None,
                    };
                    match restored {
                        Some(actor) => {
                            blocks.insert(id, actor);
                        }
                        None => {
                            counts.dropped += 1;
                            remove_from_record(&mut window, &id);
                        }
                    }
                }
                if has_blocks(&window) {
                    windows.push(window);
                }
            }
            if windows.is_empty() {
                continue;
            }
            let active = s.active_window_id.clone().filter(|a| windows.iter().any(|w| &w.id == a)).or_else(|| windows.first().map(|w| w.id.clone()));
            sessions.push(SessionRecord {
                id: s.id.clone(),
                label: s.label.clone(),
                cwd: s.cwd.clone(),
                active_window_id: active,
                revision: s.revision + 1,
                windows,
            });
        }

        // Holders nothing carried knows (started after the last checkpoint): a tab each, in the
        // session they were started in.
        let mut leftovers: Vec<FoundHolder> = live.into_values().collect();
        leftovers.sort_by_key(|h| h.meta.created_at_ms);
        for holder in leftovers {
            let session_id = holder.meta.extra.get("session_id").and_then(Value::as_str).unwrap_or_default().to_string();
            let session_id = if session_id.is_empty() {
                format!("session:{}", uuid::Uuid::new_v4().to_string().to_uppercase())
            } else {
                session_id
            };
            let window_id = holder
                .meta
                .extra
                .get("window_id")
                .and_then(Value::as_str)
                .filter(|w| !sessions.iter().flat_map(|s| s.windows.iter()).any(|x| x.id == *w))
                .map(String::from)
                .unwrap_or_else(|| format!("window:{}", uuid::Uuid::new_v4().to_string().to_uppercase()));
            let block_id = holder.meta.block_id.clone();
            let cwd = holder.meta.cwd.clone();
            let Some(actor) = self.adopt(holder, None, None, &session_id, &window_id, &mut counts) else { continue };
            blocks.insert(block_id.clone(), actor);
            let window = WindowRecord {
                id: window_id.clone(),
                label: String::new(),
                layout: LayoutNode::Terminal { block_id: block_id.clone() },
                floating: Vec::new(),
                focused_block_id: block_id.clone(),
                zoomed_block_id: None,
                muted: false,
                recent_focus: vec![block_id],
            };
            match sessions.iter_mut().find(|s| s.id == session_id) {
                Some(session) => {
                    session.windows.push(window);
                    session.revision += 1;
                }
                None => {
                    let existing: HashSet<String> = sessions.iter().map(|s| s.label.to_lowercase()).collect();
                    sessions.push(SessionRecord {
                        id: session_id,
                        label: generate_default_session_label(&existing),
                        cwd,
                        active_window_id: Some(window_id),
                        revision: 1,
                        windows: vec![window],
                    });
                }
            }
        }

        let restored_any = !blocks.is_empty();
        {
            let mut reg = self.registry.write();
            reg.sessions.extend(sessions);
            reg.blocks.extend(blocks);
        }
        if let Err(err) = std::fs::remove_dir_all(&handoff_dir) {
            if err.kind() != std::io::ErrorKind::NotFound {
                warn!(error = %err, "could not remove the handoff");
            }
        }
        *self.app_server_carry.lock() = carry
            .app_server_endpoints
            .iter()
            .filter_map(|e| {
                Some(crate::app_server::EndpointKey {
                    provider: crate::app_server::Provider::parse(&e.provider)?,
                    home: e.home.as_ref().map(PathBuf::from),
                })
            })
            .collect();
        let source = if !restored_any && counts.adopted == 0 {
            "fresh"
        } else if from_handoff {
            "handoff"
        } else if had_carry {
            "checkpoint"
        } else {
            "holders"
        };
        let report = json!({
            "source": source,
            "at_ms": Utc::now().timestamp_millis(),
            "adopted": counts.adopted,
            "from_snapshot": counts.from_snapshot,
            "replayed": counts.replayed,
            "ended": counts.ended,
            "dropped": counts.dropped,
            "incompatible": incompatible,
            "took_ms": started.elapsed().as_millis() as u64,
        });
        if source != "fresh" {
            info!(report = %report, "took over the terminals of the previous server");
        }
        *self.last_start.lock() = Some(report.clone());
        report
    }

    /// Takes a running holder's block: from the handoff's snapshot when it matches, else by
    /// replaying the holder's buffer into a fresh terminal.
    fn adopt(
        self: &Arc<Self>,
        holder: FoundHolder,
        block: Option<&BlockCarry>,
        handoff_dir: Option<&Path>,
        session_id: &str,
        window_id: &str,
        counts: &mut Counts,
    ) -> Option<Arc<BlockActor>> {
        let FoundHolder { meta, link, .. } = holder;
        let link = link.ok()?;
        let welcome = link.welcome.clone();
        // A holder this process started before it relaunched in place is still its child.
        #[cfg(unix)]
        fugue_pty::holder::watch_child(welcome.holder_pid);
        let block_id = meta.block_id.clone();
        #[cfg(unix)]
        let size = winsize(&link.master);
        #[cfg(windows)]
        let size = None;
        let (cols, rows) = block
            .map(|b| (b.cols, b.rows))
            .or(size)
            .or_else(|| (meta.cols > 0).then_some((meta.cols, meta.rows)))
            .unwrap_or((80, 24));
        let (cell_width, cell_height) = block.map(|b| (b.cell_width, b.cell_height)).unwrap_or((9, 20));
        let same_holder = block
            .and_then(|b| b.holder.as_ref())
            .is_some_and(|h| h.holder_pid == welcome.holder_pid && h.child_pid == welcome.child_pid);
        // The handoff's screen, when it is this holder's and the holder still has what came after.
        let snapshot = match (handoff_dir, block, same_holder) {
            (Some(dir), Some(b), true) if b.output_seq <= welcome.end_seq => b
                .snapshot
                .as_ref()
                .and_then(|f| std::fs::read(dir.join(f)).ok())
                .and_then(|bytes| HeadlessTerminal::decode_snapshot(&bytes).ok())
                .map(|t| (t, b.output_seq)),
            _ => None,
        };
        let (terminal, output_seq, replay) = match snapshot {
            Some((terminal, seq)) => {
                counts.from_snapshot += 1;
                (terminal, seq, false)
            }
            None => {
                let mut terminal = HeadlessTerminal::new(cols.max(2), rows.max(2), DEFAULT_SCROLLBACK_BYTES).ok()?;
                let _ = terminal.resize(cols.max(2), rows.max(2), cell_width.max(1), cell_height.max(1));
                counts.replayed += 1;
                (terminal, welcome.start_seq, true)
            }
        };
        let now = Utc::now().timestamp_millis();
        let pid = welcome.child_pid;
        let mut meta_out = match block {
            Some(b) => metadata_from_carry(b, session_id, window_id, pid, now),
            None => fresh_metadata(&block_id, session_id, window_id, &meta, pid, cols, rows, now),
        };
        if let Some(size) = size {
            if block.is_none() {
                (meta_out.cols, meta_out.rows) = size;
            }
        }
        let facts = meta_out.process_facts();
        meta_out.feed_activity(vec![Signal::Process(facts)]);
        let vt = VtState { terminal, output_seq, subscribers: HashMap::new() };
        let attach = Attach { link, resume_from: output_seq, catchup_end: welcome.end_seq, replay };
        match BlockActor::assemble(Arc::clone(self), block_id.clone(), meta_out, vt, Backend::Holder(attach)) {
            Ok(actor) => {
                counts.adopted += 1;
                Some(actor)
            }
            Err(err) => {
                warn!(block_id, error = %err, "could not take over a holder");
                None
            }
        }
    }

    /// A block whose program had ended (or ended during the restart with nobody to report how):
    /// its screen from the handoff, no process.
    fn restore_ended(self: &Arc<Self>, b: &BlockCarry, dir: &Path) -> Option<Arc<BlockActor>> {
        let bytes = std::fs::read(dir.join(b.snapshot.as_ref()?)).ok()?;
        let terminal = HeadlessTerminal::decode_snapshot(&bytes).ok()?;
        let now = Utc::now().timestamp_millis();
        let mut meta = metadata_from_carry(b, &b.session_id, &b.window_id, b.pid, now);
        if meta.exited.is_none() {
            let records = meta.statuses.clone();
            meta.exited = Some(LOST_EXIT_CODE);
            meta.feed_activity(vec![Signal::Exit(LOST_EXIT_CODE), Signal::Records(records)]);
        }
        let vt = VtState { terminal, output_seq: b.output_seq, subscribers: HashMap::new() };
        BlockActor::assemble(Arc::clone(self), b.block_id.clone(), meta, vt, Backend::Ended).ok()
    }
}

#[derive(Default)]
struct Counts {
    adopted: usize,
    from_snapshot: usize,
    replayed: usize,
    ended: usize,
    dropped: usize,
}

/// Why a handoff is not to be used, if it is not.
fn stale_reason(h: &Carry, live: &HashMap<String, FoundHolder>) -> Option<&'static str> {
    if h.format != FORMAT || h.kind != "handoff" {
        return Some("unknown format");
    }
    if Utc::now().timestamp_millis() - h.written_at_ms > HANDOFF_MAX_AGE_MS {
        return Some("written too long ago");
    }
    let held: Vec<&HolderRef> = h.blocks.iter().filter_map(|b| b.holder.as_ref()).collect();
    let matching = h
        .blocks
        .iter()
        .filter(|b| {
            b.holder.as_ref().is_some_and(|r| {
                live.get(&b.block_id)
                    .and_then(|f| f.link.as_ref().ok())
                    .is_some_and(|l| l.welcome.holder_pid == r.holder_pid)
            })
        })
        .count();
    if !held.is_empty() && matching == 0 {
        return Some("none of its holders runs any more");
    }
    None
}

fn metadata_from_carry(b: &BlockCarry, session_id: &str, window_id: &str, pid: i32, now: i64) -> BlockMetadata {
    let activity = match b.activity.clone() {
        Some(carry) => ActivityMachine::resume(carry),
        None => ActivityMachine::new(now, true),
    };
    BlockMetadata {
        block_id: b.block_id.clone(),
        window_id: window_id.to_string(),
        session_id: session_id.to_string(),
        title: b.title.clone(),
        label: b.label.clone(),
        program_name: b.program_name.clone(),
        cwd: b.cwd.clone(),
        cols: b.cols.max(2),
        rows: b.rows.max(2),
        cell_width: b.cell_width.max(1),
        cell_height: b.cell_height.max(1),
        pid,
        foreground_group: if b.foreground_group > 0 { b.foreground_group } else { pid },
        starting: false,
        exited: b.exited,
        statuses: b.statuses.clone(),
        osc_title_group: b.osc_title_group,
        last_polled_cwd: b.last_polled_cwd.clone(),
        osc7_cwd_seen: b.osc7_cwd_seen,
        activity,
        activity_watch: Arc::new(super::ActivityWatch::default()),
        argv: b.argv.clone(),
        program_shown: b.program_shown.clone(),
        foreground_pid: if b.foreground_pid > 0 { b.foreground_pid } else { pid },
        entered_tui: b.entered_tui,
        agent_title: b.agent_title.clone(),
        agent_resume: b.agent_resume.clone(),
        own_command: super::own_command_run::OwnRun::carried(b.own_command.clone()),
        last_user_input_ms: b.last_user_input_ms,
        restored_at_ms: None,
    }
}

#[allow(clippy::too_many_arguments)]
fn fresh_metadata(
    block_id: &str,
    session_id: &str,
    window_id: &str,
    meta: &pty_holder::HolderMeta,
    pid: i32,
    cols: u16,
    rows: u16,
    now: i64,
) -> BlockMetadata {
    let program = meta
        .command
        .as_ref()
        .and_then(|c| c.first())
        .and_then(|p| Path::new(p).file_name())
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_else(fugue_pty::default_shell_program_name);
    BlockMetadata {
        block_id: block_id.to_string(),
        window_id: window_id.to_string(),
        session_id: session_id.to_string(),
        title: program.clone(),
        label: meta.extra.get("label").and_then(Value::as_str).map(String::from),
        program_name: program,
        cwd: meta.cwd.clone(),
        cols: cols.max(2),
        rows: rows.max(2),
        cell_width: 9,
        cell_height: 20,
        pid,
        foreground_group: pid,
        starting: false,
        exited: None,
        statuses: BTreeMap::new(),
        osc_title_group: pid,
        last_polled_cwd: String::new(),
        osc7_cwd_seen: false,
        activity: ActivityMachine::new(now, true),
        activity_watch: Arc::new(super::ActivityWatch::default()),
        argv: meta.command.clone().unwrap_or_default(),
        program_shown: String::new(),
        foreground_pid: pid,
        entered_tui: Some(false),
        agent_title: None,
        agent_resume: None,
        own_command: Default::default(),
        last_user_input_ms: None,
        restored_at_ms: None,
    }
}

/// The terminal's size on its master: (cols, rows).
#[cfg(unix)]
fn winsize(master: &std::os::fd::OwnedFd) -> Option<(u16, u16)> {
    use std::os::fd::AsRawFd;
    let mut ws = libc::winsize { ws_row: 0, ws_col: 0, ws_xpixel: 0, ws_ypixel: 0 };
    let rc = unsafe { libc::ioctl(master.as_raw_fd(), libc::TIOCGWINSZ, &mut ws) };
    (rc == 0 && ws.ws_col > 0 && ws.ws_row > 0).then_some((ws.ws_col, ws.ws_row))
}

/// Removes `id` from a window as closing it does: the layout or its floating layer, focus,
/// zoom and focus order follow.
fn remove_from_window(w: &mut WindowCarry, id: &str) {
    let mut record = WindowRecord {
        id: w.id.clone(),
        label: w.label.clone(),
        layout: w.layout.clone(),
        floating: w.floating.clone(),
        focused_block_id: w.focused_block_id.clone(),
        zoomed_block_id: w.zoomed_block_id.clone(),
        muted: w.muted,
        recent_focus: w.recent_focus.clone(),
    };
    remove_from_record(&mut record, id);
    w.layout = record.layout;
    w.floating = record.floating;
    w.focused_block_id = record.focused_block_id;
    w.zoomed_block_id = record.zoomed_block_id;
    w.recent_focus = record.recent_focus;
}

fn remove_from_record(w: &mut WindowRecord, id: &str) {
    let (next, removed) = w.layout.remove_block(id);
    if removed {
        match next {
            Some(layout) => w.layout = layout,
            None if !w.floating.is_empty() => {
                let at = w.floating.iter().position(|l| !l.minimized).unwrap_or(0);
                w.layout = w.floating.remove(at).layout;
            }
            // Nothing left: the window goes (see `has_blocks`).
            None => w.layout = LayoutNode::Terminal { block_id: String::new() },
        }
    } else {
        for layer in &mut w.floating {
            if let (Some(layout), true) = layer.layout.remove_block(id) {
                layer.layout = layout;
            }
        }
        w.floating.retain(|l| !l.layout.contains_block(id));
    }
    let live = w.all_block_ids();
    let live: Vec<String> = live.into_iter().filter(|b| !b.is_empty()).collect();
    if live.is_empty() {
        w.layout = LayoutNode::Terminal { block_id: String::new() };
        w.floating.clear();
    }
    if !live.contains(&w.focused_block_id) {
        w.focused_block_id = live.first().cloned().unwrap_or_default();
    }
    if w.zoomed_block_id.as_deref().is_some_and(|z| !live.contains(&z.to_string())) {
        w.zoomed_block_id = None;
    }
    w.recent_focus.retain(|b| live.contains(b));
}

/// Whether a window still has a block (`remove_from_record` leaves an empty one behind).
fn has_blocks(w: &WindowRecord) -> bool {
    w.all_block_ids().iter().any(|b| !b.is_empty())
}

fn file_stem(block_id: &str) -> String {
    let path = pty_holder::socket_path(Path::new("/"), block_id);
    path.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_else(|| "block".into())
}

fn load(path: &Path) -> Option<Carry> {
    let bytes = std::fs::read(path).ok()?;
    match serde_json::from_slice::<Carry>(&bytes) {
        Ok(c) => Some(c),
        Err(err) => {
            warn!(path = %path.display(), error = %err, "unreadable handoff or checkpoint");
            None
        }
    }
}

fn create_private_dir(dir: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    use std::os::unix::fs::PermissionsExt;
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    Ok(())
}

fn write_atomically(path: &PathBuf, bytes: &[u8]) -> std::io::Result<()> {
    let tmp = path.with_extension(format!("tmp-{}", std::process::id()));
    std::fs::write(&tmp, bytes)?;
    std::fs::rename(&tmp, path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trigger_input_evidence_survives_handoff_and_old_snapshots_still_load() {
        let mut raw = serde_json::json!({
            "block_id":"block:one", "window_id":"window:one", "session_id":"session:one",
            "title":"Terminal", "program_name":"sh", "cwd":"/", "cols":80, "rows":24,
            "cell_width":8, "cell_height":16, "pid":1, "foreground_group":1
        });
        for input in [None, Some(42_i64)] {
            if let Some(at) = input {
                raw["last_user_input_ms"] = at.into();
            }
            let carry: BlockCarry = serde_json::from_value(raw.clone()).unwrap();
            let meta = metadata_from_carry(&carry, &carry.session_id, &carry.window_id, carry.pid, 100);
            assert_eq!(meta.last_user_input_ms, input);
        }
    }
}
