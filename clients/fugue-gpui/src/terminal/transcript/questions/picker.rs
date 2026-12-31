//! Terminal question pickers. A changing highlight is navigation state, not
//! a new form. Keep the tool call, question number and complete options in the identity.
use super::*;
use crate::terminal::agent_prompt::Agent;
use fugue_conversations::dual_track::{
    self as track, PendingQuestion, PendingQuestionItem, PendingQuestionOption,
};
use std::{sync::atomic::AtomicBool, time::Duration};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Picker {
    Claude,
    Cursor,
    Codex,
    Trae,
    Agy,
    CodexAsync,
    TraeAsync,
}
impl Picker {
    pub fn name(self) -> &'static str {
        match self {
            Self::Claude => "Claude Code",
            Self::Cursor => "Cursor",
            Self::Codex | Self::CodexAsync => "Codex",
            Self::Trae | Self::TraeAsync => "TRAE",
            Self::Agy => "Antigravity",
        }
    }
    pub fn asynchronous(self) -> bool {
        matches!(self, Self::CodexAsync | Self::TraeAsync)
    }
    pub fn skip(self) -> bool {
        self != Self::Claude && !self.asynchronous()
    }
    fn matches(self, program: &str) -> bool {
        match self {
            Self::Claude => matches!(program, "claude" | "claude-code"),
            Self::Codex | Self::CodexAsync => program == "codex",
            Self::Trae | Self::TraeAsync => {
                matches!(program, "traex" | "trae" | "trae-cli" | "traecli")
            }
            Self::Cursor => matches!(program, "cursor" | "cursor-agent" | "agent"),
            Self::Agy => matches!(program, "agy" | "antigravity"),
        }
    }
    fn screen(self, text: &str) -> Option<PendingQuestion> {
        match self {
            Self::Cursor => track::cursor_pending_question_on_screen(text),
            Self::Codex | Self::Trae | Self::Agy => numbered(self, text),
            _ => None,
        }
    }
}

#[derive(Default, Debug, Clone, PartialEq, Eq)]
pub(crate) struct Reply {
    pub selected: Vec<usize>,
    pub custom: Option<String>,
}
impl Reply {
    fn valid(&self, q: &Question) -> bool {
        (!self.selected.is_empty() || self.custom.is_some())
            && (q.multi || self.selected.len() <= 1)
            && self.selected.iter().all(|i| *i < q.options.len())
            && self
                .custom
                .as_ref()
                .is_none_or(|s| !s.is_empty() && !s.chars().any(char::is_control))
    }
}

