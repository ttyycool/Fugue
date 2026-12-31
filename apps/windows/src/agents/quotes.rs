//! Quote headers are part of the prompt format shared with macOS and Web
//! Shell. Their wire language does not depend on the current UI language.
use regex::Regex;
use std::sync::LazyLock;
use unicode_segmentation::UnicodeSegmentation;

// Match DeckTextSelection.isPart. The visible selection can contain text
// from expanded tool logs; only quote it when it belongs to the reply.
pub(super) fn excerpt(selected: &str, message: &str) -> bool {
    let squeeze = |s: &str| s.chars().filter(|c| !c.is_whitespace()).collect::<String>();
    let part = squeeze(selected);
    if part.graphemes(true).nth(1).is_none() {
        return false;
    }
    let whole = squeeze(message);
    if whole.contains(&part) {
        return true;
    }
    let plain = |s: &str| {
        s.chars()
            .filter(|c| !"*_`#>|-".contains(*c))
            .collect::<String>()
    };
    let needle = plain(&part);
    !needle.is_empty() && plain(&whole).contains(&needle)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Origin {
    Here,
    Previous(String),
    Elsewhere { title: String, agent: String },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Heading {
    pub author: String,
    pub excerpt: bool,
    pub origin: Origin,
}

impl Heading {
    pub fn wire(&self) -> String {
        let part = if self.excerpt { "part of " } else { "" };
        let who = if self.author == "你" {
            "my earlier message".into()
        } else {
            format!("{}'s reply", self.author)
        };
        let mut s = format!("Quoting {part}{who}");
        match &self.origin {
            Origin::Here => (),
            Origin::Previous(name) => {
                let name = if name.is_empty() {
                    "the previous agent"
                } else {
                    name
                };
                s.push_str(&format!(
                    " (from this conversation with {name}, before the agent was switched)"
                ));
            }
            Origin::Elsewhere { title, agent } => {
                s.push_str(" (from another conversation");
                if !title.trim().is_empty() {
                    s.push_str(&format!(" “{}”", title.trim()));
                }
                if !agent.is_empty() {
                    s.push_str(&format!(" with {agent}"));
                }
                s.push(')');
            }
        }
        s.push(':');
        s
    }
    pub fn label(&self, zh: bool) -> String {
        let mut s = if zh {
            format!(
                "引用 {} 的{}",
                self.author,
                if self.excerpt { "片段" } else { "消息" }
            )
        } else {
            let mut h = self.clone();
            h.origin = Origin::Here;
            h.wire().trim_end_matches(':').to_string()
        };
        match &self.origin {
            Origin::Here => (),
            Origin::Previous(agent) => {
                let who = if agent.is_empty() {
                    if zh {
                        "上一个 agent"
                    } else {
                        "the previous agent"
                    }
                } else {
                    agent
                };
                s.push_str(&if zh {
                    format!(" · 切换前与 {who} 的对话")
                } else {
                    format!(" · Before switching from {who}")
                });
            }
            Origin::Elsewhere { title, .. } => match (zh, title.trim()) {
                (true, "") => s.push_str(" · 来自另一个会话"),
                (false, "") => s.push_str(" · From another conversation"),
                (true, t) => s.push_str(&format!(" · 来自「{t}」")),
                (false, t) => s.push_str(&format!(" · From “{t}”")),
            },
        }
        s
    }
    fn parse(s: &str) -> Option<Self> {
        static CURRENT: LazyLock<Regex> = LazyLock::new(|| {
            Regex::new(
                r"^Quoting (part of )?(?:(my earlier message)|(.+?)'s reply)(?: \(from (.+)\))?:$",
            )
            .unwrap()
        });
        static LEGACY: LazyLock<Regex> = LazyLock::new(|| {
            Regex::new(r"^引用(?:(我之前的消息)| (.*?) 的回复)(中的一段)?(?:（出自(.+)）)?：$")
                .unwrap()
        });
        static OTHER: LazyLock<Regex> = LazyLock::new(|| {
            Regex::new(r"^another conversation(?: “(.*)”)?(?: with (.+))?$").unwrap()
        });
        static OLD_OTHER: LazyLock<Regex> = LazyLock::new(|| {
            Regex::new(r"^另一个会话(?:「(.*)」)?(?:中与 (.*) 的对话)?$").unwrap()
        });
        let (parts, legacy) = if let Some(g) = CURRENT.captures(s) {
            (g, false)
        } else {
            (LEGACY.captures(s)?, true)
        };
        let author = parts
            .get(if legacy { 2 } else { 3 })
            .map_or("你", |m| m.as_str())
            .to_string();
        let excerpt = parts.get(if legacy { 3 } else { 1 }).is_some();
        let origin = if let Some(from) = parts.get(4) {
            let from = from.as_str();
            let (prefix, suffix, unknown, pattern) = if legacy {
                (
                    "本会话切换 agent 之前与 ",
                    " 的对话",
                    "上一个 agent",
                    &*OLD_OTHER,
                )
            } else {
                (
                    "this conversation with ",
                    ", before the agent was switched",
                    "the previous agent",
                    &*OTHER,
                )
            };
            if let Some(name) = from
                .strip_prefix(prefix)
                .and_then(|v| v.strip_suffix(suffix))
            {
                if !legacy && name.is_empty() {
                    return None;
                }
                Origin::Previous(if name == unknown {
                    String::new()
                } else {
                    name.into()
                })
            } else {
                let caps = pattern.captures(from)?;
                Origin::Elsewhere {
                    title: caps.get(1).map_or("", |m| m.as_str()).into(),
                    agent: caps.get(2).map_or("", |m| m.as_str()).into(),
                }
            }
        } else {
            Origin::Here
        };
        Some(Self {
            author,
            excerpt,
            origin,
        })
    }
}

pub(super) fn blockquote(text: &str) -> String {
    text.split('\n')
        .map(|line| {
            if line.is_empty() {
                ">".to_owned()
            } else {
                format!("> {line}")
            }
        })
        .collect::<Vec<_>>()
        .join("\n")
}

#[derive(Debug)]
pub(super) struct SentCard {
    pub heading: Heading,
    pub preview: String,
    pub long: bool,
}
impl SentCard {
    fn new(heading: Heading, body: &str) -> Self {
        let mut lines = body.lines().map(str::trim).filter(|s| !s.is_empty());
        let first: Vec<_> = lines.by_ref().take(3).collect();
        let long = lines.next().is_some()
            || first
                .iter()
                .map(|s| s.graphemes(true).count())
                .sum::<usize>()
                > 150;
        Self {
            heading,
            preview: first.join("\n"),
            long,
        }
    }
}

#[derive(Debug)]
pub(super) struct SentPrompt {
    pub quotes: Vec<(SentCard, String)>,
    pub body: String,
}
impl SentPrompt {
    pub fn parse(raw: &str) -> Option<Self> {
        let raw = raw.trim_start_matches([' ', '\n', '\r', '\t']);
        if !raw.starts_with("> Quoting ") && !raw.starts_with("> 引用") {
            return None;
        }
        let normalized = raw.replace("\r\n", "\n");
        let mut lines = normalized.split('\n').peekable();
        let mut quotes = vec![];
        while let Some(heading) = lines
            .peek()
            .and_then(|s| s.strip_prefix("> "))
            .and_then(Heading::parse)
        {
            lines.next();
            let mut body = vec![];
            while let Some(s) = lines.peek().and_then(|s| s.strip_prefix('>')) {
                body.push(s.strip_prefix(' ').unwrap_or(s));
                lines.next();
            }
            let joined = body.join("\n");
            let text = joined.trim();
            if text.is_empty() || lines.next().is_some_and(|s| !s.trim().is_empty()) {
                return None;
            }
            quotes.push((SentCard::new(heading, text), text.to_string()));
        }
        if quotes.is_empty() {
            return None;
        }
        Some(Self {
            quotes,
            body: lines.collect::<Vec<_>>().join("\n").trim().to_string(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn excerpt_accepts_rendered_markdown_but_not_unrelated_tool_output() {
        assert!(excerpt("状态 已更新", "## 状态\n\n**已更新**"));
        assert!(excerpt("go ahead", "go\n\nahead"));
        assert!(excerpt("a\tb", "| a | b |"));
        assert!(!excerpt("build failed", "All checks passed"));
        assert!(!excerpt("👩‍💻", "👩‍💻 coding"));
        assert!(!excerpt("文字\n其他回复", "文字"));
        assert!(!excerpt("--", "abc"));
        assert!(!excerpt("  \n  ", "a reply"));
    }
    #[test]
    fn current_heading_roundtrips_across_threads_and_agent_switches() {
        for origin in [
            Origin::Here,
            Origin::Previous(String::new()),
            Origin::Previous("Claude Code".into()),
            Origin::Elsewhere {
                title: "Fix “Log”".into(),
                agent: "Codex".into(),
            },
            Origin::Elsewhere {
                title: String::new(),
                agent: String::new(),
            },
        ] {
            for author in ["你", "Claude Code"] {
                for excerpt in [false, true] {
                    let h = Heading {
                        origin: origin.clone(),
                        author: author.into(),
                        excerpt,
                    };
                    assert_eq!(Heading::parse(&h.wire()), Some(h));
                }
            }
        }
    }
    #[test]
    fn mixed_history_and_nested_markdown_keep_blank_lines() {
        let p=SentPrompt::parse(" \r\n> 引用我之前的消息中的一段（出自另一个会话「原始」中与 Codex 的对话）：\r\n> 一\r\n>\r\n> > 二\r\n\r\n> Quoting Claude Code's reply:\r\n> **ready**\r\n\r\n继续").unwrap();
        assert_eq!(p.quotes.len(), 2);
        assert_eq!(
            p.quotes[0].0.heading.label(true),
            "引用 你 的片段 · 来自「原始」"
        );
        assert_eq!(p.quotes[0].1, "一\n\n> 二");
        assert_eq!(p.quotes[1].1, "**ready**");
        assert_eq!(p.body, "继续");
        let legacy = SentPrompt::parse(
            "> 引用 Claude Code 的回复（出自本会话切换 agent 之前与 上一个 agent 的对话）：\n> x",
        )
        .unwrap();
        assert_eq!(
            legacy.quotes[0].0.heading.origin,
            Origin::Previous(String::new())
        );
        assert!(legacy.body.is_empty());
    }
    #[test]
    fn ordinary_or_incomplete_markdown_stays_literal() {
        for s in [
            "> 普通引用\n\n请解释",
            "> Quoting a poem:\n> text",
            "> Quoting Codex's reply:\n>\n\nbody",
            "> Quoting Codex's reply:\n> a\nbody",
            "> Quoting Codex's reply (from my notes):\n> a",
        ] {
            assert!(SentPrompt::parse(s).is_none(), "{s:?}");
        }
    }
    #[test]
    fn folds_only_after_three_nonempty_lines_or_150_characters() {
        let h = Heading {
            origin: Origin::Here,
            author: "Codex".into(),
            excerpt: false,
        };
        assert!(!SentCard::new(h.clone(), &"e\u{301}".repeat(150)).long);
        assert!(SentCard::new(h.clone(), &"中".repeat(151)).long);
        assert!(!SentCard::new(h.clone(), "A\n\nB\nC").long);
        let c = SentCard::new(h, " A \n\nB\nC\nD");
        assert_eq!(c.preview, "A\nB\nC");
        assert!(c.long);
    }
}
