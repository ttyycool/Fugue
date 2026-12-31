//! Tests: a terminal that runs an agent with a queue of typed prompts, as far as the queue and the
//! input box go: Antigravity 1.6.4, Cursor CLI 2026.12.15, Claude Code 2.1.358 (2026-12-28).

use crate::interrupt::LastPrompt;
use crate::ServerBridge;
use fugue_protocol::{BlockSnapshot, SessionSnapshot};
use parking_lot::Mutex;
use serde_json::json;
use std::sync::Arc;
use std::time::{Duration, Instant};

pub(crate) struct QueueTerminal {
    pub id: String,
    pub agent: &'static str,
    pub last: Arc<LastPrompt>,
    /// Cursor, interrupted before its answer: the prompt is back in the bar.
    pub early: bool,
    /// Enter starts nothing.
    pub stuck: bool,
    /// Empty rows under what the agent draws: a new conversation in a tall window.
    pub empty_rows: usize,
    /// How long it does not get to an interrupt's key, nor to what is written after it.
    pub stalls: Duration,
    pub inside: Mutex<Inside>,
}

#[derive(Default)]
pub(crate) struct Inside {
    pub working: bool,
    pub interrupted: bool,
    pub input: String,
    pub queue: Vec<String>,
    /// The turns' prompts, as the agent's log has them.
    pub turns: Vec<String>,
    pub writes: Vec<String>,
    /// Written since the interrupt it has not got to, and when it does.
    unread: Option<(Instant, Vec<String>)>,
}

impl QueueTerminal {
    pub fn new(agent: &'static str, id: &str) -> Self {
        Self { id: format!("block:{id}"), agent, last: Default::default(), early: false, stuck: false, empty_rows: 0, stalls: Duration::ZERO, inside: Default::default() }
    }

    /// Sent as every client sends one.
    pub fn send(&self, text: &str) {
        crate::agent_input::submit_prompt_text(self, &self.id, text, None, &crate::agent_input::SubmitTiming::immediate()).unwrap();
    }

    /// At work on "build it" with `queue` typed after it; what was typed for that is forgotten.
    pub fn busy_with(self, queue: &[&str]) -> Self {
        self.send("build it");
        queue.iter().for_each(|text| self.send(text));
        self.inside.lock().writes.clear();
        self
    }

    pub fn turns(&self) -> Vec<String> {
        self.read_late();
        self.inside.lock().turns.clone()
    }

    pub fn input(&self) -> String {
        self.read_late();
        self.inside.lock().input.clone()
    }

    pub fn writes(&self) -> Vec<String> {
        self.inside.lock().writes.clone()
    }

    /// The turn ends normally: the agent takes up its queue by itself.
    pub fn ends(&self) {
        let mut inside = self.inside.lock();
        self.take_queue(&mut inside);
    }

    fn take_queue(&self, inside: &mut Inside) {
        let taken: Vec<String> = if self.agent == "cursor" { inside.queue.drain(..inside.queue.len().min(1)).collect() } else { inside.queue.drain(..).collect() };
        (inside.working, inside.interrupted) = (!taken.is_empty(), false);
        if !taken.is_empty() {
            inside.turns.push(taken.join("\n"));
        }
    }

    fn key(&self, inside: &mut Inside, data: &str) {
        match data {
            "\r" if self.stuck => {}
            "\r" if inside.input.is_empty() => {
                if self.agent == "cursor" && !inside.queue.is_empty() {
                    self.take_queue(inside);
                }
            }
            "\r" => {
                let text = std::mem::take(&mut inside.input).trim_end().to_string();
                if inside.working {
                    inside.queue.push(text);
                } else {
                    inside.turns.push(text);
                    (inside.working, inside.interrupted) = (true, false);
                }
            }
            "\x03" => {
                (inside.working, inside.interrupted) = (false, true);
                match self.agent {
                    "agy" if !inside.queue.is_empty() => inside.input = inside.queue.drain(..).collect::<Vec<_>>().join("\n"),
                    "claude" => self.take_queue(inside),
                    "cursor" if self.early => inside.input = inside.turns.pop().unwrap_or_default(),
                    _ => {}
                }
            }
            "\x1b[A" if self.agent != "cursor" => inside.input = inside.queue.drain(..).collect::<Vec<_>>().join("\n"),
            "\x1bm" if self.agent == "agy" => self.take_queue(inside),
            "\x1b[13;5u" if self.agent == "claude" => self.take_queue(inside),
            back if back.chars().all(|c| c == '\x7f') => {
                let kept = inside.input.chars().count().saturating_sub(back.len());
                inside.input = inside.input.chars().take(kept).collect();
            }
            text => inside.input.push_str(text),
        }
    }

    /// Gets to what was written while it stood still. Cursor takes all it reads at once as text.
    fn read_late(&self) {
        let mut inside = self.inside.lock();
        let Some((_, written)) = inside.unread.take_if(|(at, _)| Instant::now() >= *at) else { return };
        if self.agent == "cursor" && written.len() > 1 {
            let enter = written.last().is_some_and(|w| w == "\r");
            inside.input.push_str(written.concat().trim_end_matches('\r'));
            if enter {
                self.key(&mut inside, "\r");
            }
            return;
        }
        written.iter().for_each(|data| self.key(&mut inside, data));
    }

