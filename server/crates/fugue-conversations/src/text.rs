//! Small text rules that the readers of conversations and their screens share. Those named after
//! Swift ones keep Swift's idea of white space, so a port reads a text as the Mac app does.

/// Swift `CharacterSet.whitespaces`: tab and the Unicode space separators (Zs).
pub fn is_hws(c: char) -> bool {
    matches!(
        c,
        '\t' | ' ' | '\u{A0}' | '\u{1680}' | '\u{2000}'..='\u{200A}' | '\u{202F}' | '\u{205F}' | '\u{3000}'
    )
}

/// Swift `CharacterSet.newlines`.
pub fn is_nl(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// Swift `trimmingCharacters(in: .whitespaces)` (horizontal whitespace only).
pub fn trim_hws(s: &str) -> &str {
    s.trim_matches(is_hws)
}

/// Swift `trimmingCharacters(in: .whitespacesAndNewlines)`.
pub fn trim_ws_nl(s: &str) -> &str {
    s.trim_matches(|c| is_hws(c) || is_nl(c))
}

fn is_horizontal_whitespace(c: char) -> bool {
    c == ' ' || c == '\t' || (!c.is_ascii() && c.is_whitespace() && !is_newline(c))
}

fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// `FeishuTranscriptExtractor.truncateInline`: `text` on one line (line breaks become one space,
/// runs of spaces kept between words, leading and trailing ones dropped), cut to `max_length`
/// characters with `…`.
pub fn truncate_inline(text: &str, max_length: usize) -> String {
    if text.is_empty() {
        return String::new();
    }
    let limit = max_length;
    let mut result: Vec<char> = Vec::new();
    let mut pending: Vec<char> = Vec::new();
    let mut has_content = false;
    let mut needs_line_separator = false;
    let mut truncated = false;
    for ch in text.chars() {
        if is_newline(ch) {
            pending.clear();
            if has_content {
                needs_line_separator = true;
            }
            continue;
        }
        if is_horizontal_whitespace(ch) {
            if has_content && !needs_line_separator {
                pending.push(ch);
            }
            continue;
        }
        if needs_line_separator {
            needs_line_separator = false;
            if result.len() < limit {
                result.push(' ');
            } else {
                truncated = true;
                break;
            }
        } else if !pending.is_empty() {
            if result.len() + pending.len() > limit {
                for sp in &pending {
                    if result.len() < limit {
                        result.push(*sp);
                    } else {
                        break;
                    }
                }
                truncated = true;
                break;
            }
            result.append(&mut pending);
        }
        has_content = true;
        if result.len() < limit {
            result.push(ch);
        } else {
            truncated = true;
            break;
        }
    }
    if truncated {
        let keep = max_length.saturating_sub(1).max(1);
        let mut out: String = if result.len() > keep {
            result[..keep].iter().collect()
        } else {
            result.iter().collect()
        };
        out.push('…');
        return out;
    }
    result.into_iter().collect()
}

fn is_private_use_scalar(c: char) -> bool {
    let v = c as u32;
    (0xE000..=0xF8FF).contains(&v) || (0xF0000..=0xFFFFD).contains(&v) || (0x100000..=0x10FFFD).contains(&v)
}

/// Strips Private Use Area scalars (Nerd Font / Powerline icons) that render as boxes in Feishu.
pub fn strip_private_use_glyphs(raw: &str) -> String {
    if !raw.chars().any(is_private_use_scalar) {
        return raw.to_string();
    }
    let started_with_space = raw.starts_with(' ') || raw.starts_with('\t');
    let mut scalars: Vec<char> = Vec::with_capacity(raw.len());
    let mut removed_adjacent = false;
    for c in raw.chars() {
        if is_private_use_scalar(c) {
            removed_adjacent = true;
            continue;
        }
        if removed_adjacent && ('\u{FE00}'..='\u{FE0F}').contains(&c) {
            continue;
        }
        if c == ' ' && removed_adjacent && scalars.last() == Some(&' ') {
            continue;
        }
        scalars.push(c);
        if c != ' ' {
            removed_adjacent = false;
        }
    }
    let result: String = scalars.into_iter().collect();
    if started_with_space {
        result
    } else {
        result.trim_start_matches(' ').to_string()
    }
}