impl Request {
    fn terminal(p: PendingQuestion, thread: &str, screen: bool) -> Option<Self> {
        let picker = match p.picker_kind.as_deref().unwrap_or("claude") {
            "claude" => Picker::Claude,
            "cursor" => Picker::Cursor,
            "agy" => Picker::Agy,
            "codex" => Picker::Codex,
            "traex" => Picker::Trae,
            "codex_async" => Picker::CodexAsync,
            "traex_async" => Picker::TraeAsync,
            _ => return None,
        };
        let start = p.current_question.unwrap_or(0);
        let total = p.total_questions.unwrap_or(p.questions.len());
        if p.tool_use_id.trim().is_empty()
            || p.questions.is_empty()
            || start >= total
            || p.questions.iter().any(|q| {
                q.question.trim().is_empty() || q.options.iter().any(|o| o.label.is_empty())
            })
        {
            return None;
        }
        let questions = p
            .questions
            .into_iter()
            .enumerate()
            .map(|(i, q)| Question {
                id: i.to_string(),
                header: q.header,
                text: q.question,
                custom: true,
                secret: false,
                multi: q.multi_select && !picker.asynchronous(),
                options: q
                    .options
                    .into_iter()
                    .map(|o| Choice {
                        label: o.label,
                        description: o.description,
                    })
                    .collect(),
            })
            .collect();
        Some(Self {
            instance: Uuid::nil(),
            thread: thread.to_owned(),
            id: json!(p.tool_use_id),
            questions,
            picker: Some(picker),
            start,
            total,
            screen,
        })
    }
    pub(crate) fn from_transcript(data: &Value) -> Option<Self> {
        let p = serde_json::from_value(data["pending_question"].clone()).ok()?;
        Self::terminal(p, data["conversation_id"].as_str().unwrap_or(""), false)
    }
    pub(crate) fn from_screen(program: &str, text: &str) -> Option<Self> {
        let picker = [Picker::Codex, Picker::Trae, Picker::Cursor, Picker::Agy]
            .into_iter()
            .find(|p| p.matches(program))?;
        Self::terminal(picker.screen(text)?, "", true)
    }
    pub fn next(&self) -> bool {
        self.picker.is_some_and(Picker::skip)
            && self.questions.len() == 1
            && self.start + 1 < self.total
    }
    pub fn blocks_prompt(&self) -> bool {
        self.picker.is_some_and(|p| !p.asynchronous())
    }
    fn async_text(&self, answers: &[Reply]) -> Option<String> {
        if !self.picker?.asynchronous() || answers.len() != self.questions.len() {
            return None;
        }
        let entries = self
            .questions
            .iter()
            .zip(answers)
            .enumerate()
            .map(|(i, (q, a))| {
                if !a.valid(q) {
                    return None;
                }
                let answer = a.custom.as_deref().or_else(|| {
                    q.options
                        .get(*a.selected.first()?)
                        .map(|o| o.label.as_str())
                })?;
                Some((i, q.text.as_str(), answer))
            })
            .collect::<Option<Vec<_>>>()?;
        Some(fugue_agents::codex_ask::reply_text(
            self.id.as_str()?,
            &entries,
        ))
    }
}

// Codex/TRAE show "Question 1/2 (… unanswered)" above the question.
// Antigravity places its question on the same line, after a colon.
fn numbered(kind: Picker, screen: &str) -> Option<PendingQuestion> {
    let lines: Vec<_> = screen.lines().rev().take(60).map(str::trim).collect();
    let (idx, header) = lines.iter().enumerate().find(|(_, s)| {
        s.get(..9)
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case("question "))
    })?;
    let rest = header[9..].trim_start();
    let token = rest
        .split(|c: char| !c.is_ascii_digit() && c != '/')
        .next()?;
    let (i, n) = token.split_once('/')?;
    let (i, n) = (i.parse::<usize>().ok()?, n.parse::<usize>().ok()?);
    if i == 0 || i > n {
        return None;
    }
    let suffix = rest[token.len()..].trim();
    let agy = kind == Picker::Agy;
    let mut prompt = Vec::new();
    if agy {
        prompt.push(suffix.strip_prefix(':')?.trim());
    } else if !suffix.is_empty() && !suffix.to_lowercase().contains("unanswered") {
        return None;
    }
    let mut options = Vec::new();
    let mut highlighted = None;
    let mut multi = false;
    let mut custom = false;
    let mut footer = false;
    for &row in lines[..idx].iter().rev() {
        if row.is_empty() {
            continue;
        }
        let low = row.to_lowercase();
        if low.contains("esc to")
            || low.contains("enter to")
            || low.contains("optionally, add details in notes")
        {
            footer = true;
            continue;
        }
        if footer {
            if row.starts_with(['›', '❯', '>']) {
                return None;
            }
            continue;
        }
        let mark = row.strip_prefix(['❯', '›', '>', '▶']);
        let raw = mark.unwrap_or(row).trim_start();
        let Some((num, label)) = raw
            .split_once(['.', ')'])
            .and_then(|(a, b)| Some((a.parse::<usize>().ok()?, b.trim())))
        else {
            if options.is_empty() && !custom {
                prompt.push(row)
            }
            continue;
        };
        if custom || num != options.len() + 1 {
            return None;
        }
        let label = if let Some(s) = label.strip_prefix(['☐', '☑', '☒']).or_else(|| {
            ["[ ]", "[x]", "[X]"]
                .iter()
                .find_map(|m| label.strip_prefix(m))
        }) {
            multi = true;
            s.trim_start()
        } else {
            label
        };
        if label.is_empty() {
            return None;
        }
        if mark.is_some() && highlighted.replace(options.len()).is_some() {
            return None;
        }
        let lower = label.to_lowercase();
        if [
            "none of the above",
            "以上都不是",
            "type your answer",
            "other:",
            "其他",
        ]
        .iter()
        .any(|m| lower.starts_with(m))
            || lower == "other"
            || agy && lower.starts_with("other ")
        {
            custom = true;
        } else {
            options.push(PendingQuestionOption {
                label: label.into(),
                description: String::new(),
            });
        }
    }
    let question = prompt.join(" ");
    if question.is_empty() || (options.is_empty() && !custom) || !agy && !custom && !footer {
        return None;
    }
    let id = match kind {
        Picker::Trae => "traex",
        Picker::Agy => "agy",
        _ => "codex",
    };
    let header = if n > 1 {
        format!("{} · {i}/{n}", kind.name())
    } else {
        kind.name().to_owned()
    };
    Some(PendingQuestion {
        tool_use_id: format!(
            "{id}-screen:{i}:{n}:{}",
            track::claude_question_key(&question)
        ),
        picker_kind: Some(id.into()),
        current_question: Some(i - 1),
        total_questions: Some(n),
        highlighted_option: highlighted,
        questions: vec![PendingQuestionItem {
            question,
            header,
            options,
            multi_select: agy && multi,
        }],
    })
}

