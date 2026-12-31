//! What the bridge masks before text leaves for Feishu: API keys, cloud credentials, bearer
//! tokens, JSON Web Tokens, values assigned to secret names and PEM private keys (whole, or cut
//! off at either end), and for the enterprise DLP audit e-mail addresses and phone numbers.
//! A port of `FeishuStreamingCardBuilder.redactSecrets`, `redactSecretsInJSON` and
//! `redactSensitiveAuditPatterns` (Sources/Fugue/FeishuCard20Builder.swift).
//!
//! The Swift patterns use look-behind and look-ahead, which the `regex` crate does not have:
//! those checks are made by hand around the matches, with the same results.

use regex::{Regex, RegexBuilder};
use serde_json::Value;
use std::sync::OnceLock;

const REDACTED_SECRET: &str = "[REDACTED_SECRET]";
const REDACTED_PRIVATE_KEY: &str = "[REDACTED_PRIVATE_KEY]";

fn build(pattern: &str) -> Regex {
    RegexBuilder::new(pattern)
        .size_limit(256 << 20)
        .dfa_size_limit(64 << 20)
        .build()
        .unwrap_or_else(|e| panic!("invalid static regex {pattern}: {e}"))
}

macro_rules! static_regex {
    ($name:ident, $pattern:expr) => {
        fn $name() -> &'static Regex {
            static RE: OnceLock<Regex> = OnceLock::new();
            RE.get_or_init(|| build($pattern))
        }
    };
}

