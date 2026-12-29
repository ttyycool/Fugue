//! Keep byte ranges in the original string. Both file rows and fenced blocks
//! feed these spans into the same selection-aware text renderer.
use super::{Mark, Range};

// Keyword groups follow DeckCodeTokenizer in DeckMarkdownParser.swift.
fn swift(s: &str) -> bool {
    matches!(
        s,
        "import"
            | "struct"
            | "class"
            | "enum"
            | "protocol"
            | "extension"
            | "func"
            | "var"
            | "let"
            | "public"
            | "private"
            | "internal"
            | "fileprivate"
            | "open"
            | "static"
            | "final"
            | "override"
            | "if"
            | "else"
            | "switch"
            | "case"
            | "default"
            | "for"
            | "while"
            | "repeat"
            | "guard"
            | "return"
            | "throw"
            | "throws"
            | "try"
            | "catch"
            | "async"
            | "await"
            | "actor"
            | "self"
            | "Self"
            | "nil"
            | "true"
            | "false"
            | "in"
            | "where"
            | "some"
            | "any"
            | "init"
            | "deinit"
            | "mutating"
    )
}
fn rust(s: &str) -> bool {
    matches!(
        s,
        "use"
            | "mod"
            | "pub"
            | "fn"
            | "struct"
            | "enum"
            | "trait"
            | "impl"
            | "for"
            | "let"
            | "mut"
            | "const"
            | "static"
            | "if"
            | "else"
            | "match"
            | "loop"
            | "while"
            | "return"
            | "async"
            | "await"
            | "move"
            | "self"
            | "Self"
            | "super"
            | "crate"
            | "where"
            | "type"
            | "as"
            | "in"
            | "ref"
            | "true"
            | "false"
    )
}
fn js(s: &str) -> bool {
    matches!(
        s,
        "import"
            | "export"
            | "from"
            | "default"
            | "function"
            | "const"
            | "let"
            | "var"
            | "return"
            | "if"
            | "else"
            | "switch"
            | "case"
            | "for"
            | "while"
            | "async"
            | "await"
            | "try"
            | "catch"
            | "throw"
            | "new"
            | "class"
            | "extends"
            | "interface"
            | "type"
            | "true"
            | "false"
            | "null"
            | "undefined"
    )
}
fn py(s: &str) -> bool {
    matches!(
        s,
        "import"
            | "from"
            | "as"
            | "def"
            | "class"
            | "return"
            | "if"
            | "elif"
            | "else"
            | "for"
            | "while"
            | "in"
            | "not"
            | "and"
            | "or"
            | "is"
            | "try"
            | "except"
            | "finally"
            | "with"
            | "async"
            | "await"
            | "yield"
            | "lambda"
            | "pass"
            | "break"
            | "continue"
            | "True"
            | "False"
            | "None"
            | "self"
    )
}
fn shell(s: &str) -> bool {
    matches!(
        s,
        "if" | "then"
            | "else"
            | "elif"
            | "fi"
            | "for"
            | "do"
            | "done"
            | "case"
            | "esac"
            | "in"
            | "function"
            | "export"
            | "local"
            | "return"
            | "exit"
            | "echo"
            | "cd"
            | "git"
            | "cargo"
            | "swift"
    )
}

fn keyword(lang: &str, word: &str) -> bool {
    match lang {
        "swift" => swift(word),
        "rs" | "rust" => rust(word),
        "ts" | "tsx" | "typescript" | "js" | "jsx" | "javascript" | "mjs" => js(word),
        "py" | "python" => py(word),
        "sh" | "zsh" | "bash" | "shell" => shell(word),
        "json" => matches!(word, "true" | "false" | "null"),
        _ => swift(word) || rust(word) || js(word),
    }
}

fn diff(line: &str) -> Option<Mark> {
    if line.starts_with('+') && !line.starts_with("+++") {
        Some(Mark::Addition)
    } else if line.starts_with('-') && !line.starts_with("---") {
        Some(Mark::Deletion)
    } else if line.starts_with("@@") || line.starts_with("diff ") {
        Some(Mark::Hunk)
    } else {
        None
    }
}

