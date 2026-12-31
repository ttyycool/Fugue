//! Tests: a terminal that runs a Claude Code as far as its input box goes (2.1.354): typed and
//! deleted text, a long text scrolled inside the box, a paste shown as a token, and the prompt put
//! back by an interrupt before the answer.

use crate::interrupt::LastPrompt;
use crate::ServerBridge;
use fugue_protocol::{BlockActivity, BlockSnapshot, LayoutNode, Phase, SessionSnapshot, WindowSnapshot};
use parking_lot::Mutex;
use serde_json::json;
use std::sync::Arc;
use std::time::{Duration, Instant};

pub(crate) const ID: &str = "block:claude";

#[derive(Default)]
pub(crate) struct Inside {
    /// The input, a character or a paste's token each.
    pub input: Vec<String>,
    /// The prompt it works on and has not begun to answer.
    pub running: Option<Vec<String>>,
    /// The interrupted prompt and when it is back in the box.
    pub returning: Option<(Instant, Vec<String>)>,
    pub prompts: Vec<String>,
    pub writes: Vec<String>,
}

#[derive(Default)]
pub(crate) struct ClaudeTerminal {
    pub inside: Mutex<Inside>,
    pub last: Arc<LastPrompt>,
    pub trigger_writes: Mutex<Vec<bool>>,
    /// How long after the interrupt the prompt is back.
    pub returns_after: Duration,
    /// Backspaces do nothing.
    pub stuck: bool,
    /// Shown in the place of everything: a dialog.
    pub instead: Option<&'static str>,
    /// Shown so from an interrupt on, the cursor at its end.
    pub instead_then: Option<&'static str>,
    /// Claude Code's own words in the empty box, faint: it holds a message in its queue.
    pub hint: &'static str,
    /// The agent it says it is ("claude" when empty), and from an interrupt on.
    pub agent: &'static str,
    pub agent_then: &'static str,
    /// It asks the user something from an interrupt on.
    pub asks_then: bool,
}

impl ClaudeTerminal {
    pub fn input(&self) -> String {
        self.settle();
        self.inside.lock().input.concat()
    }

    pub fn prompts(&self) -> Vec<String> {
        self.inside.lock().prompts.clone()
    }

    pub fn writes(&self) -> Vec<String> {
        self.inside.lock().writes.clone()
    }

    /// Typed by the user in the terminal (not among `writes`).
    pub fn typed(&self, text: &str) {
        self.write_block(ID, text.as_bytes()).unwrap();
        self.inside.lock().writes.pop();
    }

    /// Sent as every client sends one, through the server; what was typed for it is forgotten.
    pub fn sent(&self, text: &str, bracketed: Option<bool>) {
        crate::agent_input::submit_prompt_text(self, ID, text, bracketed, &crate::agent_input::SubmitTiming::immediate()).unwrap();
        self.inside.lock().writes.clear();
    }

    /// The interrupted prompt is back once its time has come, unless something was typed.
    fn settle(&self) {
        let mut inside = self.inside.lock();
        if inside.returning.as_ref().is_some_and(|(at, _)| Instant::now() >= *at) {
            let (_, units) = inside.returning.take().unwrap();
            if inside.input.is_empty() {
                inside.input = units;
            }
        }
    }

    fn screen(&self) -> String {
        if let Some(instead) = self.instead.or(self.instead_then.filter(|_| self.stopped())) {
            return format!("{instead}\x1b[{};1H", instead.lines().count());
        }
        let mut text = self.input();
        if text.is_empty() && !self.hint.is_empty() {
            text = format!("\x1b[2m{}\x1b[0m", self.hint);
        }
        let lines: Vec<&str> = text.split('\n').collect();
        let above = lines.len().saturating_sub(7);
        let rule = if above > 0 { format!("─── ↑ {above} more {}", "─".repeat(62)) } else { "─".repeat(80) };
        let mut rows = vec!["❯ an earlier prompt".to_string(), String::new(), "⏺ an answer".to_string(), String::new(), rule];
        rows.extend(lines.iter().enumerate().skip(above).map(|(i, line)| format!("{} {line}", if i == 0 { "❯" } else { " " })));
        rows.push("─".repeat(80));
        rows.push("  ⏵⏵ auto mode on".into());
        // The cursor in the last row of the text.
        format!("{}\x1b[{};3H", rows.join("\n"), rows.len() - 2)
    }