static_regex!(private_key_begin_regex, r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----");
static_regex!(private_key_end_regex, r"-----END [A-Z0-9 ]*PRIVATE KEY-----");
static_regex!(
    secret_token_regex,
    r"\b(?:sk-(?:proj-|ant-api\d+-|live-|test-)?[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{22,}|xox[baprs]-[A-Za-z0-9-]{16,}|(?:AKIA|ASIA|AIDA|AROA)[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35})\b"
);
static_regex!(bearer_token_regex, r"(?i)\b(Bearer\s+)([A-Za-z0-9._~+/=-]{16,})");
// One line of a PEM body as a terminal shows it: a single base64 run (group 1), after an
// optional line number or diff marker.
static_regex!(
    private_key_body_line_regex,
    r"^[ \t]*(?:[0-9]{1,6}[ \t→│|:]{1,3})?[+\->|]?[ \t]*([A-Za-z0-9+/=]{1,512})[ \t\r]*$"
);
static_regex!(private_key_header_line_regex, r"^[ \t]*(?:Proc-Type|DEK-Info):[^\n]{0,128}$");
// `NAME=value` or `name: value` where the name ends in a word that says the value is a secret.
// 1: the name with its separator and opening quote, 2: the name, 3: the separator,
// 4/5: a quoted value, 6: a bare value. The Swift pattern's look-behind (a name right after a
// word character or `?`, `&`, `#`, `;`, `/` is not one: Fugue's own links carry `token=`) is
// checked by hand; its look-ahead after the separator (`(?![=:>])`) only ever stops a bare
// value starting with one of those, so the bare value's first character excludes them here.
static_regex!(
    secret_assignment_regex,
    r#"(?i)(["']?([A-Za-z0-9_.-]{0,48}(?:pass(?:word|wd|phrase)|secret|token|(?:api|access|secret|private|auth|encryption|signing)[_-]?key))["']?([ \t]{0,3}(?::=|[:=])[ \t]{0,3}))(?:"([^"\n]{1,512})"|'([^'\n]{1,512})'|([^\s"'`,;&|<>(){}\[\]=:>][^\s"'`,;&|<>(){}\[\]]{0,511}))"#
);
// What code puts where a secret would be: a type, not a value (`Uint8Array`, `Ed25519PrivateKey`).
static_regex!(type_name_shape_regex, r"^[A-Za-z]+[0-9]{1,5}[A-Za-z]*$");
// E-mail: local part and domain (RFC 1035 bounded labels); the look-behind and look-ahead are
// checked by hand.
static_regex!(
    email_audit_regex,
    r"([A-Za-z0-9._%+-]{1,64})@([A-Za-z0-9-]{1,63}(?:\.[A-Za-z0-9-]{1,63}){0,12}\.[A-Za-z]{2,63})"
);
static_regex!(
    masked_email_audit_regex,
    r"\*\*\*@([A-Za-z0-9-]{1,63}(?:\.[A-Za-z0-9-]{1,63}){0,12}\.[A-Za-z]{2,63})"
);
static_regex!(
    domain_anchored_regex,
    r"^[A-Za-z0-9-]{1,63}(?:\.[A-Za-z0-9-]{1,63}){0,12}\.[A-Za-z]{2,63}$"
);
static_regex!(phone_audit_regex, r"(1[3-9][0-9])[0-9]{4}([0-9]{4})");

const SECRET_TOKEN_MARKERS: [&str; 13] = [
    "sk-", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "xox", "AKIA", "ASIA", "AIDA", "AROA", "AIza",
];

// The words a name must end in for `secret_assignment_regex` to match it, lower case.
const SECRET_NAME_ENDINGS: [&[u8]; 6] = [b"password", b"passwd", b"passphrase", b"secret", b"token", b"key"];

const NON_SECRET_VALUE_WORDS: [&str; 10] = ["true", "false", "null", "none", "nil", "undefined", "yes", "no", "on", "off"];

fn contains_ignore_ascii_case(haystack: &str, needle: &str) -> bool {
    let n = needle.len();
    haystack.as_bytes().windows(n).any(|w| w.eq_ignore_ascii_case(needle.as_bytes()))
}

/// Fast pre-check covering everything `redact_secrets` can match: the prefixes of the private
/// key, token, bearer and JWT patterns, and a secret name before `:` or `=`. False for clean
/// card JSON, so `redact_secrets_in_json` skips decoding it.
pub fn may_contain_secret_marker(text: &str, allow_json_unicode_escape_fallback: bool) -> bool {
    if text.is_empty() {
        return false;
    }
    if text.contains("PRIVATE KEY") {
        return true;
    }
    if SECRET_TOKEN_MARKERS.iter().any(|m| text.contains(m)) {
        return true;
    }
    if contains_ignore_ascii_case(text, "bearer") {
        return true;
    }
    if text.contains("eyJ") || may_contain_secret_assignment(text) {
        return true;
    }
    // In raw JSON mode, conservatively fall through if `\u` escapes appear (e.g. `sk-`).
    allow_json_unicode_escape_fallback && text.contains("\\u")
}

/// Whether a `:` or `=` in `text` follows a word that names a secret, the only place the
/// assignment pattern can match, in plain text or raw JSON (`\"password\":`).
fn may_contain_secret_assignment(text: &str) -> bool {
    let bytes = text.as_bytes();
    bytes
        .iter()
        .enumerate()
        .any(|(i, &b)| (b == b':' || b == b'=') && secret_name_ends(bytes, i))
}

/// Whether the text before `index`, less the blanks, quotes and backslash that can stand between
/// a name and its separator, ends in one of `SECRET_NAME_ENDINGS`.
fn secret_name_ends(bytes: &[u8], index: usize) -> bool {
    let mut end = index;
    while end > 0 && index - end < 6 {
        match bytes[end - 1] {
            b' ' | b'\t' | b'"' | b'\'' | b'\\' => end -= 1,
            _ => break,
        }
    }
    SECRET_NAME_ENDINGS.iter().any(|ending| {
        ending.len() <= end
            && ending
                .iter()
                .enumerate()
                .all(|(offset, &c)| bytes[end - ending.len() + offset] | 0x20 == c)
    })
}

/// Masks high-confidence secrets before a card or message is sent, without disturbing normal
/// code, URLs or Feishu ids.
pub fn redact_secrets(text: &str) -> String {
    if !may_contain_secret_marker(text, false) {
        return text.to_string();
    }
    let mut current = text.to_string();
    if current.contains("PRIVATE KEY") {
        current = redact_partial_private_keys(&current);
        current = replace_private_key_blocks(&current);
    }
    if SECRET_TOKEN_MARKERS.iter().any(|m| current.contains(m)) {
        current = secret_token_regex().replace_all(&current, REDACTED_SECRET).into_owned();
    }
    if contains_ignore_ascii_case(&current, "bearer") {
        current = bearer_token_regex()
            .replace_all(&current, format!("${{1}}{REDACTED_SECRET}").as_str())
            .into_owned();
    }
    if current.contains("eyJ") {
        current = redact_jwts(&current);
    }
    if may_contain_secret_assignment(&current) {
        current = redact_secret_assignments(&current);
    }
    current
}

/// `-----BEGIN … PRIVATE KEY-----` up to the first `-----END … PRIVATE KEY-----` within 16 KiB
/// with no other `-----BEGIN ` before it, else the rest of the marker's line (16 KiB at most).
fn replace_private_key_blocks(text: &str) -> String {
    const LIMIT: usize = 16384;
    let begin = private_key_begin_regex();
    let end_re = private_key_end_regex();
    let mut out = String::new();
    let mut copied = 0;
    let mut pos = 0;
    while let Some(m) = begin.find_at(text, pos) {
        let after = m.end();
        // The position 16384 characters after the marker (or the end of the text).
        let limit_pos = text[after..].char_indices().nth(LIMIT).map(|(i, _)| after + i).unwrap_or(text.len());
        let next_begin = text[after..].find("-----BEGIN ").map(|i| after + i);
        let block_end = end_re
            .find_at(text, after)
            .filter(|e| e.start() <= limit_pos && next_begin.map_or(true, |b| b >= e.start()))
            .map(|e| e.end());
        let match_end = match block_end {
            Some(e) => e,
            None => {
                let line_end = text[after..].find('\n').map(|i| after + i).unwrap_or(text.len());
                line_end.min(limit_pos)
            }
        };
        out.push_str(&text[copied..m.start()]);
        out.push_str(REDACTED_PRIVATE_KEY);
        copied = match_end;
        pos = if match_end > m.start() { match_end } else { m.start() + 1 };
        if pos > text.len() {
            break;
        }
    }
    if copied == 0 {
        return text.to_string();
    }
    out.push_str(&text[copied..]);
    out
}

/// A JSON Web Token: header and payload are base64url JSON objects, so both start with `eyJ`
/// (`(?<![A-Za-z0-9_-])eyJ[…]{8,4096}\.eyJ[…]{8,8192}(?:\.[…]{0,4096}){0,3}`), scanned by hand.
fn redact_jwts(text: &str) -> String {
    fn is_b64url(b: u8) -> bool {
        b.is_ascii_alphanumeric() || b == b'_' || b == b'-'
    }
    fn run(bytes: &[u8], from: usize) -> usize {
        bytes[from..].iter().take_while(|&&b| is_b64url(b)).count()
    }
    let bytes = text.as_bytes();
    let mut out = String::new();
    let mut copied = 0;
    let mut search = 0;
    while let Some(found) = text[search..].find("eyJ") {
        let start = search + found;
        search = start + 1;
        if start > 0 && is_b64url(bytes[start - 1]) {
            continue;
        }
        let header = run(bytes, start + 3);
        if !(8..=4096).contains(&header) {
            continue;
        }
        let mut p = start + 3 + header;
        if !text[p..].starts_with(".eyJ") {
            continue;
        }
        p += 4;
        let payload = run(bytes, p);
        if payload < 8 {
            continue;
        }
        p += payload.min(8192);
        if payload <= 8192 {
            for _ in 0..3 {
                if bytes.get(p) != Some(&b'.') {
                    break;
                }
                let part = run(bytes, p + 1);
                p += 1 + part.min(4096);
                if part > 4096 {
                    break;
                }
            }
        }
        out.push_str(&text[copied..start]);
        out.push_str(REDACTED_SECRET);
        copied = p;
        search = p;
    }
    if copied == 0 {
        return text.to_string();
    }
    out.push_str(&text[copied..]);
    out
}

/// Removes the body of a private key whose `BEGIN` or `END` line is missing from `text`: a
/// terminal UI folds long output ("… +23 lines") and a card shows only the end of a long
/// segment, so half a key is common. The marker line itself is replaced by the block pattern
/// (`BEGIN`) or here (`END`). Only lines that are a single base64 run next to the marker go.
fn redact_partial_private_keys(text: &str) -> String {
    let mut lines: Vec<String> = text.split('\n').map(String::from).collect();
    let range = |re: &Regex, line: &str| -> Option<(usize, usize)> {
        if !line.contains("PRIVATE KEY-----") {
            return None;
        }
        re.find(line).map(|m| (m.start(), m.end()))
    };
    // The base64 text of a key body line, "" for a PEM header line, None for anything else.
    let body_text = |line: &str| -> Option<String> {
        if let Some(c) = private_key_body_line_regex().captures(line) {
            return Some(c.get(1).map(|m| m.as_str().to_string()).unwrap_or_default());
        }
        private_key_header_line_regex().is_match(line).then(String::new)
    };
    // A short word at the far end of a run is as likely the next line of output as key text.
    let is_doubtful = |body: &str| -> bool {
        !body.is_empty() && body.chars().count() < 16 && body.chars().all(char::is_alphabetic)
    };

    let begin_re = private_key_begin_regex();
    let end_re = private_key_end_regex();
    let mut unterminated_begins: Vec<usize> = Vec::new();
    let mut orphan_ends: Vec<usize> = Vec::new();
    let mut open_begin: Option<usize> = None;
    for (index, line) in lines.iter().enumerate() {
        let begin = range(begin_re, line);
        let end = range(end_re, line);
        if let Some(e) = end {
            if begin.map_or(true, |b| e.0 < b.0) {
                if open_begin.is_none() {
                    orphan_ends.push(index);
                }
                open_begin = None;
            }
        }
        if let Some(b) = begin {
            if let Some(open) = open_begin {
                unterminated_begins.push(open);
            }
            open_begin = if end.map_or(false, |e| e.0 > b.0) { None } else { Some(index) };
        }
    }
    if let Some(open) = open_begin {
        unterminated_begins.push(open);
    }
    if unterminated_begins.is_empty() && orphan_ends.is_empty() {
        return text.to_string();
    }

    let mut removed = std::collections::HashSet::new();
    for &index in &unterminated_begins {
        // Text after the marker on its own line means the marker is quoted in code or prose.
        let Some(b) = range(begin_re, &lines[index]) else { continue };
        if !lines[index][b.1..].trim_matches(|c: char| c == ' ' || c == '\t').is_empty() {
            continue;
        }
        let mut run: Vec<(usize, String)> = Vec::new();
        let mut next = index + 1;
        while next < lines.len() && run.len() < 4096 {
            if let Some(body) = body_text(&lines[next]) {
                run.push((next, body));
            } else if run.last().is_some_and(|(_, b)| b.is_empty())
                && lines[next].trim_matches(|c: char| c == ' ' || c == '\t').is_empty()
            {
                run.push((next, String::new()));
            } else {
                break;
            }
            next += 1;
        }
        while run.len() > 1 && run.last().is_some_and(|(_, b)| is_doubtful(b)) {
            run.pop();
        }
        removed.extend(run.into_iter().map(|(i, _)| i));
    }
    for &index in &orphan_ends {
        let mut run: Vec<(usize, String)> = Vec::new();
        let mut previous = index as isize - 1;
        while previous >= 0 && run.len() < 4096 && !removed.contains(&(previous as usize)) {
            let Some(body) = body_text(&lines[previous as usize]) else { break };
            run.push((previous as usize, body));
            previous -= 1;
        }
        while run.len() > 1 && run.last().is_some_and(|(_, b)| is_doubtful(b)) {
            run.pop();
        }
        removed.extend(run.into_iter().map(|(i, _)| i));
        if let Some(e) = range(end_re, &lines[index]) {
            let line = &lines[index];
            lines[index] = format!("{}{}{}", &line[..e.0], REDACTED_PRIVATE_KEY, &line[e.1..]);
        }
    }
    lines
        .into_iter()
        .enumerate()
        .filter(|(i, _)| !removed.contains(i))
        .map(|(_, l)| l)
        .collect::<Vec<_>>()
        .join("\n")
}

fn is_assignment_lookbehind_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || matches!(c, '_' | '.' | '?' | '&' | '#' | ';' | '/' | '-')
}