    fn screen(&self) -> String {
        self.read_late();
        let inside = self.inside.lock();
        let mut rows: Vec<String> = vec!["an answer".into()];
        let lines: Vec<&str> = inside.input.split('\n').collect();
        let cursor;
        if self.agent == "cursor" {
            if !inside.queue.is_empty() {
                rows.push(" ┌─ follow-ups ──────────┐".into());
                rows.extend(inside.queue.iter().map(|q| format!(" │ ○ {} │", q.lines().next().unwrap())));
                rows.push(format!(" │ {} │", if inside.input.is_empty() { "enter steer · ↑ select/edit · esc cancel" } else { "↑ to edit" }));
                rows.push(" └───────────────────────┘".into());
            }
            let stop = if inside.working { "     ctrl+c to stop" } else { "" };
            cursor = rows.len() + lines.len();
            if inside.input.is_empty() {
                rows.push(format!("  \x1b[2m→ \x1b[0m\x1b[7mA\x1b[0m\x1b[2mdd a follow-up{stop}\x1b[0m"));
            } else {
                rows.push(format!("  → {}\x1b[2m{stop}\x1b[0m", lines[0]));
                rows.extend(lines[1..].iter().map(|l| format!("    {l}")));
            }
            rows.push("  Some Model · 6%".into());
        } else {
            let (mark, agy) = if self.agent == "agy" { (">", true) } else { ("❯", false) };
            if inside.working && agy {
                rows.extend(["⢿ Working... 3s".into(), "└ Tip: Use /tasks to see background tasks.".into()]);
            }
            if inside.interrupted {
                rows.push("  ⎿  Interrupted · What should the agent do instead?".into());
            }
            if let Some((last, first)) = inside.queue.split_last() {
                let drawn = |q: &str, end: &str| format!("{} {}{end}", if agy { "▸" } else { mark }, q.replace('\n', "\n  "));
                rows.extend(first.iter().map(|q| drawn(q, "")));
                rows.push(drawn(last, if agy { " (alt+m to send immediately)" } else { "\n  ⎿  Queued · ctrl+enter to send now" }));
            }
            rows.push("─".repeat(60));
            // The box is six rows high: what is over them is scrolled out.
            let above = lines.len().saturating_sub(6);
            if above > 0 && !agy {
                *rows.last_mut().unwrap() = format!("─── ↑ {above} more {}", "─".repeat(40));
            }
            if above > 0 && agy {
                rows.push(format!("> ↑ {above} more lines"));
            }
            rows.extend(lines.iter().enumerate().skip(above).map(|(i, l)| format!("{} {l}", if i == 0 { mark } else { " " })));
            if inside.input.is_empty() {
                let hint = if agy { "Auto mode: edits auto-approved" } else { "Press up to edit queued messages" };
                let shown = agy || !inside.queue.is_empty();
                *rows.last_mut().unwrap() = format!("{mark} \x1b[38;5;8m{}\x1b[0m", if shown { hint } else { "" });
            }
            cursor = rows.join("\n").lines().count();
            rows.push("─".repeat(60));
            rows.push("  status".into());
        }
        format!("{}{}\x1b[{cursor};3H", rows.join("\n"), "\n".repeat(self.empty_rows))
    }
}

impl ServerBridge for QueueTerminal {
    fn list_sessions(&self) -> Vec<SessionSnapshot> {
        Vec::new()
    }

    fn get_block(&self, id: &str) -> Option<BlockSnapshot> {
        let inside = self.inside.lock();
        (id == self.id).then(|| {
            serde_json::from_value(json!({
                "block_id": self.id, "window_id": "window:a", "session_id": "session:a", "title": "", "label": null,
                "program_name": self.agent, "cwd": "/w", "cols": 60, "rows": 30, "cell_width": 0, "cell_height": 0, "pid": 1,
                "foreground_group": 2, "starting": false, "exited": null, "output_seq": 0, "statuses": {}, "agent": self.agent,
                "activity": { "v": 1, "rev": 1, "phase": if inside.working { "working" } else { "idle" }, "since_ms": 0,
                              "turn": inside.turns.len(), "seen": true, "source": "log", "confidence": "derived" }
            }))
            .unwrap()
        })
    }

    fn create_block(&self, _: Option<&str>, _: Option<&str>, _: Option<Vec<String>>, _: Option<String>) -> anyhow::Result<BlockSnapshot> {
        anyhow::bail!("no")
    }

    fn write_block(&self, _: &str, data: &[u8]) -> anyhow::Result<()> {
        self.last.note_input();
        self.read_late();
        let data = String::from_utf8_lossy(data).into_owned();
        let mut inside = self.inside.lock();
        inside.writes.push(data.clone());
        if let Some((_, unread)) = &mut inside.unread {
            unread.push(data);
        } else if data == "\x03" && !self.stalls.is_zero() {
            inside.unread = Some((Instant::now() + self.stalls, vec![data]));
        } else {
            self.key(&mut inside, &data);
        }
        Ok(())
    }

    fn resize_block(&self, _: &str, _: u16, _: u16) -> anyhow::Result<()> {
        Ok(())
    }

    fn capture_plain(&self, id: &str, _: bool) -> anyhow::Result<String> {
        self.capture_viewport(id, false)
    }

    fn capture_viewport(&self, _: &str, _: bool) -> anyhow::Result<String> {
        Ok(crate::agent_screen::vt_rows(&self.screen()).0)
    }

    fn capture_vt(&self, _: &str) -> anyhow::Result<Vec<u8>> {
        Ok(self.screen().into_bytes())
    }

    fn subscribe_raw_output(&self, _: &str) -> anyhow::Result<tokio::sync::broadcast::Receiver<Vec<u8>>> {
        anyhow::bail!("no")
    }

    fn last_prompt(&self, _: &str) -> Option<Arc<LastPrompt>> {
        Some(Arc::clone(&self.last))
    }
}
