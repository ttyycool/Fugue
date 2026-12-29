//! A question with its choices at the bottom of an agent's screen: may it run this command, make
//! this edit, reach this host; which way to go on. Read by its shape, for every agent (the twin of
//! Deck's `DeckPermissionDialog`):
//!
//! ```text
//!   Would you like to run the following command?        ← the question
//!
//!   Reason: the sandbox has no network                  ← what it is about
//!
//!   $ make fetch
//!
//! › 1. Yes, proceed (y)                                 ← its choices, one highlighted
//!   2. Yes, and don't ask again for these files (a)
//!   3. No, and tell Codex what to do differently (esc)
//!
//!   Press enter to confirm or esc to cancel
//! ```
//!
//! Claude Code puts what it is about between a rule and the question; Cursor has no question and
//! no numbers. A list the user opened (`/model`, `/permissions`) has the same hint row and asks
//! nothing: it is not one.

use super::{is_rule, trim};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Dialog {
    pub question: Option<String>,
    /// What the question is about, as on screen without its blank rows: the command, the reason,
    /// the files.
    pub about: Vec<String>,
    /// Whether the question comes before what it is about (Codex, TRAE).
    pub question_first: bool,
    pub options: Vec<String>,
    pub highlighted: usize,
    /// Whether it asks for a yes or a no, not for one of several ways.
    pub asks_permission: bool,
    /// The row of the screen it starts at.
    pub first_line: usize,
}

impl Dialog {
    /// All it says, in the order of the screen.
    pub fn message(&self) -> String {
        let question = self.question.iter().map(String::as_str);
        let about = self.about.iter().map(String::as_str);
        let lines: Vec<&str> = if self.question_first { question.chain(about).collect() } else { about.chain(question).collect() };
        lines.join("\n")
    }
}

/// How far above its choices a dialog is read (a patch or a plan can be long).
const BODY_ROWS: usize = 40;
/// The rows shown of what it is about: the first ones, a mark, the last ones.
const ABOUT_ROWS: usize = 14;
const ABOUT_HEAD: usize = 8;

const MARKERS: &[char] = &['❯', '›', '>', '▶', '▸', '→'];

const QUESTIONS: &[&str] = &[
    "do you want", "would you like", "do you trust", "allow ", "approve ", "grant ", "are you sure", "implement this plan",
    // Cursor
    "run this", "delete this", "write to this", "read this", "proceed with this",
];

const ACCEPTS: &[&str] = &[
    "yes", "allow", "approve", "accept", "run", "proceed", "continue", "grant", "trust", "enable", "delete", "fetch",
];
const DECLINES: &[&str] = &["no", "deny", "reject", "decline", "skip", "cancel", "don't", "abort", "disable", "stay"];

fn first_word_in(label: &str, words: &[&str]) -> bool {
    let word: String = label.chars().take_while(|c| c.is_alphabetic() || *c == '\'' || *c == '’').collect();
    words.contains(&word.to_lowercase().replace('’', "'").as_str())
}

/// Whether choosing `label` refuses what is asked.
pub fn declines(label: &str) -> bool {
    first_word_in(label, DECLINES)
}

/// Whether choosing `label` allows what is asked.
pub fn accepts(label: &str) -> bool {
    first_word_in(label, ACCEPTS)
}

fn indent(row: &str) -> usize {
    row.chars().take_while(|c| c.is_whitespace()).count()
}

struct Choice {
    number: Option<usize>,
    label: String,
    marked: bool,
    /// Where its label starts: a wrapped label goes on there.
    column: usize,
}

/// "❯ 2. Yes, and …", "  3. No", "❯ Run (once) (y)".
fn choice(row: &str) -> Option<Choice> {
    let mut column = indent(row);
    let mut text = trim(row);
    let marked = text.starts_with(MARKERS);
    if marked {
        let rest = &text[text.chars().next()?.len_utf8()..];
        if !rest.starts_with(' ') {
            return None;
        }
        column += 1 + indent(rest);
        text = trim(rest);
    }
    let digits = text.chars().take_while(char::is_ascii_digit).count();
    let mut number = None;
    if (1..=2).contains(&digits) && text[digits..].starts_with(['.', ')']) && text[digits + 1..].starts_with(' ') {
        number = text[..digits].parse().ok();
        let rest = &text[digits + 1..];
        column += digits + 1 + indent(rest);
        text = trim(rest);
    }
    if text.is_empty() || (!marked && number.is_none()) {
        return None;
    }
    Some(Choice { number, label: text.to_string(), marked, column })
}

struct Choices {
    first: usize,
    /// The row after the last one.
    end: usize,
    labels: Vec<String>,
    highlighted: usize,
    numbered: bool,
}