fn same_text(a: &str, b: &str) -> bool {
    a.chars()
        .filter(|c| !c.is_whitespace())
        .eq(b.chars().filter(|c| !c.is_whitespace()))
}
impl Request {
    fn cursor(&self, i: usize, text: &str) -> Option<usize> {
        let q = self.questions.get(i)?;
        let picker = self.picker?;
        if picker == Picker::Claude {
            return track::claude_picker_cursor_row(text, &track::claude_question_key(&q.text));
        }
        let live = picker.screen(text)?;
        let item = live.questions.first()?;
        if live.current_question.unwrap_or(0) != self.start + i
            || live.total_questions.unwrap_or(1) != self.total
            || !same_text(&item.question, &q.text)
            || item.options.len() != q.options.len()
            || !item
                .options
                .iter()
                .zip(&q.options)
                .all(|(a, b)| same_text(&a.label, &b.label))
        {
            return None;
        }
        live.highlighted_option
    }
    fn keys(&self, i: usize, answer: &Reply, at: usize) -> Option<Vec<Vec<u8>>> {
        let q = self.questions.get(i)?;
        if !answer.valid(q) {
            return None;
        }
        let n = q.options.len();
        let text = answer.custom.as_deref();
        let chunks = match self.picker? {
            Picker::Claude => {
                track::claude_picker_key_chunks(&answer.selected, text, n, q.multi, at)
            }
            Picker::Cursor | Picker::Agy => {
                track::cursor_picker_key_chunks(&answer.selected, text, n, q.multi, at, false)
            }
            Picker::Codex | Picker::Trae => {
                let mut chunks =
                    track::cursor_picker_key_chunks(&answer.selected, text, n, false, at, false);
                if text.is_some() {
                    chunks.insert(chunks.len().checked_sub(2)?, b"\r".to_vec());
                }
                chunks
            }
            _ => return None,
        };
        (!chunks.is_empty()).then_some(chunks)
    }
}

