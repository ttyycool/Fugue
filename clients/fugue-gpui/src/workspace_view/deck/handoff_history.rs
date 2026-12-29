//! Keep on-screen history independent of the optional summary sent to a new CLI.
use super::*;
use unicode_segmentation::UnicodeSegmentation;

pub(super) fn request(text: &str) -> Option<&str> {
    let trimmed = text.trim();
    let mark = if trimmed.starts_with("[Context handoff from ") {
        "\n[Current request]"
    } else if trimmed.starts_with("[上下文交接 · 来自 ") {
        "\n[当前请求]"
    } else {
        return None;
    };
    let user = trimmed.rsplit_once(mark)?.1.trim();
    (!user.is_empty()).then_some(user)
}

pub(super) fn summary(
    text: &str,
    agent: &str,
    title: &str,
    id: Option<&str>,
    path: Option<&str>,
    turns: &[Message],
) -> String {
    let mut recent = turns
        .iter()
        .rev()
        .filter(|m| !m.provisional() && m.dialogue() && !m.text.trim().is_empty())
        .take(4)
        .collect::<Vec<_>>();
    if recent.is_empty() {
        return text.to_owned();
    }
    recent.reverse();
    let title = title.trim();
    let mut lines = vec![if title.is_empty() {
        format!("[Context handoff from {agent}]")
    } else {
        format!("[Context handoff from {agent}: {title}]")
    }];
    let clean = |s: &str| !s.trim().is_empty();
    let path = path.filter(|s| clean(s));
    let id = id.filter(|s| clean(s)).or_else(|| {
        static UUID: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
        UUID.get_or_init(|| {
            regex::Regex::new("(?i)[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}").unwrap()
        })
        .find_iter(path?)
        .last()
        .map(|m| m.as_str())
    });
    if id.is_some() || path.is_some() {
        let mut origin = format!("Previous agent: {agent}");
        if let Some(id) = id {
            origin.push_str(&format!(" · Conversation ID: {}", id.trim()))
        }
        if let Some(path) = path {
            origin.push_str(&format!(" · Full log: {}", path.trim()))
        }
        lines.push(origin);
        lines.push("Below is a summary of the last few turns. If you need more context, read the conversation identified above.".into());
    }
    for m in recent {
        let role = if m.is_user() { "User" } else { "Assistant" };
        let raw = if m.is_user() {
            request(&m.text).unwrap_or(&m.text)
        } else {
            &m.text
        };
        let cleaned = raw
            .trim()
            .split('\n')
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join("\n");
        let mut graphemes = cleaned.graphemes(true);
        let mut part = graphemes.by_ref().take(420).collect::<String>();
        if graphemes.next().is_some() {
            part.push('…')
        }
        lines.push(format!("{role}: {part}"));
    }
    lines.push(String::new());
    lines.push("[Current request]".into());
    lines.push(text.to_owned());
    lines.join("\n")
}