/// Masks the value in `NAME=value` and `name: value` where the name says the value is a secret
/// and the value looks like one (see `is_secret_value`).
fn redact_secret_assignments(text: &str) -> String {
    let re = secret_assignment_regex();
    let mut output = String::new();
    let mut copied = 0;
    let mut pos = 0;
    while pos <= text.len() {
        let Some(caps) = re.captures_at(text, pos) else { break };
        let whole = caps.get(0).expect("match");
        let start = whole.start();
        // The look-behind: a name right after a word character or a URL separator is not one.
        if text[..start].chars().next_back().is_some_and(is_assignment_lookbehind_char) {
            pos = start + text[start..].chars().next().map_or(1, char::len_utf8);
            continue;
        }
        pos = if whole.end() > start { whole.end() } else { start + 1 };
        let quoted = caps.get(4).or_else(|| caps.get(5));
        let is_quoted = quoted.is_some();
        let Some(value) = quoted.or_else(|| caps.get(6)) else { continue };
        let name = caps.get(2).map(|m| m.as_str()).unwrap_or("");
        let separator = caps.get(3).map(|m| m.as_str()).unwrap_or("");
        let is_environment_name = separator == "="
            && name == name.to_uppercase()
            && name.chars().any(char::is_alphabetic);
        if !is_secret_value(value.as_str(), name, is_quoted, is_environment_name) {
            continue;
        }
        output.push_str(&text[copied..value.start()]);
        output.push_str(REDACTED_SECRET);
        copied = value.end();
    }
    if copied == 0 {
        return text.to_string();
    }
    output.push_str(&text[copied..]);
    output
}

