pub(crate) mod cursor;
mod exit;
mod focus;
mod keyboard;
pub mod launch;
mod title;
mod command;
mod restore_agent;
pub(crate) use restore_agent::SavedAgent;
pub use focus::TerminalFocus;
pub use keyboard::OptionKey;
pub(crate) use keyboard::configured_key;
mod mouse;
mod local_input;
mod paste;
#[cfg(test)]
pub(crate) use mouse::MouseLocation;
pub(crate) use mouse::MouseHover;
pub use mouse::MousePress;
mod selection;
pub use selection::{Selection, SelectionAnchor};
mod history;
pub(crate) mod ime;
mod viewport;
mod server_grid;
pub(crate) use server_grid::PresentedGrids;
#[cfg(test)]
mod viewport_tests;
pub use history::History;
mod search;
mod alt_history;
pub(crate) mod transcript;
pub(crate) mod agent_prompt;
pub(crate) mod workspace;
pub(crate) mod remote_attachment;
pub(crate) mod remote_file;
use fugue_protocol::PtySizePayload;
use crate::config::CursorStyle;
use crate::remote::{FugueClient, PtyUpdate};
use crate::theme::FugueTheme;
use alacritty_terminal::event::{Event as TermEvent, EventListener};
use alacritty_terminal::grid::{Dimensions, Scroll};
use alacritty_terminal::index::{Column, Line, Point as TermPoint};
use alacritty_terminal::term::cell::Flags as CellFlags;
use alacritty_terminal::term::{Config as TermConfig, TermMode};
use alacritty_terminal::vte::ansi::{Color as AnsiColor, NamedColor};
mod inline_images;
mod sprites;
mod icons;
mod prompts;
mod queries;
pub(crate) mod notices;
pub(crate) mod alerts;
mod seen;
pub(crate) mod status;
use prompts::Processor;
use alacritty_terminal::vte::ansi::{CursorShape, CursorStyle as VtCursor};
use alacritty_terminal::Term;
use anyhow::Result;
use fugue_pty::{PtyHandle, SpawnRequest};
use gpui::{
    bounds, fill, hsla, point, px, rgb, size, App, Bounds, Element, ElementId,
    GlobalElementId, Hsla, InspectorElementId, LayoutId, Pixels, SharedString,
    StrikethroughStyle, Style, TextRun, UnderlineStyle, Window,
};
pub use search::Search;
use std::collections::HashMap;
use std::io::Read;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
#[cfg(all(windows, feature = "visual-tests"))]
use std::sync::atomic::AtomicUsize;
use std::sync::{Arc, Mutex};
use uuid::Uuid;

#[derive(Clone)]
struct TermEventProxy {
    title: Arc<Mutex<title::Title>>,
    reply_tx: Arc<Mutex<Option<queries::Replies>>>,
    dirty_rev: Arc<AtomicU64>,
}

impl EventListener for TermEventProxy {
    fn send_event(&self, event: TermEvent) {
        match event {
            TermEvent::Title(t) => {
                self.title.lock().unwrap().report(t);
                self.dirty_rev.fetch_add(1, Ordering::Relaxed);
            }
            TermEvent::ResetTitle => {
                self.title.lock().unwrap().report(String::new());
                self.dirty_rev.fetch_add(1, Ordering::Relaxed);
            }
            TermEvent::PtyWrite(_) | TermEvent::TextAreaSizeRequest(_) | TermEvent::ColorRequest(..) => {
                self.with_replies(|replies| replies.event(event));
            }
            TermEvent::Wakeup => {
                self.dirty_rev.fetch_add(1, Ordering::Relaxed);
            }
            _ => {}
        }
    }
}

// Measure in logical points, then report the backing pixels of one cell.
// Zoom and split springs transform the drawing, never the PTY cell metrics.
fn measured_grid(cols: f32, rows: f32, cell: (f32, f32), scale: f32) -> PtySizePayload {
    PtySizePayload {
        // The VT engine and Fugue server both require at least two cells per axis.
        cols: (cols.floor() as u16).max(2),
        rows: (rows.floor() as u16).max(2),
        cell_width: ((cell.0 * scale).round() as u32).max(1),
        cell_height: ((cell.1 * scale).round() as u32).max(1),
    }
}

#[cfg(any(test, feature = "visual-tests"))]
fn test_grid(cols: u16, rows: u16) -> PtySizePayload {
    measured_grid(cols.into(), rows.into(), (9., 20.), 1.)
}

struct TermSize {
    cols: usize,
    rows: usize,
}

impl Dimensions for TermSize {
    fn total_lines(&self) -> usize {
        self.rows
    }
    fn screen_lines(&self) -> usize {
        self.rows
    }
    fn columns(&self) -> usize {
        self.cols
    }
}

fn terminal_config() -> TermConfig {
    // DECSCUSR has no hollow-block request. Reserve it for the user's default
    // so mirrored panes can have distinct preferences without mutating the PTY.
    TermConfig {
        default_cursor_style: VtCursor {
            shape: CursorShape::HollowBlock,
            blinking: true,
        },
        ..TermConfig::default()
    }
}

fn resolved_cursor(vt: VtCursor, preferred: CursorStyle, force: bool) -> CursorStyle {
    if force {
        return preferred;
    }
    match vt.shape {
        CursorShape::Block => CursorStyle::Block,
        CursorShape::Beam => CursorStyle::Bar,
        CursorShape::Underline => CursorStyle::Underline,
        _ => preferred,
    }
}

struct TermInner {
    // Match coordinates belong to a specific grid, including its reflow
    // and primary/alternate screen. Stream revisions can repeat on rejoin.
    screen_id: Uuid,
    // History rows have no grid coordinates. A reflow can retain their
    // selection, while a replacement screen must drop it.
    document_id: Uuid,
    focused_views: usize,
    history_capacity: usize,
    alt_history: alt_history::Recorder,
    sizes: server_grid::Sizes,
    readers: viewport::Readers,
    term: Term<TermEventProxy>,
    processor: Processor,
    cols: u16,
    rows: u16,
}

impl TermInner {
    fn replace_screen(&mut self) {
        self.screen_id = Uuid::new_v4();
        self.document_id = self.screen_id;
    }

    fn resize_grid(&mut self, cols: u16, rows: u16) -> bool {
        if self.cols == cols && self.rows == rows {
            false
        } else {
            self.screen_id = Uuid::new_v4();
            self.cols = cols;
            self.rows = rows;
            self.resize_viewports(TermSize {
                cols: cols as usize,
                rows: rows as usize,
            });
            true
        }
    }
}

enum Backend {
    Local {
        writer: Arc<local_input::LocalInput>,
        master: Arc<Mutex<Box<dyn portable_pty::MasterPty + Send>>>,
        child: Arc<Mutex<Box<dyn portable_pty::Child + Send + Sync>>>,
    },
    Server {
        client: Arc<FugueClient>,
        block_id: String,
        stream_id: u32,
    },
}

pub struct TerminalPane {
    pub id: Uuid,
    pub block_id: Option<String>,
    pub activity: Arc<Mutex<Option<fugue_protocol::BlockActivity>>>,
    // None until the first snapshot or live BlockMeta, including an empty set.
    pub reports: Arc<Mutex<Option<crate::remote::Reports>>>,
    pub label: Arc<Mutex<Option<String>>>,
    pub remote_host_name: Option<String>,
    homes: crate::remote::home_dirs::HomeDirs,
    pub cwd: Arc<Mutex<String>>,
    title: Arc<Mutex<title::Title>>,
    pub program_name: Arc<Mutex<String>>,
    pub(crate) exit: Arc<exit::ExitState>,
    pub dirty_rev: Arc<AtomicU64>,
    pub(crate) local_status: Option<Arc<status::Local>>,
    pub(crate) alerts: Arc<alerts::Alerts>,
    pub(crate) notices: Arc<notices::Inbox>,
    input_epoch: Arc<AtomicU64>,
    cursor_activity: Mutex<crate::cursor_effect::Activity>,
    inner: Arc<Mutex<TermInner>>,
    backend: Arc<Mutex<Option<Backend>>>,
    // Mirrors share the PTY but their measured grid sizes are independent.
    view_grid: Mutex<Option<PtySizePayload>>,
    held_keys: Mutex<HashMap<String, keyboard::Held>>,
    wheel: Mutex<history::Wheel>,
    /// Inclusive (column, row) coordinates from the start of the retained grid.
    pub selection: Arc<Mutex<Option<Selection>>>,
}

// A progress or label update keeps the start of the current phase. The view
// uses this local copy of the report timestamp as the age origin.
fn replace_reports(current: &mut Option<crate::remote::Reports>, mut incoming: crate::remote::Reports) -> bool {
    if let Some(previous) = current {
        for (id, report) in &mut incoming {
            if let Some(old) = previous.get(id).filter(|r| r.state == report.state) {
                report.updated_at_ms = old.updated_at_ms;
                // Metadata may have been queued before block.mark_seen.
                // The protocol makes seen sticky until a state change.
                report.seen |= old.seen;
            }
        }
        if *previous == incoming {
            return false;
        }
    }
    *current = Some(incoming);
    true
}

#[test]
fn report_age_changes_only_on_phase_change_or_reappearance() {
    let report = |state, progress, updated_at_ms| std::collections::BTreeMap::from([
        ("task".into(), fugue_protocol::ProgramStatusRecord {
            id: "task".into(), state, progress, updated_at_ms, title: "job".into(), app: String::new(),
            message: String::new(), kind: 0, seen: false
        }),
    ]);
    let mut current = Some(report(1, 15, 100));
    assert!(replace_reports(&mut current, report(1, 30, 200)));
    assert_eq!(current.as_ref().unwrap()["task"].updated_at_ms, 100);
    assert!(!replace_reports(&mut current, report(1, 30, 300)));
    assert!(replace_reports(&mut current, report(2, 100, 400)));
    assert_eq!(current.as_ref().unwrap()["task"].updated_at_ms, 400);
    current.as_mut().unwrap().get_mut("task").unwrap().seen = true;
    assert!(!replace_reports(&mut current, report(2, 100, 450)));
    assert!(current.as_ref().unwrap()["task"].seen);
    assert!(replace_reports(&mut current, Default::default()));
    assert!(replace_reports(&mut current, report(2, 100, 500)));
    assert_eq!(current.as_ref().unwrap()["task"].updated_at_ms, 500);
}

impl TerminalPane {
    pub fn spawn_local(cwd: Option<String>, cols: u16, rows: u16) -> Result<Arc<Self>> {
        Self::spawn_command(cwd, cols, rows, launch::configured(true)?)
    }

