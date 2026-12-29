//! Feishu refuses a card with too many markdown tables ("Failed to create card content …
//! ErrCode: 11310; ErrMsg: card table number over limit"), and a topic whose card it refused
//! was sent again every minute and never moved on (2026-12-17: a reply with nine tables, once
//! cards were made from the agent's record, where a table is real markdown and no longer the
//! terminal's drawing of one).
//!
//! A card going out keeps its first [`MAX_CARD_TABLES`] tables; the ones after are shown as
//! their own text in a code block, which Feishu does not count. Should Feishu still refuse the
//! card for its tables (the limit is not in the card JSON 2.0 reference; five is what Feishu's
//! own markdown guide gives), it is sent once more with every table as text.

use anyhow::Result;
use serde_json::Value;
use std::borrow::Cow;
use std::future::Future;

/// Tables a card may hold as tables.
pub const MAX_CARD_TABLES: usize = 5;

/// `card` with at most `max` markdown tables left as tables, counted over all its markdown
/// elements in order. Borrowed when nothing changes.
pub fn with_table_limit(card: &Value, max: usize) -> Cow<'_, Value> {
    let mut seen = 0usize;
    if !over_limit(card, max, &mut seen) {
        return Cow::Borrowed(card);
    }
    let mut owned = card.clone();
    let mut kept = 0usize;
    limit_in_place(&mut owned, max, &mut kept);
    Cow::Owned(owned)
}

/// Whether Feishu refused a card for the number of its tables.
pub fn is_table_limit_error(error: &anyhow::Error) -> bool {
    let text = format!("{error:#}").to_lowercase();
    text.contains("table number over limit") || text.contains("errcode: 11310")
}

/// Sends `card` with its tables limited; if Feishu still refuses it for its tables, once more
/// with every table as text.
pub async fn send_with_table_limit<'a, T, F, Fut>(card: &'a Value, send: F) -> Result<T>
where
    F: Fn(Value) -> Fut,
    Fut: Future<Output = Result<T>>,
{
    let limited = with_table_limit(card, MAX_CARD_TABLES);
    match send(limited.into_owned()).await {
        Err(error) if is_table_limit_error(&error) => {
            tracing::warn!(error = %error, "Feishu refused the card for its tables; sending them as text");
            send(with_table_limit(card, 0).into_owned()).await
        }
        other => other,
    }
}

fn markdown_content(value: &Value) -> Option<&str> {
    (value.get("tag").and_then(Value::as_str) == Some("markdown")).then(|| value.get("content").and_then(Value::as_str)).flatten()
}

fn over_limit(value: &Value, max: usize, seen: &mut usize) -> bool {
    if let Some(content) = markdown_content(value) {
        *seen += table_ranges(content).len();
        if *seen > max {
            return true;
        }
    }
    match value {
        Value::Array(items) => items.iter().any(|item| over_limit(item, max, seen)),
        Value::Object(map) => map.values().any(|item| over_limit(item, max, seen)),
        _ => false,
    }
}

fn limit_in_place(value: &mut Value, max: usize, kept: &mut usize) {
    if let Some(content) = markdown_content(value) {
        let limited = limit_tables(content, max, kept);
        if let Some(slot) = value.get_mut("content") {
            *slot = Value::String(limited);
        }
    }
    match value {
        Value::Array(items) => items.iter_mut().for_each(|item| limit_in_place(item, max, kept)),
        Value::Object(map) => map.values_mut().for_each(|item| limit_in_place(item, max, kept)),
        _ => {}
    }
}

/// `text` with the tables after the first `max - *kept` put in code blocks; `kept` counts the
/// tables left as tables so far in the card.
fn limit_tables(text: &str, max: usize, kept: &mut usize) -> String {
    let ranges = table_ranges(text);
    if ranges.is_empty() {
        return text.to_string();
    }
    let lines: Vec<&str> = text.split('\n').collect();
    let mut out: Vec<String> = Vec::with_capacity(lines.len() + 2 * ranges.len());
    let mut next = 0usize;
    for (start, end) in ranges {
        out.extend(lines[next..start].iter().map(|l| l.to_string()));
        if *kept < max {
            *kept += 1;
            out.extend(lines[start..end].iter().map(|l| l.to_string()));
        } else {
            out.push("```text".to_string());
            out.extend(lines[start..end].iter().map(|l| l.to_string()));
            out.push("```".to_string());
        }
        next = end;
    }
    out.extend(lines[next..].iter().map(|l| l.to_string()));
    out.join("\n")
}

/// The line ranges (start, end exclusive) of the markdown tables in `text`: a row with a `|`,
/// then a delimiter row (`|---|:--:|`), then the rows that follow. Nothing inside a code block.
fn table_ranges(text: &str) -> Vec<(usize, usize)> {
    let lines: Vec<&str> = text.split('\n').collect();
    let mut ranges = Vec::new();
    let mut fence: Option<&str> = None;
    let mut i = 0usize;
    while i < lines.len() {
        let trimmed = lines[i].trim_start();
        if let Some(open) = fence {
            if trimmed.starts_with(open) {
                fence = None;
            }
            i += 1;
            continue;
        }
        if trimmed.starts_with("```") {
            fence = Some("```");
            i += 1;
            continue;
        }
        if trimmed.starts_with("~~~") {
            fence = Some("~~~");
            i += 1;
            continue;
        }
        if lines[i].contains('|') && i + 1 < lines.len() && is_delimiter_row(lines[i + 1]) {
            let start = i;
            i += 2;
            while i < lines.len() && lines[i].contains('|') && !lines[i].trim().is_empty() {
                i += 1;
            }
            ranges.push((start, i));
            continue;
        }
        i += 1;
    }
    ranges
}