fn is_secret_value(value: &str, name: &str, is_quoted: bool, is_environment_name: bool) -> bool {
    let distinct: std::collections::HashSet<char> = value.chars().collect();
    if value.contains("REDACTED")
        || value.starts_with('$')
        || value.starts_with('%')
        || value.starts_with('*')
        || value.parse::<f64>().is_ok()
        || NON_SECRET_VALUE_WORDS.contains(&value.to_lowercase().as_str())
        || distinct.len() <= 1
    {
        return false;
    }
    let count = value.chars().count();
    if is_environment_name {
        return count >= 3;
    }
    // Outside the environment, `token` alone also names the tokens of a parser or a model.
    let minimum = if name.to_lowercase().ends_with("token") {
        16
    } else if is_quoted {
        6
    } else {
        8
    };
    if count < minimum
        || value.chars().any(char::is_whitespace)
        || !value.chars().any(char::is_alphabetic)
        || !value.chars().any(char::is_numeric)
    {
        return false;
    }
    if is_quoted {
        return true;
    }
    if value.starts_with('/') || value.starts_with("./") || value.starts_with('~') || value.contains("://") {
        return false;
    }
    !type_name_shape_regex().is_match(value)
}

/// JSON-aware secret redaction: decodes valid JSON, redacts every string leaf without touching
/// the JSON syntax, and re-encodes only when a leaf changed. Plain redaction for non-JSON.
pub fn redact_secrets_in_json(raw_json: &str) -> String {
    if !may_contain_secret_marker(raw_json, true) {
        return raw_json.to_string();
    }
    redact_json_string_leaves(raw_json, &redact_secrets)
}