    pub(crate) fn spawn_command(cwd: Option<String>, cols: u16, rows: u16, command: Option<Vec<String>>) -> Result<Arc<Self>> {
        let cols = cols.max(20);
        let rows = rows.max(5);
        let resolved_cwd = cwd
            .map(PathBuf::from)
            .filter(|p| p.is_dir())
            .or_else(dirs::home_dir)
            .unwrap_or_else(|| PathBuf::from("."));
        let cwd_str = resolved_cwd.to_string_lossy().to_string();

        let title = Arc::new(Mutex::new(title::Title::default()));
        let dirty_rev = Arc::new(AtomicU64::new(1));
        let reply_tx: Arc<Mutex<Option<queries::Replies>>> =
            Arc::new(Mutex::new(None));

        let proxy = TermEventProxy {
            title: title.clone(),
            reply_tx: reply_tx.clone(),
            dirty_rev: dirty_rev.clone(),
        };
        let alerts=Arc::new(alerts::Alerts::default());
        let local_status=Arc::new(status::Local::new(proxy.clone(),alerts.clone()));
        let term = Term::new(
            terminal_config(),
            &TermSize {
                cols: cols as usize,
                rows: rows as usize,
            },
            proxy.clone(),
        );
        let notices=Arc::new(notices::Inbox::default());
        let mut processor=Processor::new();
        processor.reply = Some(proxy);
        processor.inbox=Some(notices.clone());
        processor.local=Some(local_status.clone());
        let inner = Arc::new(Mutex::new(TermInner {
            screen_id: Uuid::new_v4(),
            document_id: Uuid::new_v4(),
            focused_views: 0,
            history_capacity: 0,
            alt_history: Default::default(),
            sizes: Default::default(),
            readers: Default::default(),
            term,
            processor,
            cols,
            rows,
        }));

        let default_prog = command
            .as_ref()
            .and_then(|args| std::path::Path::new(&args[0]).file_stem()?.to_str())
            .map(str::to_string)
            .unwrap_or_else(fugue_pty::default_shell_program_name);
        let pty = PtyHandle::spawn(SpawnRequest {
            shell: None,
            command,
            cwd: resolved_cwd,
            cols,
            rows,
            cell_width: 9,
            cell_height: 20,
            env: HashMap::new(),
            shell_integration_dir: None,
        })?;

        let pid = pty.pid;
        title.lock().unwrap().foreground(&default_prog, pid);
        let writer = local_input::LocalInput::start(pty.writer)?;
        let master = Arc::new(Mutex::new(pty.master));
        let child = Arc::new(Mutex::new(pty.child));
        let mut reader = pty.reader;

        {
            let writer_cb = Arc::downgrade(&writer);
            let prefs = crate::config::FuguePreferences::load();
            let size = PtySizePayload { cols, rows, cell_width: 9, cell_height: 20 };
            *reply_tx.lock().unwrap() = Some(queries::Replies::new(size, prefs.selected_theme(prefs.dark_mode), move |bytes| {
                if let Some(writer) = writer_cb.upgrade() {
                    writer.send(bytes);
                }
            }));
        }

        let exited = Arc::new(exit::ExitState::default());
        let inner_r = inner.clone();
        let dirty_r = dirty_rev.clone();
        let exited_r = exited.clone();
        let cwd = Arc::new(Mutex::new(cwd_str));
        let cwd_r = cwd.clone();
        std::thread::Builder::new()
            .name("fugue-pty-read".into())
            .spawn(move || {
                let mut buf = [0u8; 8192];
                let mut directory = crate::shell_directory::ShellDirectory::default();
                loop {
                    match reader.read(&mut buf) {
                        Ok(0) | Err(_) => {
                            if exited_r.eof() {
                                dirty_r.fetch_add(1, Ordering::Relaxed);
                            }
                            break;
                        }
                        Ok(n) => {
                            if let Some(path) = directory.feed(&buf[..n]) {
                                *cwd_r.lock().unwrap() = path;
                            }
                            if let Ok(mut guard) = inner_r.lock() {
                                let TermInner {
                                    term, processor, ..
                                } = &mut *guard;
                                processor.advance(term, &buf[..n]);
                                guard.output_applied();
                            }
                            dirty_r.fetch_add(1, Ordering::Relaxed);
                        }
                    }
                }
            })?;

        let pane = Arc::new(Self {
            id: Uuid::new_v4(),
            block_id: None,
            reports: Default::default(),
            activity: Arc::new(Mutex::new(None)),
            label: Arc::new(Mutex::new(None)),
            remote_host_name: None,
            homes: crate::remote::home_dirs::HomeDirs::local(),
            cwd,
            title,
            program_name: Arc::new(Mutex::new(default_prog)),
            exit: exited,
            dirty_rev,
            inner,
            backend: Arc::new(Mutex::new(Some(Backend::Local {
                writer,
                master,
                child,
            }))),
            view_grid: Default::default(),
            held_keys: Default::default(),
            wheel: Default::default(),
            local_status: Some(local_status),
            alerts,
            notices,
            input_epoch: Default::default(),
            cursor_activity: Default::default(),
            selection: Default::default(),
        });
        pane.watch_program(Some(pid));
        Ok(pane)
    }

    pub(crate) fn stream_connected(&self) -> bool {
        self.backend.lock().is_ok_and(|backend| matches!(
            backend.as_ref(), Some(Backend::Server { client, .. }) if client.is_connected()
        ))
    }

    pub(crate) fn await_server_screen(&self, deadline: std::time::Instant) -> bool {
        let (client, stream) = {
            let backend = self.backend.lock().unwrap();
            let Some(Backend::Server { client, stream_id, .. }) = backend.as_ref() else {
                return false;
            };
            (client.clone(), *stream_id)
        };
        client.await_screen(stream, deadline)
    }

    pub fn attach_server_block(
        client: Arc<FugueClient>,
        block: &fugue_protocol::BlockSnapshot,
    ) -> Result<Arc<Self>> {
        let block_id = block.block_id.clone();
        let cols = block.cols.max(2);
        let rows = block.rows.max(2);
        // Install the snapshot before subscribing. A newer label, agent title
        // or process report can arrive before subscribe_block returns.
        let managed = client.supports_agent_meta();
        let (initial, conversation) = title::server_identity(
            managed, &block.program_name, block.agent.as_deref(), block.agent_title.clone(),
        );
        let mut state = title::Title::initial(initial, String::new());
        state.set_agent(managed,block.agent.as_deref());
        state.set_own_account(block.own_account);
        state.set_command(block.agent_command.as_ref());
        state.server_update(initial, false, block.foreground_group, &block.title, conversation);
        let title = Arc::new(Mutex::new(state));
        let cwd = Arc::new(Mutex::new(block.cwd.clone()));
        let label = Arc::new(Mutex::new(block.label.clone()));
        let program_name = Arc::new(Mutex::new(initial.to_owned()));
        let exited = Arc::new(exit::ExitState::new(block.exited));
        let dirty_rev = Arc::new(AtomicU64::new(1));
        // The server's emulator already answers DSR, device attributes and
        // size requests. Sending a second reply here inserts phantom keystrokes.
        let proxy = TermEventProxy {
            title: title.clone(),
            reply_tx: Arc::new(Mutex::new(None)),
            dirty_rev: dirty_rev.clone(),
        };
        let term = Term::new(
            terminal_config(),
            &TermSize {
                cols: cols as usize,
                rows: rows as usize,
            },
            proxy.clone(),
        );
        let mut processor = Processor::new();
        processor.images.metrics(PtySizePayload {
            cols, rows, cell_width: block.cell_width, cell_height: block.cell_height,
        });
        let inner = Arc::new(Mutex::new(TermInner {
            screen_id: Uuid::new_v4(),
            document_id: Uuid::new_v4(),
            focused_views: 0,
            history_capacity: 0,
            alt_history: Default::default(),
            sizes: Default::default(),
            readers: Default::default(),
            term,
            processor,
            cols,
            rows,
        }));

        // One subscription owns the snapshot and all following updates.
        // A separate block.capture RPC would lose writes in between.
        let inner_cb = inner.clone();
        let selection = Arc::new(Mutex::new(None));
        let selection_cb = selection.clone();
        let dirty_cb = dirty_rev.clone();
        let reports = Arc::new(Mutex::new(Some(block.statuses.clone())));
        let reports_cb = reports.clone();
        let title_cb = title.clone();
        let cwd_cb = cwd.clone();
        let local_host = client.host_id.is_none();
        let label_cb = label.clone();
        let program_cb = program_name.clone();
        let exited_cb = exited.clone();
        let stream_id = client.subscribe_block(
            &block_id,
            Box::new(move |update| {
                if let PtyUpdate::Metadata(meta) = update {
                    // Never hold the emulator lock while publishing header data.
                    let mut changed = replace_reports(&mut reports_cb.lock().unwrap(), meta.statuses);
                    {
                        let mut label = label_cb.lock().unwrap();
                        if *label != meta.label {
                            *label = meta.label;
                            changed = true;
                        }
                    }
                    if !meta.cwd.is_empty() {
                        let mut cwd = cwd_cb.lock().unwrap();
                        // PowerShell's OSC 7 spells the same local folder with
                        // slashes while the process snapshot uses backslashes.
                        if *cwd != meta.cwd && !(local_host &&
                            std::path::Path::new(&*cwd) == std::path::Path::new(&meta.cwd)) {
                            *cwd = meta.cwd;
                            changed = true;
                        }
                    }
                    let actual_title = meta.agent_title.clone();
                    let (name, conversation) = title::server_identity(
                        managed, &meta.program_name, meta.agent.as_deref(), meta.agent_title,
                    );
                    let (program, switched) = {
                        let mut current = program_cb.lock().unwrap();
                        let switched = !name.is_empty() && *current != name;
                        if switched {
                            *current = name.to_owned();
                        }
                        (current.clone(), switched)
                    };
                    changed |= switched;
                    {
                        let mut title = title_cb.lock().unwrap();
                        title.streaming = true;
                        changed |= title.set_agent(managed,meta.agent.as_deref());
                        changed |= title.set_own_account(meta.own_account);
                        changed |= title.set_command(meta.agent_command.as_ref());
                        if managed {
                            let before = title.restore.title().map(str::to_owned);
                            title.restore.report(&meta.program_name, meta.agent.as_deref(),
                                meta.agent_resume_id.as_deref(), actual_title.as_deref());
                            changed |= before.as_deref() != title.restore.title();
                        }
                        changed |= title.server_update(&program, switched, meta.foreground_group,
                            &meta.title, conversation);
                    }
                    if meta.exited.is_some_and(|code| exited_cb.record(code)) {
                        changed = true;
                    }
                    if changed {
                        dirty_cb.fetch_add(1, Ordering::Relaxed);
                    }
                    return;
                }
                let Ok(mut guard) = inner_cb.lock() else {
                    return;
                };
                match update {
                    PtyUpdate::Metadata(_) => unreachable!(),
                    PtyUpdate::Snapshot { cols, rows, bytes, tail, prompts, graphics } => {
                        let (cols, rows) = (cols.max(2), rows.max(2));
                        let mut config = terminal_config();
                        if guard.history_capacity > 0 {
                            config.scrolling_history = guard.history_capacity;
                        }
                        let mut term = Term::new(
                            config,
                            &TermSize {
                                cols: cols as usize,
                                rows: rows as usize,
                            },
                            proxy.clone(),
                        );
                        let mut processor = Processor::new();
                        processor.images.cell = guard.processor.images.cell;
                        processor.advance(&mut term, bytes);
                        processor.restore_prompts(&mut term, prompts);
                        if let Some(graphics) = graphics {
                            processor.images.restore(&term, graphics);
                        }
                        guard.sizes.snapshot((cols, rows));
                        guard.clear_readers();
                        guard.term = term;
                        guard.processor = processor;
                        guard.cols = cols;
                        guard.rows = rows;
                        guard.finish_snapshot(tail);
                        *selection_cb.lock().unwrap() = None;
                    }
                    PtyUpdate::Output(bytes) => {
                        let TermInner {
                            term, processor, ..
                        } = &mut *guard;
                        processor.advance(term, bytes);
                        guard.output_applied();
                    }
                    PtyUpdate::Resize(mut size) => {
                        size.cols = size.cols.max(2);
                        size.rows = size.rows.max(2);
                        guard.processor.images.metrics(size);
                        guard.sizes.reported(size);
                        guard.resize_grid(size.cols, size.rows);
                    }
                }
                dirty_cb.fetch_add(1, Ordering::Relaxed);
            }),
        )?;

        let pane_uuid = block_id
            .strip_prefix("block:")
            .and_then(|s| Uuid::parse_str(s).ok())
            .unwrap_or_else(Uuid::new_v4);

        let pane = Arc::new(Self {
            id: pane_uuid,
            block_id: Some(block_id.clone()),
            reports,
            activity: Arc::new(Mutex::new(block.activity.clone())),
            label,
            remote_host_name: client.host_name.clone(),
            homes: client.homes.clone(),
            cwd,
            title,
            program_name,
            exit: exited,
            dirty_rev,
            inner,
            backend: Arc::new(Mutex::new(Some(Backend::Server {
                client,
                block_id,
                stream_id,
            }))),
            view_grid: Default::default(),
            held_keys: Default::default(),
            wheel: Default::default(),
            local_status: None,
            alerts: Default::default(),
            notices: Default::default(),
            input_epoch: Default::default(),
            cursor_activity: Default::default(),
            selection,
        });
        pane.watch_program(None);
        Ok(pane)
    }

    /// One PTY stream and emulator, with per-window scrollback and selection.
    pub fn mirror(&self) -> Arc<Self> {
        Arc::new(Self {
            id: self.id,
            block_id: self.block_id.clone(),
            reports: self.reports.clone(),
            activity: self.activity.clone(),
            label: self.label.clone(),
            remote_host_name: self.remote_host_name.clone(),
            homes: self.homes.clone(),
            cwd: self.cwd.clone(),
            title: self.title.clone(),
            program_name: self.program_name.clone(),
            exit: self.exit.clone(),
            dirty_rev: self.dirty_rev.clone(),
            inner: self.inner.clone(),
            backend: self.backend.clone(),
            view_grid: Default::default(),
            held_keys: Default::default(),
            wheel: Default::default(),
            local_status: self.local_status.clone(),
            alerts: self.alerts.clone(),
            notices: self.notices.clone(),
            input_epoch: self.input_epoch.clone(),
            cursor_activity: Default::default(),
            selection: Default::default(),
        })
    }

    /// Keep the grid available for a short exit animation without holding
    /// a live PTY subscription (including the last local child process).
    pub(crate) fn presentation_view(&self) -> Arc<Self> {
        let mut view = self.mirror();
        let copy = Arc::get_mut(&mut view).unwrap();
        copy.backend = Default::default();
        copy.selection = self.selection.clone();
        view
    }