/// The numbered choices that end with the last numbered row.
fn numbered_choices(rows: &[String]) -> Option<Choices> {
    let last = rows.iter().rposition(|r| choice(r).is_some_and(|c| c.number.is_some()))?;
    // Upwards from the last to number 1; rows between them are wrapped labels.
    let mut found: Vec<(usize, Choice)> = Vec::new();
    let mut wrapped: Vec<usize> = Vec::new();
    let mut index = last;
    loop {
        match choice(&rows[index]).filter(|c| c.number.is_some()) {
            Some(mut c) => {
                if found.first().is_some_and(|(_, next)| c.number.map(|n| n + 1) != next.number) {
                    return None;
                }
                for &w in wrapped.iter().rev() {
                    if indent(&rows[w]) < c.column {
                        return None;
                    }
                    c.label = format!("{} {}", c.label, trim(&rows[w]));
                }
                wrapped.clear();
                let first = c.number == Some(1);
                found.insert(0, (index, c));
                if first {
                    break;
                }
            }
            None if is_rule(&rows[index]) || wrapped.len() >= 4 => return None,
            None if trim(&rows[index]).is_empty() => {}
            None => wrapped.push(index),
        }
        index = index.checked_sub(1)?;
    }
    if !(2..=9).contains(&found.len()) {
        return None;
    }
    let mut end = last + 1;
    let (_, tail) = found.last_mut()?;
    while end < rows.len() && !trim(&rows[end]).is_empty() && indent(&rows[end]) >= tail.column && !is_rule(&rows[end]) {
        tail.label = format!("{} {}", tail.label, trim(&rows[end]));
        end += 1;
    }
    let marked: Vec<usize> = found.iter().enumerate().filter(|(_, (_, c))| c.marked).map(|(i, _)| i).collect();
    // One is highlighted; without that it is a numbered list in an answer.
    let &[highlighted] = marked.as_slice() else {
        return None;
    };
    Some(Choices {
        first: found[0].0,
        end,
        highlighted,
        labels: found.into_iter().map(|(_, c)| c.label).collect(),
        numbered: true,
    })
}

/// Whether `label` ends with the key that picks it: "Run (once) (y)", "Skip (esc or n)".
fn names_its_key(label: &str) -> bool {
    label.strip_suffix(')').and_then(|l| l.rsplit_once('(')).is_some_and(|(_, keys)| {
        keys.split(" or ").all(|k| matches!(k, "esc" | "enter" | "tab" | "shift+tab") || k.chars().count() == 1)
    })
}

/// Choices without numbers (Cursor): the highlighted row and those above and below it that start
/// where its label does. One of them names its key: a prompt being written is not a dialog.
fn plain_choices(rows: &[String]) -> Option<Choices> {
    let at = rows.iter().rposition(|r| choice(r).is_some_and(|c| c.marked && c.number.is_none()))?;
    let marked = choice(&rows[at])?;
    let same = |i: usize| !trim(&rows[i]).is_empty() && indent(&rows[i]) == marked.column;
    let mut first = at;
    while first > 0 && same(first - 1) {
        first -= 1;
    }
    let mut end = at + 1;
    while end < rows.len() && same(end) {
        end += 1;
    }
    if !(2..=9).contains(&(end - first)) {
        return None;
    }
    let labels: Vec<String> =
        (first..end).map(|i| if i == at { marked.label.clone() } else { trim(&rows[i]).to_string() }).collect();
    if !labels.iter().any(|l| names_its_key(l)) {
        return None;
    }
    Some(Choices { first, end, labels, highlighted: at - first, numbered: false })
}

/// The rows of what a dialog is about: no blank rows and separators, the common indent gone, the
/// middle of a long one left out.
fn about(rows: &[String]) -> Vec<String> {
    let rows: Vec<&String> = rows
        .iter()
        .filter(|r| !r.is_empty() && !trim(r).chars().all(|c| "╌┄-─━═".contains(c)))
        .collect();
    let common = rows.iter().map(|r| indent(r)).min().unwrap_or(0);
    let mut out: Vec<String> = rows.iter().map(|r| r.chars().skip(common).take(400).collect()).collect();
    if out.len() > ABOUT_ROWS {
        let tail = out.split_off(out.len() - (ABOUT_ROWS - ABOUT_HEAD - 1));
        out.truncate(ABOUT_HEAD);
        out.push("…".into());
        out.extend(tail);
    }
    out
}

/// A line of the conversation, or of the agent's own status, above a dialog.
fn is_conversation(row: &str) -> bool {
    trim(row).chars().next().is_some_and(|c| MARKERS.contains(&c) || "•●⏺○✻✳■⎿└".contains(c) || ('\u{2800}'..='\u{28FF}').contains(&c))
}