/// JSON-aware audit redaction (the enterprise `230028` retry on JSON `content` payloads).
pub fn redact_sensitive_audit_patterns_in_json(raw_json: &str, aggressive: bool) -> String {
    redact_json_string_leaves(raw_json, &|s| redact_sensitive_audit_patterns(s, aggressive))
}

fn redact_json_string_leaves(raw_json: &str, transform: &dyn Fn(&str) -> String) -> String {
    if raw_json.is_empty() {
        return String::new();
    }
    let Ok(mut parsed) = serde_json::from_str::<Value>(raw_json) else {
        return transform(raw_json);
    };
    let mut changed = false;
    redact_value(&mut parsed, transform, &mut changed);
    if !changed {
        return raw_json.to_string();
    }
    serde_json::to_string(&parsed).unwrap_or_else(|_| transform(raw_json))
}

fn redact_value(value: &mut Value, transform: &dyn Fn(&str) -> String, changed: &mut bool) {
    match value {
        Value::String(s) => {
            let updated = transform(s);
            if updated != *s {
                *s = updated;
                *changed = true;
            }
        }
        Value::Array(items) => items.iter_mut().for_each(|v| redact_value(v, transform, changed)),
        Value::Object(map) => map.values_mut().for_each(|v| redact_value(v, transform, changed)),
        _ => {}
    }
}