    pub fn shares_terminal(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.inner, &other.inner)
    }

    pub fn unseen(&self) -> bool {
        if self.exit.finished() { return false; }
        self.activity
            .lock()
            .unwrap()
            .as_ref()
            .is_some_and(|a| a.phase.is_attention() && !a.seen)
    }

    pub fn activity_phase(&self) -> Option<fugue_protocol::Phase> {
        self.activity
            .lock()
            .unwrap()
            .as_ref()
            .map(|a| a.phase)
            .filter(|phase| *phase != fugue_protocol::Phase::Idle)
    }

    pub fn short_cwd(&self) -> String {
        self.homes.display(&self.cwd.lock().unwrap())
    }

    pub fn write_input(&self, data: &[u8]) -> bool {
        let sent = self.write_input_if_current(data, None);
        // TerminalInputController returns to the live cursor on a physical
        // key or text commit, independently of the queue's acceptance.
        if !sent && !data.is_empty() {
            self.return_to_bottom();
            self.dirty_rev.fetch_add(1, Ordering::Relaxed);
        }
        sent
    }

    // Like TerminalPane.send, never record rejected bytes as user input.
    // The server and ConPTY share the same per-write limit.
    pub(crate) fn write_input_if_current(&self, data: &[u8], expected: Option<u64>) -> bool {
        let stale = || expected.is_some_and(|epoch| self.input_epoch() != epoch);
        if data.is_empty() || data.len() > local_input::MAX_INPUT || self.exit.finished() || stale() {
            return false;
        }
        self.claim_server_grid();
        {
            // A mirror can type between the initial check and the write.
            // Serialize the final check and epoch advance with its enqueue.
            let Ok(backend) = self.backend.lock() else { return false };
            if stale() || self.exit.finished() || !self.send_locked(backend.as_ref(), data) {
                return false;
            }
            self.input_epoch.fetch_add(1, Ordering::Relaxed);
        }
        // Viewport work can take the VT lock. Release the backend first.
        self.cursor_activity.lock().unwrap().note_input();
        self.resume_live_view();
        true
    }

    pub(crate) fn input_epoch(&self) -> u64 {
        self.input_epoch.load(Ordering::Relaxed)
    }

    pub(crate) fn note_prompt_submission(&self) {
        self.claim_server_grid();
        self.after_input();
    }

    // A ConPTY resize, cursor report or empty attachment snapshot can
    // precede PowerShell's first prompt. Look for printed cells on the
    // cursor line, independent of the viewport or the focused window.
    pub(crate) fn has_prompt_text(&self) -> bool {
        let Ok(inner) = self.inner.try_lock() else { return false };
        let grid = inner.term.grid();
        let point = grid.cursor.point;
        (0..point.column.0).any(|col| {
            let ch = grid[TermPoint::new(point.line, Column(col))].c;
            !ch.is_whitespace() && ch != '\0'
        })
    }

    // Use the live grid even when another view has scrolled into history.
    // Never hold up a key waiting for the PTY reader, or retain its text.
    pub(crate) fn clear_screen(&self, require_command: bool) -> Option<crate::session_clear::Screen> {
        use std::hash::{Hash, Hasher};
        let inner = self.inner.try_lock().ok()?;
        let grid = inner.term.grid();
        let row = |line| (0..inner.cols as usize)
            .map(|col| grid[TermPoint::new(line, Column(col))].c)
            .filter(|c| *c != '\0').collect::<String>();
        let command = crate::session_clear::command(&row(grid.cursor.point.line));
        if require_command && !command { return None; }
        let mut screen = crate::session_clear::Screen {
            command, rejected: false, rows: 0, first: 0, banners: 0,
        };
        for i in 0..inner.rows as i32 {
            let text = row(Line(i));
            let text = text.trim();
            if text.is_empty() { continue; }
            if screen.rows == 0 {
                let mut hash = std::collections::hash_map::DefaultHasher::new();
                text.hash(&mut hash);
                screen.first = hash.finish();
            }
            screen.rows += 1;
            let lower = text.to_lowercase();
            screen.rejected |= ["unknown command", "unknown slash command", "unrecognized command",
                "unrecognized slash command", "invalid command", "未知命令", "无法识别的命令"]
                .iter().any(|error| lower.contains(error));
            if ["conversation cleared", "context cleared", "new session started",
                "new conversation started", "session cleared", "已清空对话", "已开启新会话"]
                .iter().any(|banner| lower.contains(banner)) {
                screen.banners += 1;
            }
        }
        Some(screen)
    }

    fn note_user_input(&self) {
        self.input_epoch.fetch_add(1, Ordering::Relaxed);
        self.cursor_activity.lock().unwrap().note_input();
    }

    fn after_input(&self) {
        self.note_user_input();
        self.resume_live_view();
    }

    fn resume_live_view(&self) {
        self.alerts.user_input();
        if let Some(status) = &self.local_status { status.acknowledge(); }
        self.return_to_bottom();
    }

    fn return_to_bottom(&self) {
        self.reset_wheel();
        *self.selection.lock().unwrap() = None;
        if let Ok(mut guard) = self.inner.lock() {
            guard.scroll_view(&self.selection, 0);
        }
    }
    pub fn accepts_input(&self) -> bool {
        !self.exit.finished()
            && self.backend.lock().is_ok_and(|guard| match guard.as_ref() {
                Some(Backend::Local { writer, .. }) => writer.is_open(),
                Some(Backend::Server { client, .. }) => client.is_connected(),
                None => false,
            })
    }
    fn send_bytes(&self, data: &[u8]) -> bool {
        if data.is_empty() || self.exit.finished() {
            return false;
        }
        let Ok(guard) = self.backend.lock() else {
            return false;
        };
        self.send_locked(guard.as_ref(), data)
    }

    fn send_locked(&self, backend: Option<&Backend>, data: &[u8]) -> bool {
        let sent = match backend {
            Some(Backend::Local { writer, .. }) => writer.send(data),
            Some(Backend::Server {
                client, stream_id, ..
            }) => client.send_pty_input(*stream_id, data),
            None => false,
        };
        if sent {
            self.dirty_rev.fetch_add(1, Ordering::Relaxed);
        }
        sent
    }

    #[cfg(any(test, feature = "visual-tests"))]
    pub fn resize(&self, cols: u16, rows: u16) {
        self.resize_measured(test_grid(cols, rows), false);
    }

    fn resize_measured(&self, size: PtySizePayload, revealed: bool) {
        if self.block_id.is_some() {
            self.request_server_grid(Some(size), revealed);
            return;
        }
        let PtySizePayload { cols, rows, cell_width, cell_height } = size;
        let mut inner = self.inner.lock().unwrap();
        inner.processor.images.metrics(size);
        let reflow = inner.resize_grid(cols, rows);
        if !inner.sizes.local_changed(size) && !reflow {
            return;
        }
        if let Some(proxy) = &inner.processor.reply {
            proxy.with_replies(|reply| reply.resize(size));
        }
        drop(inner);
        if reflow {
            self.cursor_activity
                .lock()
                .unwrap()
                .settle(std::time::Duration::from_millis(300));
        }
        if let Ok(guard) = self.backend.lock() {
            match guard.as_ref() {
                Some(Backend::Local { master, .. }) => {
                    if let Ok(m) = master.lock() {
                        let _ = m.resize(portable_pty::PtySize {
                            rows,
                            cols,
                            pixel_width: cols.saturating_mul(cell_width.min(u16::MAX.into()) as u16),
                            pixel_height: rows.saturating_mul(cell_height.min(u16::MAX.into()) as u16),
                        });
                    }
                }
                _ => {}
            }
        }
        self.dirty_rev.fetch_add(1, Ordering::Relaxed);
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub fn fixture_editor(&self) {
        let mut guard = self.inner.lock().unwrap();
        let TermInner {
            term, processor, ..
        } = &mut *guard;
        processor.advance(term,b"\x1b[?1049h\x1b[48;2;28;54;92m\x1b[2J\x1b[H\x1b[97m  Editor   /   workspace.rs\r\n\r\n  fn main() {}\x1b[?25l");
        self.dirty_rev.fetch_add(1, Ordering::Relaxed);
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub fn fixture_grid_update(&self, changed: bool) {
        let mut guard = self.inner.lock().unwrap();
        let TermInner {
            term, processor, ..
        } = &mut *guard;
        let text = if changed {
            "\x1b[4;3H\x1b[0;1;38;2;226;70;35mGrid 终端\r\n\x1b[0;4m  redrawn    \x1b[0m"
        } else {
            "\x1b[4;3H\x1b[0;4;38;2;75;125;247mGrid 终端\r\n\x1b[0;3m  original   \x1b[0m"
        };
        processor.advance(term, text.as_bytes());
        // The same characters and ink in both frames isolate font changes.
        let mixed: &[u8] = if changed {
            b"\x1b[6;1HStyle \x1b[1mBold! \x1b[22;3mSlant \x1b[0m"
        } else {
            b"\x1b[6;1HStyle Bold! Slant "
        };
        processor.advance(term, mixed);
        self.dirty_rev.fetch_add(1, Ordering::Relaxed);
    }

    pub fn reset_terminal(&self) {
        self.reset_wheel();
        use alacritty_terminal::vte::ansi::Handler;
        let mut guard = self.inner.lock().unwrap();
        self.clear_held_keys();
        guard.processor.reset();
        if let Some(status)=&self.local_status{status.reset();}
        guard.term.reset_state();
        guard.replace_screen();
        guard.alt_history = Default::default();
        *self.selection.lock().unwrap() = None;
        guard.clear_readers();
        self.dirty_rev.fetch_add(1, Ordering::Relaxed);
    }

    pub fn clear_terminal(&self) {
        self.write_input(b"\x0c");
    }

    pub(crate) fn mouse_tracking(&self) -> bool {
        self.inner.lock().unwrap().term.mode().intersects(TermMode::MOUSE_MODE)
    }

    pub fn link_at(&self, (col, row): (usize, usize)) -> Option<String> {
        let guard = self.inner.lock().unwrap();
        let grid = guard.term.grid();
        let cols = guard.cols as usize;
        // Smooth scrolling exposes a partial row below the normal viewport.
        // It is addressable only while there is an actual overscan row.
        let rows = guard.rows as usize;
        if col >= cols || row > rows || (row == rows && self.history_locked(&guard).fraction <= 0.) {
            return None;
        }
        let offset = self.view_offset(&guard) as i32;
        let y = row as i32 - offset;
        let cell = |x, y| &grid[TermPoint::new(Line(y), Column(x))];
        // Both halves of a full-width glyph address the same grapheme.
        let col = if col > 0 && cell(col, y).flags.contains(CellFlags::WIDE_CHAR_SPACER) {
            col - 1
        } else {
            col
        };
        if let Some(link) = cell(col, y).hyperlink() {
            return Some(link.uri().to_owned());
        }
        let mut first = y;
        let mut last = y;
        while first > -(grid.history_size() as i32)
            && y - first < 32
            && cell(cols - 1, first - 1)
                .flags
                .contains(CellFlags::WRAPLINE)
        {
            first -= 1
        }
        while last + 1 < guard.rows as i32
            && last - y < 32
            && cell(cols - 1, last).flags.contains(CellFlags::WRAPLINE)
        {
            last += 1
        }
        let mut text = String::new();
        let mut offset = 0;
        for line in first..=last {
            for x in 0..cols {
                let c = cell(x, line);
                if line == y && x == col {
                    offset = text.len()
                }
                if c.flags
                    .intersects(CellFlags::WIDE_CHAR_SPACER | CellFlags::LEADING_WIDE_CHAR_SPACER)
                {
                    continue;
                }
                text.push(c.c);
                if let Some(extra) = c.zerowidth() {
                    text.extend(extra);
                }
            }
        }
        link_in_text(&text, offset)
    }

    pub fn detach(&self) {
        if let Some(backend) = self.backend.lock().unwrap().take() {
            match backend {
                Backend::Server {
                    client, stream_id, ..
                } => {
                    client.unsubscribe_block(stream_id);
                }
                Backend::Local { child, .. } => {
                    if let Ok(mut c) = child.lock() {
                        let _ = c.kill();
                    }
                }
            }
        }
    }

    pub fn close_and_destroy(&self) {
        if let Some(backend) = self.backend.lock().unwrap().take() {
            match backend {
                Backend::Server {
                    client,
                    block_id,
                    stream_id,
                    ..
                } => {
                    client.unsubscribe_block(stream_id);
                    client.close_block(&block_id);
                }
                Backend::Local { child, .. } => {
                    if let Ok(mut c) = child.lock() {
                        let _ = c.kill();
                    }
                }
            }
        }
    }

    pub fn snapshot_lines(
        &self,
        theme: &FugueTheme,
        options: crate::terminal_colors::TerminalColors,
    ) -> (
        Vec<RenderedRow>,
        (usize, usize),
        Option<cursor::Frame>,
        usize,
        usize,
    ) {
        self.snapshot_with_search(theme, options, None, false, None)
    }
    fn snapshot_with_search(
        &self,
        theme: &FugueTheme,
        options: crate::terminal_colors::TerminalColors,
        search: Option<&Search>,
        overscan: bool,
        paint: Option<&mut PaintData>,
    ) -> (
        Vec<RenderedRow>,
        (usize, usize),
        Option<cursor::Frame>,
        usize,
        usize,
    ) {
        // Select the unconverted VT roles and ANSI palette before taking the
        // PTY lock. This also covers snapshots requested by mirrors and Find.
        let source = theme.terminal_source(options.display_p3);
        let theme = &source;
        let mut guard = self.inner.lock().unwrap();
        let cols = guard.cols as usize;
        let rows = guard.rows as usize;
        let display_offset = self.view_offset(&guard) as i32;
        let rows = rows + usize::from(overscan && display_offset > 0);
        let material = paint.as_ref().is_some_and(|p| p.delegates_background);
        if let Some(paint) = paint {
            let TermInner { processor, term, .. } = &mut *guard;
            // The PTY may have changed screens since layout. Take the mode,
            // image placements and cursor from the same locked grid as the text.
            paint.alternate_screen = term.mode().contains(TermMode::ALT_SCREEN);
            paint.live = display_offset == 0 && term.cursor_style().shape != CursorShape::Hidden;
            processor.images.snapshot(term, display_offset, rows, std::time::Instant::now(), &mut paint.images);
        }
        let grid = guard.term.grid();
        let cell @ (cursor_col, row) = cursor::grid_cell(&guard.term);
        let cursor_row = row + display_offset as usize;
        let mut cursor_visible = cursor::Frame::read(&guard.term, display_offset as usize, cell, theme);
        if options.display_p3 {
            if let Some(frame) = &mut cursor_visible {
                frame.color = crate::terminal_colors::p3_ink(frame.color);
            }
        }
        let sel = *self.selection.lock().unwrap();

        let mut colors = crate::terminal_colors::FrameColors::new(options, &theme.ansi);
        let overrides = guard.term.colors();
        let mut out_rows = Vec::with_capacity(rows);
        for row in 0..rows {
            let line = Line(row as i32 - display_offset);
            let mut cells = Vec::with_capacity(cols);
            let mut clusters = Vec::new();
            let mut highlights = Vec::new();
            let document_row = row + grid.history_size() - display_offset as usize;
            let selected_columns = sel.and_then(|s| s.columns(document_row, grid));
            for col in 0..cols {
                let cell = &grid[TermPoint::new(line, Column(col))];
                let selected = selected_columns.is_some_and(|(lo, hi)| col >= lo && col <= hi);
                // Kitty reserves U+10EEEE and its combining marks for
                // virtual image placements. Keep the cell without a glyph.
                let spacer = cell.flags.contains(CellFlags::WIDE_CHAR_SPACER);
                // SGR 8 conceals ink, including combining marks. Retain
                // width, paper and VT contents for selection and SGR 28.
                let blank = spacer || cell.c == '\u{10eeee}' || cell.flags.contains(CellFlags::HIDDEN);
                let mut fg = resolve_ansi_color(program_color(cell.fg, overrides), theme, true);
                let mut bg = resolve_ansi_bg(program_color(cell.bg, overrides), theme);
                if cell.flags.contains(CellFlags::INVERSE) {
                    let prev_fg = fg;
                    fg = bg.unwrap_or_else(|| theme.background.into());
                    bg = Some(prev_fg);
                }
                // Keep the VT paper intact for dominant-background voting,
                // margins and the exposed corners under a rounded selection.
                let paper = bg.map(|color| colors.background(color));
                if selected {
                    let use_material = material && bg.is_none()
                        && options.selection_bg == crate::terminal_colors::SelectionSource::Background;
                    let (cell_fg, cell_bg) = (fg, bg.unwrap_or(theme.background));
                    fg = options
                        .selection_fg
                        .resolve(theme.selection_foreground, cell_fg, cell_bg);
                    bg = Some(
                        options
                            .selection_bg
                            .resolve(theme.selection, cell_fg, cell_bg),
                    );
                    let fill = if use_material { None } else { bg.map(|color| colors.background(color)) };
                    selection::Highlight::push(&mut highlights, col, fill);
                }
                if cell.c != ' '
                    || cell
                        .flags
                        .intersects(CellFlags::ALL_UNDERLINES | CellFlags::STRIKEOUT)
                {
                    fg = colors.foreground(
                        fg,
                        bg.unwrap_or(theme.background),
                        cell.flags.contains(CellFlags::DIM),
                        cell.c,
                    );
                }
                if let Some(marks) = cell.zerowidth().filter(|m| !m.is_empty() && !blank) {
                    let mut text = cell.c.to_string();
                    text.extend(marks);
                    clusters.push((col, text));
                }
                cells.push(RenderedCell {
                    ch: if blank { '\0' } else { cell.c },
                    fg,
                    bg: paper,
                    bold: cell.flags.contains(CellFlags::BOLD),
                    italic: cell.flags.contains(CellFlags::ITALIC),
                    underline: cell.flags.intersects(CellFlags::ALL_UNDERLINES),
                    strikeout: cell.flags.contains(CellFlags::STRIKEOUT),
                    wide: cell.flags.contains(CellFlags::WIDE_CHAR),
                    wide_spacer: spacer,
                    selected,
                    search_bg: None,
                });
            }
            out_rows.push(RenderedRow { cells, clusters, highlights });
        }
        if let Some(search) = search.filter(|s| s.screen == guard.screen_id) {
            search.paint(&mut out_rows, display_offset, &theme.terminal_ink(options.display_p3));
        }
        (
            out_rows,
            (cursor_col, cursor_row),
            cursor_visible,
            cols,
            rows,
        )
    }
}

impl Drop for TerminalPane {
    fn drop(&mut self) {
        if Arc::strong_count(&self.backend) == 1 {
            self.detach();
        }
    }
}

#[derive(Clone)]
pub struct RenderedCell {
    pub ch: char,
    pub fg: Hsla,
    pub bg: Option<Hsla>,
    pub bold: bool,
    pub italic: bool,
    pub underline: bool,
    pub strikeout: bool,
    pub wide: bool,
    pub wide_spacer: bool,
    pub selected: bool,
    pub search_bg: Option<Hsla>,
}

#[derive(Default)]
struct PaintData {
    delegates_background: bool,
    images: Vec<inline_images::Draw>,
    alternate_screen: bool,
    live: bool,
}

pub struct RenderedRow {
    pub cells: Vec<RenderedCell>,
    // Sparse by column so ordinary PTY output needs no per-cell allocation.
    clusters: Vec<(usize, String)>,
    // Only selected rows allocate runs. Selection never modifies VT paper.
    highlights: Vec<selection::Highlight>,
}

impl RenderedRow {
    pub(crate) fn display_bg(&self, col: usize) -> Option<Hsla> {
        let cell = self.cells.get(col)?;
        if !cell.selected {
            return cell.bg;
        }
        self.highlights.iter().find(|run| run.columns.contains(&col))
            .and_then(|run| run.fill).or(cell.bg)
    }
}

fn link_in_text(text: &str, offset: usize) -> Option<String> {
    let boundary = |c: char| {
        c.is_whitespace() || matches!(c, '<' | '>' | '"' | '\x60' | '\'' | '│' | '「' | '」')
    };
    let start = text
        .get(..offset)?
        .rfind(boundary)
        .map(|i| i + text[i..].chars().next().unwrap().len_utf8())
        .unwrap_or(0);
    let end = offset
        + text
            .get(offset..)?
            .find(boundary)
            .unwrap_or(text.len() - offset);
    let word = text[start..end].trim_start_matches(['(', '[', '{']);
    let mut link = word.trim_end_matches(['.', ',', ';', ':', '!', '。', '，']);
    for (left, right) in [('(', ')'), ('[', ']'), ('{', '}')] {
        while link.ends_with(right) && link.matches(right).count() > link.matches(left).count() {
            link = &link[..link.len() - 1]
        }
    }
    let pos = end - word.len();
    if offset < pos || offset >= pos + link.len() {
        return None;
    }
    if link.starts_with("www.") {
        return Some(format!("https://{link}"));
    }
    if !link.contains(':') && link.contains('@') && link.contains('.') {
        return Some(format!("mailto:{link}"));
    }
    if !link.contains("://") && !link.to_ascii_lowercase().starts_with("mailto:") {
        return None;
    }
    Some(link.to_owned())
}

// OSC 4/10/11 update existing cells, including named ANSI slots. Leave
// the default background transparent when no override is active.
fn program_color(color: AnsiColor, overrides: &alacritty_terminal::term::color::Colors) -> AnsiColor {
    let rgb = match color {
        AnsiColor::Spec(_) => return color,
        AnsiColor::Indexed(i) => overrides[i as usize],
        AnsiColor::Named(NamedColor::BrightForeground) => overrides[NamedColor::Foreground],
        AnsiColor::Named(i) => overrides[i],
    };
    rgb.map_or(color, AnsiColor::Spec)
}

fn resolve_ansi_color(color: AnsiColor, theme: &FugueTheme, is_fg: bool) -> Hsla {
    match color {
        AnsiColor::Spec(c) => {
            let hex = ((c.r as u32) << 16) | ((c.g as u32) << 8) | (c.b as u32);
            rgb(hex).into()
        }
        AnsiColor::Indexed(idx) => theme.ansi_256(idx),
        AnsiColor::Named(named) => match named {
            NamedColor::Foreground | NamedColor::BrightForeground => theme.foreground.into(),
            NamedColor::DimForeground => theme.fg_alpha(0.68),
            NamedColor::Background => theme.background.into(),
            NamedColor::Cursor => theme.cursor.into(),
            NamedColor::Black => theme.ansi[0].into(),
            NamedColor::Red => theme.ansi[1].into(),
            NamedColor::Green => theme.ansi[2].into(),
            NamedColor::Yellow => theme.ansi[3].into(),
            NamedColor::Blue => theme.ansi[4].into(),
            NamedColor::Magenta => theme.ansi[5].into(),
            NamedColor::Cyan => theme.ansi[6].into(),
            NamedColor::White => theme.ansi[7].into(),
            NamedColor::BrightBlack => theme.ansi[8].into(),
            NamedColor::BrightRed => theme.ansi[9].into(),
            NamedColor::BrightGreen => theme.ansi[10].into(),
            NamedColor::BrightYellow => theme.ansi[11].into(),
            NamedColor::BrightBlue => theme.ansi[12].into(),
            NamedColor::BrightMagenta => theme.ansi[13].into(),
            NamedColor::BrightCyan => theme.ansi[14].into(),
            NamedColor::BrightWhite => theme.ansi[15].into(),
            _ => {
                if is_fg {
                    theme.foreground.into()
                } else {
                    theme.background.into()
                }
            }
        },
    }
}

fn resolve_ansi_bg(color: AnsiColor, theme: &FugueTheme) -> Option<Hsla> {
    match color {
        AnsiColor::Named(NamedColor::Background) => None,
        other => Some(resolve_ansi_color(other, theme, false)),
    }
}

// The experimental Windows path reuses grid-aligned glyph positions and
// decorations, while GPUI owns the DirectX glyph atlas. Cache only visible
// segments and retire them with the element on tab switch or when disabled.
#[derive(Clone, Copy, PartialEq)]
struct GridStyle {
    single_cluster: bool,
    size: Pixels,
    advance: Pixels,
    scale: f32,
    smoothing: bool,
}
struct GridSegment {
    style: GridStyle,
    runs: Vec<TextRun>,
    line: gpui::ShapedLine,
}

impl GridSegment {
    fn matches(&self, style: GridStyle, runs: &[TextRun], text: &str) -> bool {
        self.style == style && self.line.text.as_ref() == text && self.runs == runs
    }
}

#[cfg(all(windows, feature = "visual-tests"))]
pub static GRID_REUSE: AtomicUsize = AtomicUsize::new(0);

fn background_corners(
    corners: gpui::Corners<Pixels>,
    outer: Bounds<Pixels>,
    run: Bounds<Pixels>,
) -> gpui::Corners<Pixels> {
    let left = run.left() <= outer.left();
    let right = run.right() >= outer.right();
    let top = run.top() <= outer.top();
    let bottom = run.bottom() >= outer.bottom();
    gpui::Corners {
        top_left: if left && top { corners.top_left } else { px(0.) },
        top_right: if right && top { corners.top_right } else { px(0.) },
        bottom_left: if left && bottom { corners.bottom_left } else { px(0.) },
        bottom_right: if right && bottom { corners.bottom_right } else { px(0.) },
    }
}

#[test]
fn ansi_runs_only_round_the_exposed_pane_corners() {
    let outer = bounds(point(px(9.), px(83.)), size(px(500.), px(300.)));
    let corners = gpui::Corners {
        top_left: px(0.), top_right: px(0.), bottom_left: px(9.), bottom_right: px(6.),
    };
    let at = |x, y, width| background_corners(
        corners, outer, bounds(point(px(x), px(y)), size(px(width), px(14.))),
    );
    assert_eq!(at(9., 83., 500.).top_left, px(0.));
    assert_eq!(at(9., 355., 500.).bottom_left, px(0.));
    assert_eq!(at(9., 369., 200.).bottom_left, px(9.));
    assert_eq!(at(9., 369., 200.).bottom_right, px(0.));
    assert_eq!(at(209., 369., 300.).bottom_left, px(0.));
    assert_eq!(at(209., 369., 300.).bottom_right, px(6.));
}

/// GPU-accelerated terminal grid element painted directly onto GPUI's scene graph (DirectX 11 on Windows, Metal on macOS).
pub struct TerminalCanvasElement {
    pub corners: gpui::Corners<Pixels>,
    pub(crate) material: crate::palette_material::Material,
    pub(crate) delegates_background: bool,
    pub(crate) paper: Hsla,
    pub search: Option<Search>,
    pub copy_progress: Option<f32>,
    pub history_mib: usize,
    pub smooth: bool,
    pub defer_resize: bool,
    pub(crate) grid_revealed: bool,
    /// Visual scale and destination card bounds. Never resize a TUI to
    /// intermediate spring frames, even during a reversal.
    pub presentation: Option<(f32, crate::floating::Rect)>,
    pub cached_grid: bool,
    pub pane: Arc<TerminalPane>,
    pub theme: FugueTheme,
    pub colors: crate::terminal_colors::TerminalColors,
    pub behavior: crate::palette_options::Behavior,
    pub header_above: bool,
    pub match_background: bool,
    pub typography: crate::typography::Typography,
    pub font_family: String,
    pub font_size: f32,
    pub cursor_style: CursorStyle,
    pub force_cursor: bool,
    pub cursor_overlay: Option<crate::cursor_effect::Overlay>,
    pub focused: bool,
    pub cursor_hidden: bool,
    pub ime_preedit: Option<ime::Preedit>,
    pub metrics_out: Arc<Mutex<TerminalCanvasMetrics>>,
}

#[derive(Debug, Clone, Copy, Default)]
pub struct TerminalCanvasMetrics {
    pub cursor: (usize, usize),
    pub font_size: f32,
    pub origin_x: f32,
    pub origin_y: f32,
    pub cell_w: f32,
    pub line_h: f32,
    pub cols: usize,
    pub rows: usize,
    pub first_row: usize,
    pub fraction: f32,
    pub program_background: Option<Hsla>,
    pub(crate) mouse_geometry: mouse::MouseGeometry,
    pub(crate) cursor_repaint: cursor::Repaint,
}

fn terminal_grid(
    outer: Bounds<Pixels>,
    behavior: crate::palette_options::Behavior,
    header: bool,
) -> Bounds<Pixels> {
    let x = px(behavior.horizontal).min(outer.size.width / 2.);
    // TerminalView.swift keeps the first row two points below the header.
    let vertical = behavior.vertical.max(2.);
    let top = px(if header { 2. } else { vertical }).min(outer.size.height);
    let bottom = px(vertical).min(outer.size.height - top);
    bounds(
        outer.origin + point(x, top),
        size(outer.size.width - x * 2., outer.size.height - top - bottom),
    )
}

// During an in-flight desktop resize keep the cursor in view until the
// ordered size change arrives. A peer-owned grid uses a fixed bottom edge.
fn first_visible_row(rows: usize, fit: usize, offset: usize, cursor: usize, previous: usize) -> usize {
    if offset > 0 || rows <= fit {
        return 0;
    }
    let cursor = cursor.min(rows - 1);
    let start = (cursor + 1).saturating_sub(fit.max(1));
    previous.clamp(start, cursor.min(rows - fit))
}

// TerminalRenderCoordinator.computeDominantBackground. A strict majority is
// unique. Find a candidate without allocating a map, then verify coverage
// and both canvas edges so a diff or a pager cannot tint the whole pane.
fn program_background(
    rows: &[RenderedRow],
    cols: usize,
    base: Hsla,
    alternate: bool,
) -> Option<Hsla> {
    let row_color = |cell: &RenderedCell| cell.bg.unwrap_or(base);
    let cells = || {
        rows.iter()
            .flat_map(|row| row.cells.iter().take(cols))
            .map(row_color)
    };
    let mut color = base;
    let mut votes = 0;
    let mut count = 0;
    for bg in cells() {
        if votes == 0 {
            color = bg;
        }
        if color == bg {
            votes += 1;
        } else {
            votes -= 1;
        }
        count += 1;
    }
    if color == base || votes == 0 || cells().filter(|&bg| bg == color).count() * 2 <= count {
        return None;
    }
    let majority = |row: &RenderedRow, bg: Hsla| {
        let n = row.cells.len().min(cols);
        row.cells
            .iter()
            .take(n)
            .filter(|cell| row_color(cell) == bg)
            .count()
            * 2
            > n
    };
    if alternate {
        if majority(rows.first()?, base) || majority(rows.last()?, base) {
            return None;
        }
    } else if !majority(rows.last()?, color) {
        return None;
    }
    Some(color)
}

pub(crate) fn extend_row(edge: crate::palette_options::Edge, row: &RenderedRow, background: Hsla) -> bool {
    use crate::palette_options::Edge;
    match edge {
        Edge::Background => false,
        Edge::Always => true,
        Edge::Extend => {
            !row.cells.is_empty() && row.cells.iter().all(|cell| {
                cell.wide_spacer
                    || (cell.bg.is_some_and(|bg| bg != background)
                        && !matches!(cell.ch as u32,0xe0b0..=0xe0c8|0xe0ca|0xe0cc..=0xe0d2|0xe0d4))
            })
        }
    }
}

impl TerminalCanvasMetrics {
    // Resolve against the current VT, not the caret from the previous
    // paint. A taller peer can own the grid while this view stays small.
    fn project_cursor(&mut self, inner: &TermInner, offset: usize) {
        self.rows = self.rows.min(inner.rows as usize);
        self.cols = self.cols.min(inner.cols as usize);
        self.place_cursor(
            inner.rows as usize, offset, cursor::grid_cell(&inner.term), inner.sizes.peer_controls(),
        );
    }

    fn cursor_in_view(&self) -> bool {
        self.cursor.0 < self.cols && self.cursor.1 < self.rows
    }

    fn place_cursor(&mut self, total: usize, offset: usize, (col, row): (usize, usize), pinned: bool) {
        self.first_row = if pinned && offset == 0 {
            total.saturating_sub(self.rows)
        } else {
            first_visible_row(total, self.rows, offset, row, self.first_row)
        };
        // Do not pin a cropped cursor (including an IME) to the top line.
        self.cursor = (col, (row + offset).checked_sub(self.first_row).unwrap_or(self.rows));
    }

    pub fn hit(&self, x: f32, y: f32) -> Option<(usize, usize)> {
        (x >= self.origin_x
            && y >= self.origin_y
            && x < self.origin_x + self.cols as f32 * self.cell_w
            && y < self.origin_y + self.rows as f32 * self.line_h)
            .then(|| self.cell_at(x, y))
    }
    pub fn cell_at(&self, x: f32, y: f32) -> (usize, usize) {
        if self.cell_w <= 0.0 || self.line_h <= 0.0 {
            return (0, 0);
        }
        let col = ((x - self.origin_x) / self.cell_w).floor().max(0.0) as usize;
        let row = ((y - self.origin_y) / self.line_h + self.fraction)
            .floor()
            .max(0.0) as usize;
        (
            col.min(self.cols.saturating_sub(1)),
            self.first_row + row.min(self.rows.saturating_sub(1) + usize::from(self.fraction > 0.)),
        )
    }
}

pub struct TerminalLayoutState {
    grid_cell: (f32, f32),
    cell_w: Pixels,
    line_h: Pixels,
    first_row: usize,
    visible_cols: usize,
    visible_rows: usize,
    fraction: f32,
}

impl gpui::IntoElement for TerminalCanvasElement {
    type Element = Self;
    fn into_element(self) -> Self::Element {
        self
    }
}

impl Element for TerminalCanvasElement {
    type RequestLayoutState = TerminalLayoutState;
    type PrepaintState = ();

    fn id(&self) -> Option<ElementId> {
        None
    }

    fn source_location(&self) -> Option<&'static core::panic::Location<'static>> {
        None
    }

    fn request_layout(
        &mut self,
        _id: Option<&GlobalElementId>,
        _inspector_id: Option<&InspectorElementId>,
        window: &mut Window,
        cx: &mut App,
    ) -> (LayoutId, Self::RequestLayoutState) {
        let cell = self.typography.cell(&self.font_family, self.font_size, window.scale_factor());
        let cell_w = px(cell.width);
        let line_h = px(cell.height);

        let mut style = Style::default();
        style.size.width = gpui::relative(1.0).into();
        style.size.height = gpui::relative(1.0).into();
        let layout_id = window.request_layout(style, [], cx);
        (
            layout_id,
            TerminalLayoutState {
                grid_cell: (cell_w.into(), line_h.into()),
                cell_w: cell_w * self.presentation.map_or(1., |(scale, _)| scale),
                line_h: line_h * self.presentation.map_or(1., |(scale, _)| scale),
                first_row: 0,
                visible_cols: 0,
                visible_rows: 0,
                fraction: 0.,
            },
        )
    }

    fn prepaint(
        &mut self,
        _id: Option<&GlobalElementId>,
        _inspector_id: Option<&InspectorElementId>,
        bounds: Bounds<Pixels>,
        state: &mut Self::RequestLayoutState,
        _window: &mut Window,
        _cx: &mut App,
    ) -> Self::PrepaintState {
        let outer = bounds;
        let bounds = terminal_grid(outer, self.behavior, self.header_above);
        let cw: f32 = state.cell_w.into();
        let lh: f32 = state.line_h.into();
        let w: f32 = bounds.size.width.into();
        let h: f32 = bounds.size.height.into();
        // Always divide by the unscaled advance. Multiplying by the spring
        // scale and then dividing back can round an exact column down by one.
        let (cols, rows) = if let Some((_, frame)) = self.presentation {
            let header = if self.header_above { 35. } else { 0. };
            let width = (frame.x + frame.w).round() - frame.x.round() - 2.;
            let height = (frame.y + frame.h).round() - frame.y.round() - header - 2.;
            let target = terminal_grid(
                Bounds::new(Default::default(), size(px(width.max(0.)), px(height.max(0.)))),
                self.behavior,
                self.header_above,
            );
            (
                f32::from(target.size.width) / state.grid_cell.0,
                f32::from(target.size.height) / state.grid_cell.1,
            )
        } else {
            (w / cw, h / lh)
        };
        let grid = measured_grid(cols, rows, state.grid_cell, _window.scale_factor());
        // The last active window owns a mirrored terminal's PTY dimensions.
        let inactive_mirror = Arc::strong_count(&self.pane.backend) > 1 && !_window.is_window_active();
        if !self.defer_resize {
            if !inactive_mirror {
                self.pane.resize_measured(grid, self.grid_revealed);
                self.pane.configure_history(self.history_mib, grid.cols.into());
            } else if self.pane.block_id.is_some() {
                self.pane.remember_server_grid(grid);
            }
        }

        // A taller mirror may own the PTY. Keep the prompt in view unless this
        // window is reading scrollback, in which case preserve the first visible line.
        if !self.smooth || self.search.is_some() {
            self.pane.clear_fraction();
        }
        state.fraction = self.pane.history().fraction;
        let source = self.theme.terminal_source(self.colors.display_p3);
        let guard = self.pane.inner.lock().unwrap();
        if !inactive_mirror {
            if let Some(proxy) = &guard.processor.reply {
                proxy.set_theme(&source);
            }
        }
        let offset = self.pane.view_offset(&guard);
        let fit = ((h / lh).floor() as usize).max(1);
        let (col, row) = cursor::grid_cell(&guard.term);
        let rows = guard.rows as usize;
        let pinned = guard.sizes.peer_controls() || inactive_mirror;
        state.visible_rows = fit.min(guard.rows as usize);
        state.visible_cols = ((w / cw).floor() as usize).max(1).min(guard.cols as usize);
        drop(guard);
        if let Ok(mut m) = self.metrics_out.lock() {
            // Blink eligibility is evaluated before layout. Reconcile a
            // changed viewport even if the application emits no more output.
            if self.focused && (m.rows != state.visible_rows || m.cols != state.visible_cols) {
                _window.request_animation_frame();
            }
            // Match TerminalView.firstShownGridRow. A TUI often parks its
            // cursor near the top while painting a prompt on the last row.
            m.rows = state.visible_rows;
            m.place_cursor(rows, offset, (col, row), pinned);
            state.first_row = m.first_row;
            m.origin_x = bounds.origin.x.into();
            m.origin_y = bounds.origin.y.into();
            m.cell_w = cw;
            m.mouse_geometry = mouse::MouseGeometry::new(outer, bounds, (cw, lh), _window.scale_factor());
            m.font_size = self.font_size * self.presentation.map_or(1., |(s, _)| s);
            m.line_h = lh;
            m.cols = state.visible_cols;
            m.fraction = state.fraction;
        }
    }

    fn paint(
        &mut self,
        _id: Option<&GlobalElementId>,
        _inspector_id: Option<&InspectorElementId>,
        element_bounds: Bounds<Pixels>,
        state: &mut Self::RequestLayoutState,
        _prepaint: &mut Self::PrepaintState,
        window: &mut Window,
        cx: &mut App,
    ) {
        let outer = element_bounds;
        let element_bounds = terminal_grid(outer, self.behavior, self.header_above);
        let cell_w = state.cell_w;
        let line_h = state.line_h;
        let font_size = px(self.font_size * self.presentation.map_or(1., |(s, _)| s));

        // The pane card supplies a continuous focused/inactive background.

        let mut paint = PaintData {
            delegates_background: self.delegates_background,
            ..Default::default()
        };
        let (rows, (cursor_col, cursor_row), cursor_visible, _cols, _row_count) =
            self.pane.snapshot_with_search(
                &self.theme,
                self.colors,
                self.search.as_ref(),
                state.fraction > 0.,
                Some(&mut paint),
            );

        // Cropping for a smaller mirror can put different PTY cells at
        // the same on-screen coordinates. Use the uncropped row for identity.
        let live_cell = ((cursor_col, cursor_row), paint.alternate_screen);
        let first = state.first_row.min(rows.len());
        let rows = &rows[first
            ..(first + state.visible_rows + usize::from(state.fraction > 0.)).min(rows.len())];
        let ink = self.theme.terminal_ink(self.colors.display_p3);
        let bg = if self.match_background
            && self.behavior.edge != crate::palette_options::Edge::Background
        {
            program_background(
                rows,
                _cols.min(
                    ((f32::from(element_bounds.size.width) / f32::from(state.cell_w)).floor()
                        as usize)
                        .max(1),
                ),
                ink.background,
                paint.alternate_screen,
            )
        } else {
            None
        };
        if let Ok(mut metrics) = self.metrics_out.lock() {
            if metrics.program_background != bg {
                metrics.program_background = bg;
                window.request_animation_frame();
            }
        }
        let clip = (state.fraction > 0.).then(|| gpui::ContentMask {
            bounds: bounds(
                point(outer.left(), element_bounds.top()),
                size(outer.size.width, line_h * state.visible_rows as f32),
            ),
        });
        self.material.terminal(
            outer.intersect(&window.content_mask().bounds),
            clip.as_ref().map(|mask| mask.bounds.top()..mask.bounds.bottom()),
            point(element_bounds.left(), element_bounds.top() - line_h * state.fraction),
            size(cell_w, line_h),
            bg.unwrap_or(self.paper),
            self.behavior.edge,
            ink.background,
            rows,
        );
        let cursor_row = cursor_row.checked_sub(first).unwrap_or(usize::MAX);
        let cursor_width = if rows
            .get(cursor_row)
            .and_then(|row| row.cells.get(cursor_col))
            .is_some_and(|cell| cell.wide)
        {
            cell_w * 2.
        } else {
            cell_w
        };
        // A disconnected stream, IME or cropped viewport must also discard
        // the previous frame, even if the live cursor stayed in the same cell.
        let cursor_in_view = cursor_col < state.visible_cols
            && cursor_row < state.visible_rows && cursor_row < rows.len()
            && self.ime_preedit.is_none()
            && (self.pane.block_id.is_none() || self.pane.stream_connected());
        let cursor_visible = cursor_visible.filter(|_| cursor_in_view);
        let cursor_visible = if let Ok(mut metrics) = self.metrics_out.lock() {
            let (frame, redraw) = metrics.cursor_repaint.present(
                live_cell,
                cursor_visible,
                self.focused && paint.live && state.fraction == 0. && cursor_in_view && !self.cursor_hidden,
            );
            if redraw { window.request_animation_frame(); }
            frame
        } else { cursor_visible };
        let cursor_color = cursor_visible.map_or(ink.cursor, |frame| frame.color);
        let cursor = cursor_visible
            .filter(|frame| !self.focused || !frame.style.blinking || !self.cursor_hidden)
            .map(|frame| resolved_cursor(frame.style, self.cursor_style, self.force_cursor));
        let opaque_block = self.focused
            && cursor == Some(CursorStyle::Block)
            && self.theme.raw.cursor_text.is_some();

        let base_font = self.typography.font(&self.font_family);

        let storage = self.cached_grid.then(|| {
            let id = SharedString::from(format!("grid-lines-{}", self.pane.id));
            window
                .use_keyed_state(id, cx, |_, _| {
                    std::rc::Rc::new(std::cell::RefCell::new(Vec::<Box<GridSegment>>::new()))
                })
                .read(cx)
                .clone()
        });
        let mut lines = storage.as_ref().map(|v| v.borrow_mut());
        let mut next = 0;
        let (draw_bold, draw_italic) = self.typography.styles(&self.font_family);
        // Never cover the card's antialiased corners with duplicate opaque
        // paper. On a theme change the parent may still show the old color.
        let painted_paper = bg.filter(|color| color.a == 1. && *color == self.paper);
        let image_bounds = bounds(
            element_bounds.origin,
            size(
                element_bounds.size.width.min(cell_w * _cols as f32),
                element_bounds.size.height.min(line_h * state.visible_rows as f32),
            ),
        );
        let pictures = inline_images::Grid::new(
            self.pane.id, &paint.images, image_bounds, cell_w, line_h, first as f32 + state.fraction, window, cx,
        );
        window.with_content_mask(clip, |window| {
            use inline_images::Layer;
            pictures.paint(Layer::BelowBackground, window);
            let mut shine = Vec::new();
            for (r_idx, row) in rows.iter().enumerate() {
                let y = element_bounds.origin.y + line_h * (r_idx as f32 - state.fraction);
                if y >= element_bounds.bottom() {
                    break;
                }

                // Extend eligible edge rows into the padding and the fractional unused grid margin.
                let horizontal = self.behavior.edge != crate::palette_options::Edge::Background;
                let top =
                    if r_idx == 0 && extend_row(self.behavior.edge, row, ink.background) {
                        outer.origin.y
                    } else {
                        y
                    };
                let bottom = if r_idx + 1 == rows.len()
                    && extend_row(self.behavior.edge, row, ink.background)
                {
                    outer.bottom()
                } else {
                    (y + line_h).min(element_bounds.bottom())
                };
                // Paint program colors first. The selection clips only its own
                // layer, including where the program extends into the padding.
                let x_at = |col: usize| {
                    (element_bounds.left() + cell_w * col as f32).min(element_bounds.right())
                };
                let mut i = 0;
                while i < row.cells.len() {
                    let start = i;
                    let paper = row.cells[i].bg;
                    i += 1;
                    while i < row.cells.len() && row.cells[i].bg == paper {
                        i += 1;
                    }
                    let Some(bg) = paper.filter(|&color| Some(color) != painted_paper) else { continue };
                    let left = if horizontal && start == 0 { outer.left() } else { x_at(start) };
                    let right = if horizontal && i == row.cells.len() { outer.right() } else { x_at(i) };
                    if right > left {
                        let rect = bounds(point(left, top), size(right - left, bottom - top));
                        let corners = background_corners(self.corners, outer, rect);
                        window.paint_quad(fill(rect, bg).corner_radii(corners));
                    }
                }

                for run in &row.highlights {
                    let start = run.columns.start;
                    let end = run.columns.end;
                    let left = if start == 0 { outer.left() } else { x_at(start) };
                    let right = if end == row.cells.len() { outer.right() } else { x_at(end) };
                    if right <= left { continue; }
                    let rect = bounds(point(left, y), size(right - left, line_h));
                    let radius = if self.colors.rounded_selection {
                        px(3.).min(line_h / 2.).min(cell_w / 2.)
                    } else {
                        px(0.)
                    };
                    let corners = selection::corners(rows, r_idx, start, end - 1, radius);
                    if let Some(bg) = run.fill {
                        window.paint_quad(fill(rect, bg).corner_radii(corners));
                    }
                    if self.copy_progress.is_some() {
                        shine.push(selection::Patch { bounds: rect, corners });
                    }
                }

                // Search is a cell overlay. It never extends into the program background,
                // the outer padding or the unused strip below the last row.
                if self.search.is_some() {
                    let mut i = 0;
                    while i < row.cells.len() {
                        let Some(color) = row.cells[i].search_bg else {
                            i += 1;
                            continue;
                        };
                        let start = i;
                        i += 1;
                        while i < row.cells.len() && row.cells[i].search_bg == Some(color) {
                            i += 1;
                        }
                        let x = element_bounds.left() + cell_w * start as f32;
                        let end =
                            (element_bounds.left() + cell_w * i as f32).min(element_bounds.right());
                        if end > x {
                            window.paint_quad(fill(
                                bounds(
                                    point(x, y),
                                    size(end - x, line_h.min(element_bounds.bottom() - y)),
                                ),
                                color,
                            ));
                        }
                    }
                }

            }
            pictures.paint(Layer::BelowText, window);
            for (r_idx, row) in rows.iter().enumerate() {
                let y = element_bounds.origin.y + line_h * (r_idx as f32 - state.fraction);
                if y >= element_bounds.bottom() {
                    break;
                }

                // Themes with a cursor text color need the glyph drawn over
                // the block. Other themes tint the already painted cell.
                let block_here = opaque_block && r_idx == cursor_row;
                if block_here {
                    let x = element_bounds.left() + cell_w * cursor_col as f32;
                    window.paint_quad(fill(
                        bounds(point(x, y), size(cursor_width, line_h)),
                        cursor_color,
                    ));
                }

                // 2. Paint column-aligned text segments, separating 1-cell narrow runs (cell_w)
                //    from 2-cell wide CJK/emoji runs (cell_w * 2) so wide glyphs never overlap.
                let mut flush_segment = |seg_col: usize,
                                         seg_wide: bool,
                                         single_cluster: bool,
                                         seg_str: &mut String,
                                         seg_runs: &mut Vec<TextRun>,
                                         window: &mut Window,
                                         cx: &mut App| {
                    if seg_str.is_empty() {
                        return;
                    }
                    if !seg_str.trim().is_empty()
                        || seg_runs.iter().any(|r| r.underline.is_some() || r.strikethrough.is_some())
                    {
                        let advance = if seg_wide { cell_w * 2.0 } else { cell_w };
                        let style = GridStyle {
                            single_cluster,
                            size: font_size,
                            advance,
                            scale: window.scale_factor(),
                            smoothing: self.typography.smoothing,
                        };
                        let pos = point(element_bounds.origin.x + cell_w * seg_col as f32, y);
                        // Bound the number of cached lines even on grids alternating
                        // single- and double-cell glyphs on every column.
                        let slot = lines.as_mut().filter(|_| next < 256);
                        let index = next;
                        next += 1;
                        if let Some(entry) = slot
                            .as_ref()
                            .and_then(|s| s.get(index))
                            .filter(|s| s.matches(style, seg_runs, seg_str))
                        {
                            #[cfg(all(windows, feature = "visual-tests"))]
                            GRID_REUSE.fetch_add(1, Ordering::Relaxed);
                            let _ = entry.line.paint(pos, line_h, window, cx);
                            seg_str.clear();
                        } else {
                            let shaped = window.text_system().shape_line(
                                SharedString::from(std::mem::take(seg_str)),
                                font_size,
                                seg_runs,
                                None,
                            );
                            let line = if single_cluster {
                                // Keep DirectWrite's relative mark positions. The next
                                // segment starts at the terminal's next column even if
                                // several glyphs were shaped for this one cell.
                                let len = shaped.len();
                                let mut line = shaped.with_len(len);
                                Arc::get_mut(&mut *line).expect("private layout").width = advance;
                                line
                            } else {
                                crate::typography::grid_line(shaped, advance, style.scale, style.smoothing)
                            };
                            let _ = line.paint(pos, line_h, window, cx);
                            if let Some(cache) = slot {
                                let entry = GridSegment {
                                    style,
                                    runs: seg_runs.clone(),
                                    line,
                                };
                                if let Some(previous) = cache.get_mut(index) {
                                    **previous = entry;
                                } else {
                                    cache.push(Box::new(entry));
                                }
                            }
                        }
                    } else {
                        seg_str.clear();
                    }
                    seg_runs.clear();
                };

                let mut seg_col = 0usize;
                let mut seg_wide = false;
                let mut seg_cluster = false;
                let mut clusters = row.clusters.iter().peekable();
                let mut seg_str = String::with_capacity(row.cells.len());
                let mut seg_runs: Vec<TextRun> = Vec::with_capacity(16);

                for (col_idx, cell) in row.cells.iter().enumerate() {
                    if cell.wide_spacer {
                        continue;
                    }
                    let is_wide = cell.wide;
                    let font = crate::typography::styled_font(
                        &base_font,
                        cell.bold && draw_bold,
                        cell.italic && draw_italic,
                    );
                    // GPUI 0.2.2 coalesces adjacent runs with the same decorations
                    // even when their faces differ. Shape each face independently.
                    let cluster = clusters.next_if(|(column, _)| *column == col_idx);
                    if seg_cluster || cluster.is_some() || seg_wide != is_wide
                        || seg_runs.last().is_some_and(|r| r.font != font)
                    {
                        flush_segment(seg_col, seg_wide, seg_cluster, &mut seg_str, &mut seg_runs, window, cx);
                    }
                    if seg_str.is_empty() {
                        seg_col = col_idx;
                        seg_wide = is_wide;
                    }

                    seg_cluster = cluster.is_some();
                    let ink = if block_here && col_idx == cursor_col {
                        ink.cursor_text
                    } else {
                        cell.fg
                    };
                    let start = seg_str.len();
                    if let Some((_, text)) = cluster {
                        seg_str.push_str(&icu_normalizer::ComposingNormalizer::new_nfc().normalize(text));
                    } else if sprites::supported(cell.ch) || icons::private(cell.ch) {
                        let origin = point(element_bounds.left() + cell_w * col_idx as f32, y);
                        let width = if is_wide { cell_w * 2. } else { cell_w };
                        let rect = bounds(origin, size(width, line_h));
                        let painted = if sprites::supported(cell.ch) {
                            sprites::paint(cell.ch, rect, ink, window);
                            true
                        } else {
                            let caret = (cursor_visible.is_some() && r_idx == cursor_row).then_some(cursor_col);
                            icons::paint(row, col_idx, caret, rect, &base_font, font_size, ink, window, cx)
                        };
                        // Preserve the grid advance and any VT decoration.
                        // Unresolved icons still get normal system fallback.
                        seg_str.push(if painted { ' ' } else { cell.ch });
                    } else {
                        seg_str.push(if cell.ch == '\0' { ' ' } else { cell.ch });
                    }
                    let ch_len = seg_str.len() - start;

                    let underline = if cell.underline {
                        Some(UnderlineStyle {
                            thickness: px(1.0),
                            color: Some(ink),
                            wavy: false,
                        })
                    } else {
                        None
                    };
                    let strikethrough = if cell.strikeout {
                        Some(StrikethroughStyle {
                            thickness: px(1.0),
                            color: Some(ink),
                        })
                    } else {
                        None
                    };

                    if let Some(last) = seg_runs.last_mut() {
                        if last.color == ink
                            && last.underline == underline
                            && last.strikethrough == strikethrough
                        {
                            last.len += ch_len;
                            continue;
                        }
                    }
                    seg_runs.push(TextRun {
                        len: ch_len,
                        font,
                        color: ink,
                        background_color: None,
                        underline,
                        strikethrough,
                    });
                }
                flush_segment(seg_col, seg_wide, seg_cluster, &mut seg_str, &mut seg_runs, window, cx);
            }
            if let Some(progress) = self.copy_progress {
                selection::shine(&shine, progress, self.theme.dark, window);
                window.request_animation_frame();
            }

            // Keep every cursor shape inside the same clip and sub-row
            // transform as the text, including an unfocused outline.
            let cursor_rect = || bounds(
                point(
                    element_bounds.left() + cell_w * cursor_col as f32,
                    element_bounds.top() + line_h * (cursor_row as f32 - state.fraction),
                ),
                size(cursor_width, line_h),
            );
            if let (Some(overlay), Some(frame)) = (&self.cursor_overlay, cursor_visible) {
                let mut rect = cursor_rect();
                match resolved_cursor(frame.style, self.cursor_style, self.force_cursor) {
                    CursorStyle::Block => {}
                    CursorStyle::Bar => rect.size.width = px(2.),
                    CursorStyle::Underline => {
                        rect.origin.y += line_h - px(2.);
                        rect.size.height = px(2.);
                    }
                }
                overlay.observe(
                    self.pane.id,
                    frame.cell,
                    rect,
                    cursor_color,
                    *self.pane.cursor_activity.lock().unwrap(),
                    window.scale_factor(),
                );
            }

            // 3. An inactive terminal shows a steady outline for every DECSCUSR shape.
            if let Some(shape) = cursor {
                let mut color = cursor_color;
                color.a = if self.focused { 0.6 } else { 0.35 };
                let mut rect = cursor_rect();
                if !self.focused {
                    window.paint_quad(gpui::outline(rect, color, gpui::BorderStyle::Solid));
                } else if !opaque_block {
                    match shape {
                        CursorStyle::Bar => rect.size.width = px(2.),
                        CursorStyle::Underline => {
                            rect.origin.y += line_h - px(2.);
                            rect.size.height = px(2.);
                        }
                        CursorStyle::Block => {}
                    }
                    window.paint_quad(fill(rect, color));
                }
            }
            pictures.paint(Layer::AboveText, window);
        });
        if let Some(mut cache) = lines {
            cache.truncate(next);
        }
        // An agent can hide the VT cursor without hiding the IME.
        if let Some(mark) = &self.ime_preedit {
            let grid = *self.metrics_out.lock().unwrap();
            ime::paint(mark, grid, &base_font, &ink, self.delegates_background, window, cx);
        }
    }
}

#[test]
fn application_cursor_requests_and_force_style() {
    let proxy = TermEventProxy {
        title: Default::default(),
        reply_tx: Default::default(),
        dirty_rev: Default::default(),
    };
    let mut term = Term::new(terminal_config(), &TermSize { cols: 80, rows: 24 }, proxy);
    let mut parser: Processor = Processor::new();
    assert_eq!(
        resolved_cursor(term.cursor_style(), CursorStyle::Bar, false),
        CursorStyle::Bar
    );
    for (code, shape, blinking) in [
        (1, CursorStyle::Block, true),
        (4, CursorStyle::Underline, false),
        (5, CursorStyle::Bar, true),
        (6, CursorStyle::Bar, false),
    ] {
        parser.advance(&mut term, format!("\x1b[{code} q").as_bytes());
        assert_eq!(
            resolved_cursor(term.cursor_style(), CursorStyle::Block, false),
            shape
        );
        assert_eq!(term.cursor_style().blinking, blinking);
        assert_eq!(
            resolved_cursor(term.cursor_style(), CursorStyle::Underline, true),
            CursorStyle::Underline
        );
    }
    parser.advance(&mut term, b"\x1b[?25l");
    assert!(!term.mode().contains(TermMode::SHOW_CURSOR));
    parser.advance(&mut term, b"\x1b[?25h\x1b[0 q");
    assert!(term.mode().contains(TermMode::SHOW_CURSOR));
    assert_eq!(
        resolved_cursor(term.cursor_style(), CursorStyle::Underline, false),
        CursorStyle::Underline
    );
}

#[test]
fn palette_grid_insets_edge_colors_and_pointer_hits() {
    use crate::palette_options::{Behavior, Edge};
    let grid = terminal_grid(
        bounds(point(px(5.), px(24.)), size(px(800.), px(600.))),
        Behavior::default(),
        false,
    );
    assert_eq!(grid.origin, point(px(15.), px(30.)));
    assert_eq!(grid.size, size(px(780.), px(588.)));
    let m = TerminalCanvasMetrics {
        cursor: (0, 0),
        font_size: 12.,
        origin_x: grid.origin.x.into(),
        origin_y: grid.origin.y.into(),
        cell_w: 8.,
        line_h: 15.,
        cols: 97,
        rows: 39,
        first_row: 0,
        fraction: 0.,
        program_background: None,
        mouse_geometry: Default::default(),
        cursor_repaint: Default::default(),
    };
    assert_eq!(m.cell_at(23., 45.), (1, 1));
    assert_eq!(m.cell_at(800., 623.), (96, 38));
    let base = Hsla::default();
    let mut row = RenderedRow {
        highlights: vec![],
        clusters: vec![],
        cells: vec![RenderedCell {
            ch: ' ',
            fg: base,
            bg: Some(rgb(0xff0000).into()),
            bold: false,
            italic: false,
            underline: false,
            strikeout: false,
            wide: false,
            wide_spacer: false,
            selected: false,
            search_bg: None,
        }],
    };
    assert!(extend_row(Edge::Extend, &row, base));
    assert!(!extend_row(Edge::Background, &row, base));
    row.cells[0].ch = '\u{e0b0}';
    assert!(!extend_row(Edge::Extend, &row, base));
    assert!(extend_row(Edge::Always, &row, base));
    row.cells[0].ch = 'x';
    row.cells[0].bg = None;
    assert!(!extend_row(Edge::Extend, &row, base));
}
#[test]
fn plain_link_hit_keeps_combining_marks_and_both_columns_of_wide_text() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    let url = "https://example.test/Cafe\u{301}末";
    pane.fixture_output(url.as_bytes());
    let col = "https://example.test/Cafe".len();
    assert_eq!(pane.link_at((col, 0)).as_deref(), Some(url));
    assert_eq!(pane.link_at((col + 1, 0)).as_deref(), Some(url));
    assert_eq!(pane.link_at((col + 2, 0)), None);
}