/// `|---|:--:|--:|`, with or without the outer pipes; one `|` at least, so a rule (`---`) under
/// a line of text is not one.
fn is_delimiter_row(line: &str) -> bool {
    let trimmed = line.trim();
    if !trimmed.contains('|') || !trimmed.contains('-') {
        return false;
    }
    let inner = trimmed.strip_prefix('|').unwrap_or(trimmed);
    let inner = inner.strip_suffix('|').unwrap_or(inner);
    inner.split('|').all(|cell| {
        let cell = cell.trim();
        let cell = cell.strip_prefix(':').unwrap_or(cell);
        let cell = cell.strip_suffix(':').unwrap_or(cell);
        !cell.is_empty() && cell.chars().all(|c| c == '-')
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn table(n: usize) -> String {
        format!("| k{n} | v{n} |\n|---|---|\n| a | b |")
    }

    fn tables_shown(card: &Value) -> usize {
        let mut seen = 0;
        over_limit(card, usize::MAX, &mut seen);
        seen
    }

    fn card_with(tables: usize) -> Value {
        // Tables in the reply and in a collapsed panel, as a segment card holds them.
        let reply = (0..tables.saturating_sub(1)).map(|n| format!("Section {n}\n\n{}", table(n))).collect::<Vec<_>>().join("\n\n");
        json!({
            "schema": "2.0",
            "body": { "elements": [
                { "tag": "markdown", "content": "**Codex**  <text_tag color='blue'>Working</text_tag>" },
                { "tag": "markdown", "content": reply },
                { "tag": "collapsible_panel", "elements": [ { "tag": "markdown", "content": table(99) } ] },
            ]}
        })
    }

    #[test]
    fn tables_are_found_as_markdown_reads_them() {
        let text = "intro\n\n| a | b |\n| :-- | --: |\n| 1 | 2 |\n| 3 | 4 |\n\nprose | with a pipe\n\na | b\n--- | ---\n1 | 2\n\n```\n| in | code |\n|---|---|\n```\n\ntitle\n---\n";
        assert_eq!(table_ranges(text), vec![(2, 6), (9, 12)]);
        assert!(is_delimiter_row("|---|:--:|--:|"));
        assert!(is_delimiter_row("--- | ---"));
        assert!(!is_delimiter_row("---"), "a rule or a heading's underline");
        assert!(!is_delimiter_row("| a | b |"));
    }

    #[test]
    fn a_card_keeps_five_tables_and_shows_the_rest_as_text() {
        let few = card_with(5);
        assert!(matches!(with_table_limit(&few, MAX_CARD_TABLES), Cow::Borrowed(_)), "within the limit: untouched");

        let many = card_with(9);
        assert_eq!(tables_shown(&many), 9);
        let limited = with_table_limit(&many, MAX_CARD_TABLES).into_owned();
        assert_eq!(tables_shown(&limited), 5);
        let reply = limited["body"]["elements"][1]["content"].as_str().unwrap();
        // The first five stay tables; the sixth on are whole, in a code block.
        assert!(reply.contains("Section 4\n\n| k4 | v4 |\n|---|---|\n| a | b |\n\nSection 5\n\n```text\n| k5 | v5 |\n|---|---|\n| a | b |\n```"), "{reply}");
        let panel = limited["body"]["elements"][2]["elements"][0]["content"].as_str().unwrap();
        assert_eq!(panel, format!("```text\n{}\n```", table(99)), "counted across the card's elements");
        // Nothing but the tables' fences changed.
        assert_eq!(reply.replace("```text\n", "").replace("\n```", ""), many["body"]["elements"][1]["content"].as_str().unwrap());
        assert_eq!(tables_shown(&with_table_limit(&many, 0)), 0);
    }

    #[tokio::test]
    async fn a_card_feishu_still_refuses_for_its_tables_goes_out_with_them_as_text() {
        let refusal = || anyhow::anyhow!("Feishu API error (http=400, code=230099): Failed to create card content, ext=ErrCode: 11310; ErrMsg: card table number over limit; ErrorValue: table; ");
        assert!(is_table_limit_error(&refusal()));
        assert!(!is_table_limit_error(&anyhow::anyhow!("Feishu API error (http=400, code=230099): Failed to create card content, ext=ErrCode: 11246")));

        // A Feishu that takes three tables at most: the limited card is refused, the second goes.
        let card = card_with(9);
        let calls = AtomicUsize::new(0);
        let sent = send_with_table_limit(&card, |card| {
            calls.fetch_add(1, Ordering::SeqCst);
            let shown = tables_shown(&card);
            async move { if shown > 3 { Err(refusal()) } else { Ok(shown) } }
        })
        .await
        .unwrap();
        assert_eq!((sent, calls.load(Ordering::SeqCst)), (0, 2));

        // One that takes five: one send. Another error is not retried.
        let calls = AtomicUsize::new(0);
        let sent = send_with_table_limit(&card, |card| {
            calls.fetch_add(1, Ordering::SeqCst);
            let shown = tables_shown(&card);
            async move { Ok::<_, anyhow::Error>(shown) }
        })
        .await
        .unwrap();
        assert_eq!((sent, calls.load(Ordering::SeqCst)), (5, 1));
        let calls = AtomicUsize::new(0);
        let failed: Result<usize> = send_with_table_limit(&card, |_| {
            calls.fetch_add(1, Ordering::SeqCst);
            async { Err(anyhow::anyhow!("network down")) }
        })
        .await;
        assert!(failed.is_err());
        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }
}