/// The longest end of a matched domain (before one of its dots) that is still a domain and is not
/// followed by a letter, digit or `-`: the Swift pattern's `(?![A-Za-z0-9-])` with backtracking.
fn domain_end_ok(text: &str, domain_start: usize, domain_end: usize) -> Option<usize> {
    let follows_ok = |at: usize| !text[at..].chars().next().is_some_and(|c| c.is_ascii_alphanumeric() || c == '-');
    if follows_ok(domain_end) {
        return Some(domain_end);
    }
    let domain = &text[domain_start..domain_end];
    domain
        .match_indices('.')
        .map(|(i, _)| i)
        .rev()
        .find(|&i| domain_anchored_regex().is_match(&domain[..i]))
        .map(|i| domain_start + i)
}

/// Masks e-mail addresses and high-confidence secrets on every outbound card or message, so
/// credentials never leave in plain text and the enterprise Feishu DLP audit (`230028
/// EMAIL_ADDRESS`) does not reject a card. `aggressive` (the `230028` retry) also breaks `@` with
/// a zero-width space and masks phone numbers.
pub fn redact_sensitive_audit_patterns(text: &str, aggressive: bool) -> String {
    if text.is_empty() {
        return String::new();
    }
    let mut current = redact_secrets(text);
    let at_separator = if aggressive { "@\u{200B}" } else { "@" };
    if current.contains('@') {
        let mut out = String::new();
        let mut copied = 0;
        let mut pos = 0;
        let re = email_audit_regex();
        while let Some(caps) = re.captures_at(&current, pos) {
            let whole = caps.get(0).expect("match");
            let start = whole.start();
            let next_pos = start + current[start..].chars().next().map_or(1, char::len_utf8);
            let behind_ok = !current[..start]
                .chars()
                .next_back()
                .is_some_and(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '%' | '+' | '-'));
            let domain = caps.get(2).expect("domain");
            let end = if behind_ok { domain_end_ok(&current, domain.start(), domain.end()) } else { None };
            let Some(end) = end else {
                pos = next_pos;
                continue;
            };
            let local = caps.get(1).expect("local").as_str();
            let visible: String = local.chars().take(2).collect();
            out.push_str(&current[copied..start]);
            out.push_str(&format!("{visible}***{at_separator}{}", &current[domain.start()..end]));
            copied = end;
            pos = end;
        }
        if copied > 0 {
            out.push_str(&current[copied..]);
            current = out;
        }
    }
    if aggressive {
        if current.contains("***@") {
            let mut out = String::new();
            let mut copied = 0;
            let mut pos = 0;
            let re = masked_email_audit_regex();
            while let Some(caps) = re.captures_at(&current, pos) {
                let whole = caps.get(0).expect("match");
                let domain = caps.get(1).expect("domain");
                match domain_end_ok(&current, domain.start(), domain.end()) {
                    Some(end) => {
                        out.push_str(&current[copied..whole.start()]);
                        out.push_str(&format!("***@\u{200B}{}", &current[domain.start()..end]));
                        copied = end;
                        pos = end;
                    }
                    None => pos = whole.start() + 1,
                }
            }
            if copied > 0 {
                out.push_str(&current[copied..]);
                current = out;
            }
        }
        let mut out = String::new();
        let mut copied = 0;
        let mut pos = 0;
        let re = phone_audit_regex();
        while let Some(caps) = re.captures_at(&current, pos) {
            let whole = caps.get(0).expect("match");
            let digit_before = current[..whole.start()].chars().next_back().is_some_and(|c| c.is_ascii_digit());
            let digit_after = current[whole.end()..].chars().next().is_some_and(|c| c.is_ascii_digit());
            if digit_before || digit_after {
                pos = whole.start() + 1;
                continue;
            }
            out.push_str(&current[copied..whole.start()]);
            out.push_str(&format!("{}****{}", &caps[1], &caps[2]));
            copied = whole.end();
            pos = whole.end();
        }
        if copied > 0 {
            out.push_str(&current[copied..]);
            current = out;
        }
    }
    current
}