#[test]
fn plain_link_hit_follows_unicode_and_balanced_delimiters() {
    let text = "中文 (https://example.net/test(a)). end";
    assert_eq!(
        link_in_text(text, text.find("test").unwrap()).as_deref(),
        Some("https://example.net/test(a)")
    );
    assert_eq!(link_in_text(text, text.find("end").unwrap()), None);
    assert_eq!(link_in_text(text, 0), None);
    assert_eq!(
        link_in_text("user@example.net", 3).as_deref(),
        Some("mailto:user@example.net")
    );
}

#[test]
fn header_inset_and_mirror_prompt_follow_visible_grid() {
    use crate::palette_options::Behavior;
    let outer = bounds(point(px(0.), px(82.)), size(px(500.), px(320.)));
    let grid = terminal_grid(outer, Behavior::default(), true);
    assert_eq!(grid.origin.y, px(84.));
    assert_eq!(grid.size.height, px(312.));
    let grid = terminal_grid(
        outer,
        Behavior {
            vertical: 0.,
            ..Default::default()
        },
        false,
    );
    assert_eq!(grid.origin.y, px(84.));
    assert_eq!(grid.size.height, px(316.));
    let m = TerminalCanvasMetrics {
        cursor: (0, 0),
        font_size: 12.,
        origin_x: 10.,
        origin_y: 84.,
        cell_w: 7.,
        line_h: 13.,
        cols: 60,
        rows: 24,
        first_row: first_visible_row(42, 24, 0, 41, 0),
        fraction: 0.,
        program_background: None,
        mouse_geometry: Default::default(),
        cursor_repaint: Default::default(),
    };
    assert_eq!(m.hit(10., 84.), Some((0, 18)));
    assert_eq!(m.hit(11., 395.), Some((0, 41)));
    assert!(m.hit(9., 83.).is_none());
    assert!(m.hit(10., 396.).is_none());
    assert_eq!(first_visible_row(42, 24, 2, 41, 18), 0);
}