/// The dialog that ends `lines`, if one is up.
pub fn dialog(lines: &[&str]) -> Option<Dialog> {
    // Cursor draws a box around some.
    let mut rows: Vec<String> = lines.iter().map(|l| l.replace(['│', '┃'], " ").trim_end().to_string()).collect();
    while rows.last().is_some_and(String::is_empty) {
        rows.pop();
    }
    // Nothing but a few hints under it: no input box, no conversation.
    let ends = |c: &Choices| {
        let below: Vec<&String> = rows[c.end..].iter().filter(|r| !r.is_empty()).collect();
        below.len() <= 4
            && !below.iter().any(|r| {
                is_rule(r) || trim(r).starts_with(MARKERS) && !r.contains("Waiting for decision")
            })
    };
    let choices = numbered_choices(&rows).filter(ends).or_else(|| plain_choices(&rows).filter(ends))?;
    let asks_permission = choices.labels.iter().any(|l| accepts(l)) && choices.labels.iter().any(|l| declines(l));
    if !choices.numbered && !asks_permission {
        return None;
    }
    // A question with an answer to write (AskUserQuestion, request_user_input) has its own card.
    let hints = rows[choices.end..].join(" ").to_lowercase();
    let labels: Vec<String> = choices.labels.iter().map(|l| l.to_lowercase()).collect();
    if labels.iter().any(|l| ["type something", "chat about this", "none of the above", "["].iter().any(|p| l.starts_with(p)))
        || ["submit answer", "add notes", "enter to select", "enter next/submit", "type to search"].iter().any(|h| hints.contains(h))
    {
        return None;
    }

    let floor = choices.first.saturating_sub(BODY_ROWS);
    let rule = (floor..choices.first).rev().find(|&i| is_rule(&rows[i]) && trim(&rows[i]).chars().count() >= 8);
    let top = rule.map_or(floor, |r| r + 1);
    if rows[top..choices.first].iter().any(|r| {
        let l = trim(r).to_lowercase();
        l.starts_with("question ") && l.contains('/') || l.contains('☐') || l.contains('☒')
    }) {
        return None;
    }
    // The paragraph right above the choices.
    let near_end = (top..choices.first).rev().find(|&i| !rows[i].is_empty()).map_or(top, |i| i + 1);
    let near = (top..near_end).rev().take_while(|&i| !rows[i].is_empty() && !is_conversation(&rows[i])).last().unwrap_or(near_end);
    let joined = |from: usize, to: usize| rows[from..to].iter().map(|r| trim(r)).collect::<Vec<_>>().join(" ");

    // The question: the nearest row that starts one and ends, wrapped or not, with "?"; else the
    // paragraph right above, when it is one.
    let started = (top..near_end).rev().find_map(|i| {
        let low = trim(&rows[i]).to_lowercase();
        if low.contains("needs your approval") {
            return Some((i, i + 1));
        }
        if !QUESTIONS.iter().any(|q| low.starts_with(q)) {
            return None;
        }
        (i + 1..=(i + 3).min(near_end)).take_while(|&end| !rows[end - 1].is_empty()).find(|&end| rows[end - 1].ends_with('?')).map(|end| (i, end))
    });
    let question = started.filter(|_| asks_permission).or_else(|| {
        let from = (near..near_end).rev().find(|&i| i == near || rows[i - 1].ends_with(['.', '?', ':', '!']))?;
        (choices.numbered && rows[near_end - 1].ends_with('?')).then_some((from, near_end))
    });
    let above = |to: usize| if rule.is_some() { top..to } else { paragraph_above(&rows, top, to)..to };
    let (question, before, after) = match question {
        Some((from, to)) => {
            let after = to..choices.first;
            let explained = rows[after.clone()].iter().any(|r| !r.is_empty());
            // Codex, TRAE: what it is about follows the question. Claude Code: it is above.
            // Cursor: the command above, the reason below.
            let before = if explained && choices.numbered { from..from } else { above(from) };
            (Some((from, to)), before, after)
        }
        None if asks_permission && !choices.numbered => (None, above(near), near..choices.first),
        None if asks_permission && rule.is_some() => (None, top..choices.first, top..top),
        // Several things to pick from and nothing asked: a list the user opened.
        None => return None,
    };
    let about = about(&[&rows[before.clone()], &rows[after.clone()]].concat());
    let question_text = question.map(|(from, to)| joined(from, to));
    // agy's tool menu has a reader of its own, which knows all its choices (`agy`).
    if question_text.as_deref() == Some("Grant requested permission?") && about.last().is_some_and(|l| l.starts_with("tool:")) {
        return None;
    }
    let question_first = question.is_some() && before.is_empty();
    let starts = if before.is_empty() { question.map_or(after.start, |(from, _)| from) } else { before.start };
    Some(Dialog {
        question: question_text,
        about,
        question_first,
        options: choices.labels,
        highlighted: choices.highlighted,
        asks_permission,
        first_line: starts,
    })
}

/// Where the paragraph above row `from` starts (`from` when it is conversation, or none).
fn paragraph_above(rows: &[String], top: usize, from: usize) -> usize {
    let mut end = from;
    while end > top && rows[end - 1].is_empty() {
        end -= 1;
    }
    let mut start = end;
    while start > top && !rows[start - 1].is_empty() {
        start -= 1;
    }
    if start == end || end - start > 8 || is_conversation(&rows[start]) { from } else { start }
}