#[cfg(test)]
mod tests {
    //! Ported from apps/macos/Tests/FugueTests/FeishuSecretRedactionTests.swift.
    use super::*;
    use std::time::{Duration, Instant};

    fn redact(text: &str) -> String {
        redact_secrets(text)
    }

    #[test]
    fn values_assigned_to_secret_names_are_masked() {
        let cases = [
            ("DB_PASSWORD=postgres", "DB_PASSWORD=[REDACTED_SECRET]"),
            ("export API_TOKEN='my pass phrase'", "export API_TOKEN='[REDACTED_SECRET]'"),
            ("NPM_TOKEN=npm_a1B2c3D4e5 npm publish", "NPM_TOKEN=[REDACTED_SECRET] npm publish"),
            ("CLIENT_SECRET=\"s3cr3t\"", "CLIENT_SECRET=\"[REDACTED_SECRET]\""),
            ("MYSQL_PASSWD=root OPENAI_API_KEY=abc", "MYSQL_PASSWD=[REDACTED_SECRET] OPENAI_API_KEY=[REDACTED_SECRET]"),
            ("password: \"hunter2\"", "password: \"[REDACTED_SECRET]\""),
            ("  db_password: tr0ub4dor3", "  db_password: [REDACTED_SECRET]"),
            ("passwd = s3cr3tpw9", "passwd = [REDACTED_SECRET]"),
            (
                r#"{"client_secret": "a1b2c3d4e5", "scope": "read"}"#,
                r#"{"client_secret": "[REDACTED_SECRET]", "scope": "read"}"#,
            ),
            ("X-Api-Key: 9f8e7d6c5b4a3210", "X-Api-Key: [REDACTED_SECRET]"),
            ("mysql --password=hunter2x9 -h db", "mysql --password=[REDACTED_SECRET] -h db"),
            ("let apiKey = \"k3y-live-0042\"", "let apiKey = \"[REDACTED_SECRET]\""),
            ("signing_key := \"0a1b2c3d4e5f\"", "signing_key := \"[REDACTED_SECRET]\""),
            ("auth_token: 0123456789abcdef0123", "auth_token: [REDACTED_SECRET]"),
            ("\"refreshToken\":\"1//0gAbCdEfGhIjKlMnOpQr\"", "\"refreshToken\":\"[REDACTED_SECRET]\""),
        ];
        for (input, expected) in cases {
            assert_eq!(redact(input), expected, "{input}");
        }
        let card = serde_json::to_string(&serde_json::json!({ "text": "DB_PASSWORD=postgres\nready" })).unwrap();
        let card_out = redact_secrets_in_json(&card);
        assert!(!card_out.contains("postgres"));
        assert!(card_out.contains("DB_PASSWORD=[REDACTED_SECRET]"));
    }