#[test]
fn held_grid_preserves_visible_cursor_and_history_origin() {
    // From compact to comfortable, the old grid is two rows taller.
    assert_eq!(first_visible_row(58, 56, 0, 1, 0), 0);
    assert_eq!(first_visible_row(58, 56, 0, 56, 0), 1);
    assert_eq!(first_visible_row(58, 56, 0, 57, 1), 2);
    assert_eq!(first_visible_row(58, 56, 0, 5, 2), 2);
    assert_eq!(first_visible_row(58, 56, 0, 0, 2), 0);
    assert_eq!(first_visible_row(58, 56, 1, 57, 2), 0);
    assert_eq!(first_visible_row(56, 56, 0, 55, 2), 0);
    for fit in [1, 3, 24, 56, 58, 80] {
        for cursor in 0..58 {
            for prior in [0, 1, 20, 57, 120] {
                let top = first_visible_row(58, fit, 0, cursor, prior);
                assert!(top <= cursor && cursor < top + fit);
                assert!(top + fit.min(58) <= 58);
                assert_eq!(first_visible_row(58, fit, 0, cursor, top), top);
            }
        }
    }
}

#[test]
fn terminal_p3_roles_match_previews_and_program_overrides_survive_switches() {
    use crate::terminal_colors::{TerminalColors, p3_ink};
    let (pane, _wire) = TerminalPane::fixture_focus();
    pane.fixture_output(b"X\x1b[31;44mY\x1b[0m\x1b[38;5;70mZ\x1b[0m");
    let theme = FugueTheme::default_light();
    let wide = TerminalColors { contrast: false, display_p3: true, ..Default::default() };
    let plain = TerminalColors { display_p3: false, ..wide };
    let (rows, _, cursor, ..) = pane.snapshot_lines(theme, wide);
    let source = theme.terminal_source(true);
    let preview = theme.terminal_ink(true);
    assert_eq!(cursor.unwrap().color, preview.cursor);
    let cells = &rows[0].cells;
    assert_eq!(cells[0].fg, preview.foreground);
    assert_eq!(cells[1].fg, p3_ink(source.ansi[1]));
    assert_eq!(cells[1].bg, Some(p3_ink(source.ansi[4])));
    assert_eq!(cells[2].fg, p3_ink(source.ansi_256(70)));
    pane.fixture_output(b"\x1b]12;#aa8855\x07");
    pane.select_cells((0, 0), (0, 0));
    let (rows, _, cursor, ..) = pane.snapshot_lines(theme, wide);
    assert_eq!(rows[0].cells[0].fg, preview.selection_foreground);
    assert_eq!(rows[0].display_bg(0), Some(preview.selection));
    assert_eq!(crate::theme::hex(cursor.unwrap().color), 0xb1864c);
    let (rows, _, cursor, ..) = pane.snapshot_lines(theme, plain);
    assert_eq!(crate::theme::hex(cursor.unwrap().color), 0xaa8855);
    assert_eq!(rows[0].cells[1].fg, theme.ansi[1]);
    assert_eq!(rows[0].display_bg(0), Some(theme.selection));
    assert_eq!(pane.selected_text().as_deref(), Some("X"));
}