#[derive(Clone)]
pub(super) struct Switch {
    pub(super) from: String,
    pub(super) label: String,
}
impl Switch {
    pub(super) fn new(from: &str, to: &str) -> Self {
        Self {
            from: from.to_owned(),
            label: format!("{from}  →  {to}"),
        }
    }
}
#[derive(Clone)]
pub(super) struct Segment {
    pub(super) turns: Vec<Message>,
    switch: Switch,
}
pub(super) fn append(segments: &mut Vec<Segment>, turns: &[Message], from: &str, to: &str) {
    let mut recent = turns
        .iter()
        .rev()
        .filter(|m| {
            !m.provisional()
                && (!m.text.trim().is_empty() || m.sequence().is_some() || !m.images.is_empty())
        })
        .take(120)
        .cloned()
        .collect::<Vec<_>>();
    if recent.is_empty() {
        return;
    }
    recent.reverse();
    segments.push(Segment {
        turns: recent,
        switch: Switch::new(from, to),
    });
    segments.drain(..segments.len().saturating_sub(8));
}
pub(super) fn divider(label: &str, p: Palette) -> impl IntoElement {
    let line = || div().h(px(1.)).flex_1().bg(p.ink.opacity(0.09));
    div()
        .w_full()
        .flex()
        .items_center()
        .gap(px(10.))
        .child(line())
        .child(
            div()
                .text_size(px(11.))
                .text_color(p.tertiary())
                .child(label.to_owned()),
        )
        .child(line())
}
impl Conversation {
    pub(super) fn earlier_agent(&self, row: usize) -> Option<&str> {
        self.carried
            .iter()
            .find(|(end, _)| row < *end)
            .map(|(_, switch)| switch.from.as_str())
    }
}
impl Agents {
    pub(super) fn current_turns(&self) -> &[Message] {
        self.thread
            .messages
            .get(self.thread.carried.last().map_or(0, |m| m.0)..)
            .unwrap_or_default()
    }
    pub(super) fn with_carried_history(&mut self, mut messages: Vec<Message>) -> Vec<Message> {
        for msg in messages.iter_mut().filter(|m| m.is_user()) {
            if let Some(text) = request(&msg.text) {
                msg.text = text.to_owned()
            }
        }
        self.thread.carried.clear();
        let Some(segments) = self
            .selection
            .and_then(|key| self.pending.switches.history.get(&key))
        else {
            return messages;
        };
        let mut all = Vec::new();
        for segment in segments {
            all.extend_from_slice(&segment.turns);
            self.thread
                .carried
                .push((all.len(), segment.switch.clone()));
        }
        all.append(&mut messages);
        all
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn msg(text: &str) -> Message {
        Message {
            id: String::new(),
            images: Vec::new(),
            role: Role::User,
            text: text.to_owned(),
        }
    }
    #[test]
    fn both_formats_only_collapse_genuine_user_handoffs() {
        assert_eq!(
            request(" [上下文交接 · 来自 A「x」]\n[当前请求]\n第一步\n[当前请求]\n第二步"),
            Some("第二步")
        );
        assert!(request("a note\n[Current request]\nordinary text").is_none());
        assert!(request("[Context handoff from A]\n[Current request]\n ").is_none());
    }
    #[test]
    fn carry_only_four_nonempty_turns_with_log_identity_and_grapheme_limit() {
        let emoji = "👩‍💻";
        let turns = [
            msg("old"),
            msg(""),
            msg("Hello\n\nthere"),
            msg("[Context handoff from X]\nUser: private\n[Current request]\nTask"),
            Message {
                id: String::new(),
                images: Vec::new(),
                role: Role::Assistant(None),
                text: "Response".into(),
            },
            msg(&emoji.repeat(421)),
        ];
        let id = "0a09aaff-aaaa-aaaa-bbbb-71aa0a33912f";
        let path = format!(r"D:\work\rollout-{id}.jsonl");
        let s = summary("next", "Codex", " Test ", None, Some(&path), &turns);
        assert!(s.starts_with(&format!("[Context handoff from Codex: Test]\nPrevious agent: Codex · Conversation ID: {id} · Full log: {path}\n")));
        assert!(s.contains("User: Hello\nthere\nUser: Task\nAssistant: Response\nUser: "));
        assert!(!s.contains("old") && !s.contains("private"));
        assert_eq!(s.matches(emoji).count(), 420);
        assert!(s.ends_with("…\n\n[Current request]\nnext"));
        assert_eq!(request(&s), Some("next"));
        assert_eq!(summary("only", "X", "", None, None, &[]), "only");
    }
    #[test]
    fn carried_rows_use_the_original_agent_even_after_multiple_switches() {
        let t = Conversation {
            carried: vec![
                (2, Switch::new("Claude Code", "Codex")),
                (5, Switch::new("Codex", "Claude Code")),
            ],
            ..Default::default()
        };
        assert_eq!(t.earlier_agent(0), Some("Claude Code"));
        assert_eq!(t.earlier_agent(1), Some("Claude Code"));
        assert_eq!(t.earlier_agent(2), Some("Codex"));
        assert_eq!(t.earlier_agent(4), Some("Codex"));
        assert_eq!(t.earlier_agent(5), None);
    }
    #[test]
    fn carried_segments_preserve_recent_turns_independently_of_the_wire_summary() {
        let mut segments = vec![];
        for i in 0..10 {
            append(
                &mut segments,
                &vec![msg("past"); 132],
                &i.to_string(),
                "next",
            )
        }
        assert_eq!(segments.len(), 8);
        assert_eq!(segments[0].switch.label, "2  →  next");
        assert_eq!(segments[7].turns.len(), 120);
    }
}