    #[test]
    fn prose_and_code_that_only_mention_secrets_are_unchanged() {
        let unchanged = [
            "Used 12.3k tokens (token: 15234)",
            "max_tokens=4096 temperature=0.2",
            r#"{"total_tokens": 1234, "next_token": null}"#,
            "token_count = 42",
            "MAX_TOKEN=4096",
            "Token usage: 1234 input, 567 output",
            "stop_token = \"<|im_end|>\"",
            r#"{"token": "Hello", "logprob": -0.12}"#,
            "let token: Uint8Array",
            "token: uint64",
            "apiKey: string;",
            "password: str",
            "secret: Optional[str] = None",
            "secret: Vec<u8>",
            "private_key: Ed25519PrivateKey",
            "signing_key = Curve25519",
            "func login(password: String, token: String)",
            "connect(host, password=password, token=token)",
            "if password == \"\" { return }",
            "token := parser.next()",
            "self.token = response.token",
            "api_key = os.environ[\"OPENAI_API_KEY\"]",
            "password = getpass.getpass()",
            "case accessToken = \"access_token\"",
            r#"{"password": "Password", "token": "Token"}"#,
            "password_hash = \"5f4dcc3b5aa765d61d8327deb882cf99\"",
            "secret_name: db-credentials-v2",
            "private_key: /etc/ssl/private/server1.pem",
            "TOKEN=$GITHUB_TOKEN",
            "PASSWORD=${DB_PASSWORD}",
            "DEBUG_TOKEN=true",
            "password: ********",
            "PWD=/Users/me/repos/app2",
            "The token: the smallest unit a model reads.",
            "Enter your password: ",
            "Forgot your password? Reset the secret key in settings.",
            "secretKeyRef:\n  name: db-secret\n  key: password",
            "bearer of good news",
            "https://example.com/callback?token=abc123def456ghi789&state=xyz",
            "http://127.0.0.1:7681/s/0196a3f2/?viewToken=0123456789abcdef0123456789abcdef",
            "[open](http://10.0.0.2:7681/s/0196a3f2/?token=0123456789abcdef0123456789abcdef)",
        ];
        for text in unchanged {
            assert_eq!(redact(text), text);
            assert_eq!(redact_sensitive_audit_patterns(text, false), text);
        }
        let card = "  { \"z\": 1, \"a\": \"12.3k tokens · 4 secrets rotated · key points below\" }  ";
        assert_eq!(redact_secrets_in_json(card), card);
    }

    #[test]
    fn audit_patterns_mask_emails_and_phones() {
        assert_eq!(
            redact_sensitive_audit_patterns("Author: Jane <jane.doe@example.com>", false),
            "Author: Jane <ja***@example.com>"
        );
        assert_eq!(
            redact_sensitive_audit_patterns("mail jane@example.com, call 13812345678", true),
            "mail ja***@\u{200B}example.com, call 138****5678"
        );
        // Part of a longer number, or a domain that runs on, is left alone.
        assert_eq!(redact_sensitive_audit_patterns("id 913812345678", true), "id 913812345678");
        assert_eq!(redact_sensitive_audit_patterns("x@y.example.c0m", false), "x***@y.example.c0m");
    }

    #[test]
    fn new_patterns_stay_linear_on_large_inputs() {
        fn assert_fast(name: &str, input: &str) {
            let start = Instant::now();
            let _ = redact_sensitive_audit_patterns(input, false);
            // Debug builds are several times slower than the app's release build: a quadratic
            // pattern would still take minutes, not seconds.
            assert!(start.elapsed() < Duration::from_secs(5), "{name} must stay linear: {:?}", start.elapsed());
        }
        assert_fast("secret words", &("password secret token api_key ".repeat(3_500) + "token=x1"));
        assert_fast("many assignments", &"DB_PASSWORD=postgres9 next ".repeat(3_500));
        assert_fast("separators", &("a: b = c; ".repeat(10_000) + "token=x1"));
        assert_fast("long name", &("a.b-c_".repeat(17_000) + "token=abc"));
        assert_fast("near misses", &("tokenizer_passwords_secrets.keys ".repeat(3_000) + "token: abc"));
        assert_fast("jwt starts", &"eyJ".repeat(35_000));
        assert_fast("jwt without dots", &("eyJ".to_string() + &"aB3_".repeat(25_000)));
    }
}