#[test]
fn osc8_wrapping_and_cell_selection_sources() {
    use crate::terminal_colors::{SelectionSource, TerminalColors};
    let proxy = TermEventProxy {
        title: Default::default(),
        reply_tx: Default::default(),
        dirty_rev: Default::default(),
    };
    let mut term = Term::new(terminal_config(), &TermSize { cols: 20, rows: 6 }, proxy);
    let mut processor: Processor = Processor::new();
    processor.advance(&mut term,b"\x1b]8;;https://example.test/hidden\x1b\\click\x1b]8;;\x1b\\\r\nhttps://example.test/wrapped\r\n\x1b[31;44mA\x1b[0m");
    let pane = TerminalPane {
        id: Uuid::new_v4(),
        block_id: None,
        remote_host_name: None,
        homes: Default::default(),
        reports: Default::default(),
        activity: Default::default(),
        label: Default::default(),
        cwd: Default::default(),
        title: Default::default(),
        program_name: Default::default(),
        exit: Default::default(),
        dirty_rev: Default::default(),
        local_status: None,
        alerts: Default::default(),
        notices: Default::default(),
        input_epoch: Default::default(),
        cursor_activity: Default::default(),
        backend: Default::default(),
        view_grid: Default::default(),
        held_keys: Default::default(),
        wheel: Default::default(),
        selection: Default::default(),
        inner: Arc::new(Mutex::new(TermInner {
            screen_id: Uuid::new_v4(),
            document_id: Uuid::new_v4(),
            focused_views: 0,
            history_capacity: 0,
            alt_history: Default::default(),
            sizes: Default::default(),
            readers: Default::default(),
            term,
            processor,
            cols: 20,
            rows: 6,
        })),
    };
    assert_eq!(
        pane.link_at((1, 0)).as_deref(),
        Some("https://example.test/hidden")
    );
    for cell in [(0, 1), (1, 2)] {
        assert_eq!(
            pane.link_at(cell).as_deref(),
            Some("https://example.test/wrapped")
        );
    }
    assert!(pane.link_at((20, 1)).is_none());
    let theme = FugueTheme::default_light();
    let opts = TerminalColors {
        contrast: false,
        ..Default::default()
    };
    let original = pane.snapshot_lines(theme, opts).0[3].cells[0].clone();
    assert_eq!(original.ch, 'A');
    pane.select_cells((0, 3), (0, 3));
    let inverse = TerminalColors {
        selection_fg: SelectionSource::Background,
        selection_bg: SelectionSource::Foreground,
        ..opts
    };
    let rows = pane.snapshot_lines(theme, inverse).0;
    assert_eq!(rows[3].cells[0].fg, original.bg.unwrap());
    assert_eq!(rows[3].cells[0].bg, original.bg);
    assert_eq!(rows[3].display_bg(0), Some(original.fg));
    assert_eq!(pane.selected_text().as_deref(), Some("A"));
    let at = |x: f32| TerminalCanvasMetrics {
        cell_w: 1., line_h: 1., rows: 4, cols: 10, ..Default::default()
    }.mouse_at(point(px(x), px(3.)));
    let pane = Arc::new(pane);
    assert!(pane
        .report_button(gpui::MouseButton::Left, at(0.), Default::default())
        .is_none());
    {
        let mut guard = pane.inner.lock().unwrap();
        let TermInner {
            term, processor, ..
        } = &mut *guard;
        processor.advance(term, b"\x1b[?1002h\x1b[?1006h");
    }
    let shift = gpui::Modifiers {
        shift: true,
        ..Default::default()
    };
    assert!(pane
        .report_button(gpui::MouseButton::Left, at(0.), shift)
        .is_none());
    assert_eq!(pane.selected_text().as_deref(), Some("A"));
    assert!(pane
        .report_button(gpui::MouseButton::Right, at(0.), shift)
        .is_none());
    assert!(pane
        .report_button(gpui::MouseButton::Right, at(0.), Default::default())
        .is_some());
    assert!(pane
        .report_button(gpui::MouseButton::Middle, at(0.), shift)
        .is_some());
    assert!(!pane.paste("not connected", true));
    assert_eq!(pane.selected_text().as_deref(), Some("A"));
    let mut press = pane
        .report_button(gpui::MouseButton::Left, at(0.), Default::default())
        .unwrap();
    assert!(pane.selected_text().is_none());
    press.motion(at(2.), Default::default());
    press.release(at(2.), Default::default());
}