struct Driver<'a> {
    pane: &'a TerminalPane,
    agent: &'a Agent,
    target: Option<&'a Target>,
    request: &'a Request,
    active: &'a AtomicBool,
    epoch: u64,
}
fn pause(ms: u64) {
    std::thread::sleep(Duration::from_millis(ms))
}
impl Driver<'_> {
    fn current(&self) -> bool {
        self.active.load(Ordering::Acquire)
            && self.pane.input_epoch() == self.epoch
            && self.pane.agent().as_ref() == Some(self.agent)
            && self.pane.accepts_input()
            && self.pane.transcript_target().as_ref() == self.target
    }
    fn pending(&self) -> bool {
        if self.request.screen {
            return true;
        }
        self.target
            .and_then(Target::deck_snapshot)
            .is_some_and(|(_, s)| s.questions.as_ref() == Some(self.request))
    }
    fn write(&mut self, bytes: &[u8]) -> bool {
        if !self.current() || !self.pane.agents_input(self.epoch, bytes) {
            return false;
        }
        self.epoch = self.epoch.wrapping_add(1);
        true
    }
    fn wait_row(&self, i: usize, wanted: Option<usize>) -> Option<usize> {
        for _ in 0..20 {
            if !self.current() {
                return None;
            }
            if let Some(row) = self.request.cursor(i, &self.pane.agents_frame(false).text) {
                if wanted.is_none_or(|w| w == row) {
                    return Some(row);
                }
            }
            pause(75);
        }
        None
    }
    fn submit_message(&mut self, text: &str) -> bool {
        if !self.current() || !self.pane.empty_agent_box(self.agent) || !self.pane.bracketed() {
            return false;
        }
        if let Some(Target {
            origin: Origin::Host(client, block),
            ..
        }) = self
            .target
            .filter(|t| matches!(&t.origin,Origin::Host(c,_) if c.supports_submit_prompt()))
        {
            self.pane.note_prompt_submission();
            self.epoch = self.epoch.wrapping_add(1);
            let args = json!({"block_id":block,"text":text,"bracketed":true});
            if !client
                .call_rpc("block.submit_prompt", args)
                .is_ok_and(|v| v["submitted"] == true)
            {
                return false;
            }
        } else {
            if !self.write(format!("\x1b[200~{text}\x1b[201~").as_bytes()) {
                return false;
            }
            pause(150);
            if !self.write(b"\r") {
                return false;
            }
        }
        // A successful write only confirms transport. The matching question
        // must disappear before discarding the user's answers.
        for ms in [350, 800, 1500] {
            pause(ms);
            if !self.current() {
                return false;
            }
            if self
                .target
                .and_then(Target::deck_snapshot)
                .is_some_and(|(_, s)| s.questions.as_ref() != Some(self.request))
            {
                return true;
            }
        }
        false
    }
    fn submit(&mut self, replies: &[Reply], skip: bool) -> bool {
        let req = self.request;
        let Some(picker) = req.picker else {
            return false;
        };
        if !picker.matches(&self.agent.program) || !self.current() || !self.pending() {
            return false;
        }
        if skip {
            return picker.skip() && self.wait_row(0, None).is_some() && self.write(b"\x1b");
        }
        if req.questions.len() != replies.len()
            || !replies.iter().zip(&req.questions).all(|(a, q)| a.valid(q))
        {
            return false;
        }
        if picker.asynchronous() {
            return req
                .async_text(replies)
                .is_some_and(|s| self.submit_message(&s));
        }
        for (i, a) in replies.iter().enumerate() {
            let Some(mut row) = self.wait_row(i, None) else {
                return false;
            };
            if i == 0 && !req.screen && !self.pending() {
                return false;
            }
            let Some(keys) = req.keys(i, a, row) else {
                return false;
            };
            let mut editing = false;
            for (j, key) in keys.iter().enumerate() {
                let last = j + 1 == keys.len();
                if !editing && self.wait_row(i, Some(row)).is_none() {
                    return false;
                }
                match key.as_slice() {
                    b"\x1b[B" => row += 1,
                    b"\x1b[A" => row = row.saturating_sub(1),
                    b"\r" if !last => editing = true, // Codex opens a text editor on Other.
                    b"\r" if editing => {
                        let Some(typed) = a.custom.as_deref() else {
                            return false;
                        };
                        let key = track::claude_question_key(typed);
                        if !(0..12).any(|_| {
                            if !self.current() {
                                return false;
                            }
                            let screen = self.pane.agents_frame(false).text;
                            if screen
                                .chars()
                                .filter(|c| !c.is_whitespace())
                                .collect::<String>()
                                .contains(&key)
                            {
                                return true;
                            }
                            pause(75);
                            false
                        }) {
                            return false;
                        }
                    }
                    b"\r" | b" " => {}
                    _ => {
                        if key.iter().any(|b| b.is_ascii_control()) {
                            return false;
                        }
                        if editing {
                            let screen = self.pane.agents_frame(false).text;
                            let key = track::claude_question_key(&req.questions[i].text);
                            if req.cursor(i, &screen).is_some()
                                || !screen
                                    .chars()
                                    .filter(|c| !c.is_whitespace())
                                    .collect::<String>()
                                    .contains(&key)
                            {
                                return false;
                            }
                        }
                        editing = true;
                    }
                }
                if !self.write(key) {
                    return false;
                }
                pause(if key == b"\r" {
                    220
                } else if key.len() > 3 {
                    160
                } else {
                    70
                });
            }
        }
        if picker == Picker::Claude && (replies.len() > 1 || req.questions[0].multi) {
            for _ in 0..14 {
                if !self.current() {
                    return false;
                }
                if track::claude_review_on_screen(&self.pane.agents_frame(false).text) {
                    return self.write(b"\r");
                }
                pause(85);
            }
            return replies.len() == 1;
        }
        true
    }
}