    fn stopped(&self) -> bool {
        self.inside.lock().writes.iter().any(|w| w == "\x03" || w == "\x1b")
    }
}

impl ServerBridge for ClaudeTerminal {
    fn list_sessions(&self) -> Vec<SessionSnapshot> {
        let block = self.get_block(ID).unwrap();
        let window = WindowSnapshot {
            window_id: block.window_id.clone(),
            session_id: block.session_id.clone(),
            label: String::new(),
            focused_block_id: ID.into(),
            layout: LayoutNode::Terminal { block_id: ID.into() },
            floating: Vec::new(),
            zoomed_block_id: None,
            blocks: vec![block.clone()],
            activity: None,
            muted: false,
            recent_focus: Vec::new(),
        };
        vec![SessionSnapshot {
            session_id: block.session_id,
            label: "Work".into(),
            cwd: "/".into(),
            active_window_id: Some(window.window_id.clone()),
            revision: 0,
            windows: vec![window],
        }]
    }
    fn get_block(&self, id: &str) -> Option<BlockSnapshot> {
        let stopped = self.stopped();
        let agent = [self.agent_then, self.agent, "claude"].into_iter().skip(usize::from(!stopped)).find(|a| !a.is_empty()).unwrap();
        let phase = if self.asks_then && stopped { Phase::Blocked } else { Phase::Working };
        (id == ID).then(|| {
            serde_json::from_value(json!({
                "block_id": ID, "window_id": "window:w1", "session_id": "session:work", "title": agent, "label": null,
                "program_name": agent, "agent": agent, "cwd": "/w", "cols": 80, "rows": 24, "cell_width": 8, "cell_height": 16,
                "pid": 1, "foreground_group": 1, "starting": false, "exited": null, "output_seq": 0, "statuses": {},
                "activity": BlockActivity { phase, ..BlockActivity::idle(0) }
            }))
            .unwrap()
        })
    }
    fn create_block(&self, _: Option<&str>, _: Option<&str>, _: Option<Vec<String>>, _: Option<String>) -> anyhow::Result<BlockSnapshot> {
        anyhow::bail!("not in these tests")
    }
    fn write_block(&self, _: &str, data: &[u8]) -> anyhow::Result<()> {
        self.settle();
        self.last.note_input();
        self.trigger_writes.lock().push(crate::agent_input::is_trigger_input(ID));
        let data = String::from_utf8_lossy(data).into_owned();
        let mut inside = self.inside.lock();
        inside.writes.push(data.clone());
        if self.instead.is_some() {
            return Ok(());
        }
        if let Some(text) = data.strip_prefix("\x1b[200~").and_then(|t| t.strip_suffix("\x1b[201~")) {
            let token = if text.ends_with(".png") { "[Image #1]".into() } else { format!("[Pasted text #1 +{} lines]", text.matches('\n').count()) };
            inside.input.push(token);
            return Ok(());
        }
        for c in data.chars() {
            match c {
                '\r' if inside.input.is_empty() => {}
                '\r' => {
                    let units = std::mem::take(&mut inside.input);
                    inside.prompts.push(units.concat());
                    inside.running = Some(units);
                }
                '\x03' | '\x1b' => {
                    if let Some(units) = inside.running.take() {
                        inside.returning = Some((Instant::now() + self.returns_after, units));
                    }
                }
                '\x7f' if self.stuck => {}
                '\x7f' => drop(inside.input.pop()),
                c => inside.input.push(c.into()),
            }
        }
        Ok(())
    }
    fn resize_block(&self, _: &str, _: u16, _: u16) -> anyhow::Result<()> {
        Ok(())
    }
    fn capture_plain(&self, _: &str, _: bool) -> anyhow::Result<String> {
        Ok(self.screen())
    }
    fn capture_viewport(&self, _: &str, _: bool) -> anyhow::Result<String> {
        Ok(self.screen().rsplit_once('\x1b').unwrap().0.replace("\x1b[2m", "").replace("\x1b[0m", ""))
    }
    fn capture_vt(&self, _: &str) -> anyhow::Result<Vec<u8>> {
        Ok(self.screen().into_bytes())
    }
    fn subscribe_raw_output(&self, _: &str) -> anyhow::Result<tokio::sync::broadcast::Receiver<Vec<u8>>> {
        anyhow::bail!("not in these tests")
    }
    fn last_prompt(&self, id: &str) -> Option<Arc<LastPrompt>> {
        (id == ID).then(|| Arc::clone(&self.last))
    }
}