#[test]
fn selection_preserves_program_paper_and_padding() {
    use crate::palette_options::Edge;
    let (pane, _wire) = TerminalPane::fixture_focus();
    let theme = FugueTheme::default_light();
    for explicit in [false, true] {
        if explicit {
            pane.fixture_output(b"\x1b[48;2;21;48;80m\x1b[2J\x1b[Heditor");
        } else {
            pane.fixture_output(b"shell");
        }
        pane.select_cells((0, 0), (99, 23));
        let (rows, _, _, cols, _) = pane.snapshot_lines(theme, Default::default());
        let paper = explicit.then(|| rgb(0x153050).into());
        for row in &rows {
            assert_eq!(row.highlights.len(), 1);
            assert_eq!(row.display_bg(0), Some(theme.selection));
            assert_eq!(row.cells[0].bg, paper);
            assert_eq!(extend_row(Edge::Extend, row, theme.background), explicit);
        }
        for alt in [false, true] {
            assert_eq!(program_background(&rows, cols, theme.background, alt), paper);
        }
    }
}

#[test]
fn selection_joins_single_cell_colors_and_keeps_default_glass() {
    use crate::terminal_colors::{SelectionSource, TerminalColors};
    let (pane, _wire) = TerminalPane::fixture_focus();
    pane.fixture_output(b"A\x1b[44mB\x1b[0mC");
    pane.select_cells((0, 0), (2, 0));
    let mut paint = PaintData { delegates_background: true, ..Default::default() };
    let options = TerminalColors { selection_bg: SelectionSource::Background, ..Default::default() };
    let theme = FugueTheme::default_light();
    let rows = pane.snapshot_with_search(theme, options, None, false, Some(&mut paint)).0;
    assert_eq!(rows[0].highlights.len(), 3);
    assert_eq!(rows[0].display_bg(0), None);
    assert_eq!(rows[0].display_bg(1), Some(theme.ansi[4]));
    assert_eq!(rows[0].display_bg(2), None);
    for col in 0..3 {
        let corners = selection::corners(&rows, 0, col, col, px(3.));
        assert_eq!(corners.top_left, px(if col == 0 { 3. } else { 0. }));
        assert_eq!(corners.bottom_right, px(if col == 2 { 3. } else { 0. }));
    }
    assert_eq!(pane.selected_text().as_deref(), Some("ABC"));
}