impl TerminalPane {
    pub(crate) fn answer_picker(
        &self,
        target: Option<&Target>,
        agent: &Agent,
        epoch: u64,
        active: &AtomicBool,
        request: &Request,
        replies: &[Reply],
        skip: bool,
    ) -> bool {
        Driver {
            pane: self,
            agent,
            target,
            request,
            active,
            epoch,
        }
        .submit(replies, skip)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const CODEX:&str="Question 1/2 (2 unanswered)\nWhich part?\n› 1. Header\n  2. Corners\n  3. None of the above\nEnter to submit";
    fn answer(indices: &[usize], text: Option<&str>) -> Reply {
        Reply {
            selected: indices.to_vec(),
            custom: text.map(str::to_owned),
        }
    }
    #[test]
    fn stepped_identity_excludes_cursor_but_includes_position_choices_and_title() {
        let q = Request::from_screen("codex", CODEX).unwrap();
        assert!(q.next());
        assert_eq!(q.questions[0].options.len(), 2);
        assert_eq!(q.cursor(0, CODEX), Some(0));
        let moved = CODEX.replace('›', " ").replace("  2.", "› 2.");
        assert_eq!(Request::from_screen("codex", &moved), Some(q.clone()));
        assert_eq!(q.cursor(0, &moved), Some(1));
        for s in [
            CODEX.replace("1/2", "2/2"),
            CODEX.replace("part", "project"),
            CODEX.replace("Corners", "Footer"),
        ] {
            assert_eq!(q.cursor(0, &s), None);
        }
        assert_eq!(
            q.keys(0, &answer(&[0], None), 1).unwrap(),
            [b"\x1b[A".as_slice(), b"\r"]
        );
        assert_eq!(
            q.keys(0, &answer(&[], Some("定制")), 1).unwrap(),
            [b"\x1b[B".as_slice(), b"\r", "定制".as_bytes(), b"\r"]
        );
        assert!(q.keys(0, &answer(&[], Some("bad\x1b")), 1).is_none());
        assert!(q.keys(0, &answer(&[4], None), 1).is_none());
        assert!(Request::from_screen("codex", &format!("{CODEX}\n› follow-up")).is_none());
        assert!(
            Request::from_screen("traex", &CODEX.replace("None of the above", "以上都不是"))
                .is_some()
        );
    }
    #[test]
    fn claude_multi_and_cursor_multi_have_distinct_completion_rows() {
        let data = json!({"pending_question":{"tool_use_id":"one","questions":[{"multi_select":true,"question":"Pick a theme?","options":[{"label":"Light"},{"label":"Dark"}]}]}});
        let q = Request::from_transcript(&data).unwrap();
        assert_eq!(q.picker, Some(Picker::Claude));
        assert!(q.params("block", &["Dark".into()]).is_none());
        let down = b"\x1b[B".as_slice();
        assert_eq!(
            q.keys(0, &answer(&[0, 1], Some("Blue")), 0).unwrap(),
            [b" ".as_slice(), down, b" ", down, b"Blue", down, b"\r"]
        );
        let agy = Request::from_screen(
            "agy",
            "Question 1/1: Pick a theme?\n> 1. [ ] Light\n  2. [ ] Dark\n  3. Other\nEsc to skip",
        )
        .unwrap();
        assert!(agy.questions[0].multi && !agy.next());
        assert_eq!(
            agy.keys(0, &answer(&[0, 1], None), 0).unwrap(),
            [b" ".as_slice(), down, b"\r"]
        );
        let cursor=Request::from_screen("cursor-agent","│ Theme │\n│ Question 1 of 2 │\n│ 1. Pick a theme? (multi-select) │\n│ [ ] Light │\n│ › [ ] Dark │\n│ [ ] Other: (type to answer) │\n│ ↑/↓ option · ←/→ question · Space select · Enter next/submit · Esc to skip │\n→ Answer questions (Enter to select/next, Esc to skip)").unwrap();
        assert_eq!(cursor.picker, Some(Picker::Cursor));
        assert!(cursor.next() && cursor.questions[0].multi);
        assert_eq!(
            cursor.keys(0, &answer(&[0], Some("Blue")), 1).unwrap(),
            [b"\x1b[A".as_slice(), b" ", down, down, b"Blue", b"\r"]
        );
    }
    #[test]
    fn async_answers_keep_the_original_call_and_are_not_navigation_or_approval() {
        let mut data = json!({"source":"track_a_app_server","conversation_id":"thread","composer":{"thread_id":"thread"},
            "pending_question":{"picker_kind":"codex_async","tool_use_id":"ask-17","questions":[{"question":"主题","options":[{"label":"浅色"}]},{"question":"Anything else?"}]}});
        let q = super::super::super::composer::Snapshot::read(&data)
            .questions
            .unwrap();
        assert!(!q.blocks_prompt() && !q.picker.unwrap().skip());
        let entries = [answer(&[0], None), answer(&[], Some("边缘"))];
        let text = q.async_text(&entries).unwrap();
        let parsed = fugue_agents::codex_ask::parse_reply(&text).unwrap();
        assert_eq!(parsed.len(), 2);
        assert_eq!(parsed[0].answer, "浅色");
        assert_eq!(parsed[1].call_id, "ask-17");
        assert_eq!(parsed[1].index, 1);
        assert_eq!(parsed[1].answer, "边缘");
        assert!(q.async_text(&entries[..1]).is_none());
        assert!(q.keys(0, &entries[0], 0).is_none());
        data["pending_question"]["picker_kind"] = json!("invalid");
        assert!(Request::from_transcript(&data).is_none());
    }
    #[test]
    fn only_a_live_matching_picker_may_receive_escape() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        pane.fixture_output(CODEX.replace('\n', "\r\n").as_bytes());
        let q = Request::from_screen("codex", CODEX).unwrap();
        let agent = pane.agent().unwrap();
        let active = AtomicBool::new(true);
        let epoch = pane.input_epoch();
        assert!(!pane.answer_picker(None, &agent, epoch, &AtomicBool::new(false), &q, &[], true));
        assert!(!pane.answer_picker(None, &agent, epoch, &active, &q, &[], false));
        assert!(pane.answer_picker(None, &agent, epoch, &active, &q, &[], true));
        assert!(!pane.answer_picker(None, &agent, epoch, &active, &q, &[], true));
        pane.expect_input(&mut wire, &[b"\x1b"]);
    }
}