pub(super) fn spans(text: &str, lang: &str) -> Vec<(Range<usize>, Mark)> {
    let mut out = Vec::new();
    let hash = matches!(
        lang,
        "python" | "py" | "bash" | "sh" | "zsh" | "shell" | "yaml" | "yml" | "toml" | "ruby"
    );
    let mut start = 0;
    for line in text.split('\n') {
        let base = start;
        start += line.len() + 1;
        if matches!(lang, "diff" | "patch") {
            if let Some(kind) = diff(line) {
                out.push((base..base + line.len(), kind));
                continue;
            }
        }
        let mut chars = line.char_indices().peekable();
        while let Some((i, ch)) = chars.next() {
            let kind = if (hash && ch == '#')
                || (!hash && lang != "json" && ch == '/' && line[i..].starts_with("//"))
            {
                out.push((base + i..base + line.len(), Mark::Comment));
                break;
            } else if matches!(ch, '\'' | '"') {
                while let Some((_, next)) = chars.next() {
                    if next == ch {
                        break;
                    }
                    if next == '\\' {
                        chars.next();
                    }
                }
                Mark::String
            } else if ch.is_numeric() {
                while chars
                    .next_if(|(_, c)| {
                        c.is_numeric() || c.is_ascii_hexdigit() || matches!(*c, '.' | '_' | 'x')
                    })
                    .is_some()
                {}
                Mark::Number
            } else if ch == '_'
                || ch.is_alphabetic()
                || (ch == '@'
                    && chars
                        .peek()
                        .is_some_and(|(_, c)| c.is_alphabetic() || *c == '_'))
            {
                while chars
                    .next_if(|(_, c)| c.is_alphanumeric() || *c == '_')
                    .is_some()
                {}
                let word = &line[i..chars.peek().map_or(line.len(), |p| p.0)];
                if keyword(lang, word) {
                    Mark::Keyword
                } else if ch == '@' || ch.is_uppercase() && word.len() > ch.len_utf8() {
                    Mark::Type
                } else {
                    continue;
                }
            } else {
                continue;
            };
            let end = chars.peek().map_or(line.len(), |p| p.0);
            out.push((base + i..base + end, kind));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    fn tokens<'a>(text: &'a str, lang: &str) -> Vec<(&'a str, Mark)> {
        spans(text, lang)
            .into_iter()
            .map(|(r, k)| (&text[r], k))
            .collect()
    }
    #[test]
    fn comments_and_keywords_follow_the_selected_language() {
        let code = "fn def local async";
        assert_eq!(
            tokens(code, "rs"),
            [("fn", Mark::Keyword), ("async", Mark::Keyword)]
        );
        assert_eq!(
            tokens(code, "python"),
            [("def", Mark::Keyword), ("async", Mark::Keyword)]
        );
        assert_eq!(tokens(code, "bash"), [("local", Mark::Keyword)]);
        assert_eq!(
            tokens("#note\nn = 1 // 4", "py"),
            [
                ("#note", Mark::Comment),
                ("1", Mark::Number),
                ("4", Mark::Number)
            ]
        );
        assert_eq!(
            tokens("true // null", "json"),
            [("true", Mark::Keyword), ("null", Mark::Keyword)]
        );
    }
    #[test]
    fn escaped_strings_numbers_and_attributes_keep_utf8_offsets() {
        let sample = r#"@MainActor let 名称 = "a\"//中" // 😀
let 值 = 0x2A_35"#;
        assert_eq!(
            tokens(sample, "swift"),
            [
                ("@MainActor", Mark::Type),
                ("let", Mark::Keyword),
                (r#""a\"//中""#, Mark::String),
                ("// 😀", Mark::Comment),
                ("let", Mark::Keyword),
                ("0x2A_35", Mark::Number)
            ]
        );
    }
    #[test]
    fn patch_headers_are_not_added_or_deleted_lines() {
        let text = "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-old\n+new";
        assert_eq!(
            tokens(text, "diff"),
            [
                ("diff --git a/a b/a", Mark::Hunk),
                ("@@ -1 +1 @@", Mark::Hunk),
                ("-old", Mark::Deletion),
                ("+new", Mark::Addition)
            ]
        );
    }
}