#[test]
fn program_canvas_requires_majority_and_editor_edges() {
    let base: Hsla = gpui::rgb(0x111111).into();
    let blue: Hsla = gpui::rgb(0x2255ff).into();
    let red: Hsla = gpui::rgb(0xe34555).into();
    let row = |color| RenderedRow {
        highlights: vec![],
        clusters: vec![],
        cells: vec![
            RenderedCell {
                ch: ' ',
                fg: base,
                bg: color,
                bold: false,
                italic: false,
                underline: false,
                strikeout: false,
                wide: false,
                wide_spacer: false,
                selected: false,
                search_bg: None,
            };
            5
        ],
    };
    let editor = || row(Some(blue));
    let status = || row(Some(red));
    let blank = || row(None);
    assert_eq!(
        program_background(&[editor(), editor(), status()], 5, base, true),
        Some(blue)
    );
    assert_eq!(
        program_background(&[editor(), editor(), status()], 5, base, false),
        None
    );
    assert_eq!(
        program_background(&[blank(), editor(), editor()], 5, base, true),
        None
    );
    assert_eq!(
        program_background(&[blank(), editor(), editor()], 5, base, false),
        Some(blue)
    );
    assert_eq!(
        program_background(&[editor(), editor(), blank()], 5, base, true),
        None
    );
    assert_eq!(
        program_background(&[status(), editor()], 5, base, true),
        None
    );
    assert_eq!(program_background(&[], 0, base, false), None);
}

#[test]
fn snapshot_keeps_combining_marks_on_their_own_column() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    pane.fixture_output("e\u{301}x\u{301}中\u{301}!".as_bytes());
    let (rows, cursor, ..) = pane.snapshot_lines(FugueTheme::default_light(), Default::default());
    assert_eq!(rows[0].clusters, [(0, "e\u{301}".into()), (1, "x\u{301}".into()), (2, "中\u{301}".into())]);
    assert_eq!(rows[0].cells[4].ch, '!');
    assert_eq!(cursor, (5, 0));
    assert!(rows[1].clusters.is_empty());
}

#[test]
fn cached_segments_include_cell_width_font_decoration_and_scale() {
    let style = GridStyle {
        single_cluster: false,
        size: px(13.),
        advance: px(8.),
        scale: 1.,
        smoothing: false,
    };
    let run = TextRun {
        len: 1,
        font: gpui::font("Consolas"),
        color: rgb(0x112233).into(),
        background_color: None,
        underline: None,
        strikethrough: None,
    };
    let mut line = gpui::ShapedLine::default();
    line.text = "X".into();
    let entry = GridSegment {
        style,
        runs: vec![run.clone()],
        line,
    };
    let runs = std::slice::from_ref(&run);
    assert!(entry.matches(style, runs, "X"));
    assert!(!entry.matches(GridStyle { single_cluster: true, ..style }, runs, "X"));
    assert!(!entry.matches(style, runs, "Y"));
    assert!(!entry.matches(
        GridStyle {
            advance: px(16.),
            ..style
        },
        runs,
        "X"
    ));
    assert!(!entry.matches(
        GridStyle {
            size: px(14.),
            ..style
        },
        runs,
        "X"
    ));
    assert!(!entry.matches(
        GridStyle {
            scale: 1.5,
            ..style
        },
        runs,
        "X"
    ));
    assert!(!entry.matches(
        GridStyle {
            smoothing: true,
            ..style
        },
        runs,
        "X"
    ));
    assert!(!entry.matches(
        style,
        &[TextRun {
            color: rgb(0x445566).into(),
            ..run
        }],
        "X"
    ));
}
