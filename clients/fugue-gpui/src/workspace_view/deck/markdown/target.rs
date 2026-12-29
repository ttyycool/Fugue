//! DeckPreviewTarget semantics. Parse the display spelling separately from
//! the path used on the host. Parsing a transcript never reads the filesystem.
use super::Link;

fn known_file(name: &str) -> bool {
    if matches!(
        name,
        "Makefile" | "Dockerfile" | "Package.swift" | "Podfile" | "Gemfile" | "README"
    ) {
        return true;
    }
    let Some((stem, ext)) = name.rsplit_once('.') else {
        return false;
    };
    stem.chars().any(|c| c.is_alphanumeric() || c == '_')
        && matches!(
            ext.to_ascii_lowercase().as_str(),
            "swift"
                | "m"
                | "mm"
                | "h"
                | "hpp"
                | "c"
                | "cc"
                | "cpp"
                | "rs"
                | "go"
                | "py"
                | "rb"
                | "php"
                | "java"
                | "kt"
                | "kts"
                | "js"
                | "jsx"
                | "mjs"
                | "cjs"
                | "ts"
                | "tsx"
                | "vue"
                | "svelte"
                | "css"
                | "scss"
                | "less"
                | "html"
                | "htm"
                | "md"
                | "mdx"
                | "markdown"
                | "txt"
                | "log"
                | "json"
                | "jsonl"
                | "yml"
                | "yaml"
                | "toml"
                | "ini"
                | "cfg"
                | "conf"
                | "xml"
                | "plist"
                | "csv"
                | "tsv"
                | "sql"
                | "sh"
                | "bash"
                | "zsh"
                | "fish"
                | "lock"
                | "gradle"
                | "env"
                | "xcconfig"
                | "pbxproj"
                | "entitlements"
                | "strings"
                | "storyboard"
                | "xib"
                | "ipynb"
                | "proto"
                | "graphql"
                | "dockerfile"
                | "makefile"
                | "cmake"
                | "lua"
                | "dart"
                | "scala"
                | "cs"
                | "fs"
                | "ex"
                | "exs"
                | "erl"
                | "zig"
                | "png"
                | "jpg"
                | "jpeg"
                | "gif"
                | "webp"
                | "heic"
                | "tiff"
                | "tif"
                | "bmp"
                | "ico"
                | "svg"
                | "pdf"
        )
}

fn location(text: &str) -> Option<(&str, Option<usize>)> {
    if let Some((path, suffix)) = text.rsplit_once("#L") {
        let digits = suffix.split('-').next()?;
        let n = digits.parse::<usize>().ok().filter(|n| *n > 0)?;
        return Some((path, Some(n)));
    }
    let mut path = text;
    let mut line = None;
    for _ in 0..2 {
        let Some((prefix, last)) = path.rsplit_once(':') else {
            break;
        };
        let Some(n) = last
            .strip_prefix('L')
            .unwrap_or(last)
            .parse::<usize>()
            .ok()
            .filter(|n| *n > 0)
        else {
            break;
        };
        line = Some(n);
        path = prefix;
    }
    Some((path, line))
}

fn drive(path: &str) -> bool {
    path.as_bytes().first().is_some_and(u8::is_ascii_alphabetic)
        && path.as_bytes().get(1..3) == Some(b":/")
}

pub(in crate::workspace_view::deck) fn rooted(path: &str) -> bool {
    path.starts_with('/') || path.starts_with("~/") || drive(path)
}

pub(super) fn parse(raw: &str, explicit: bool) -> Option<Link> {
    let value = raw.trim();
    if value.is_empty() || value.chars().any(char::is_control) {
        return None;
    }
    let begins = |prefix: &str| {
        value
            .get(..prefix.len())
            .is_some_and(|s| s.eq_ignore_ascii_case(prefix))
    };
    if begins("http://") || begins("https://") || value.starts_with("www.") {
        if value.chars().any(char::is_whitespace) {
            return None;
        }
        let address = if value.starts_with("www.") {
            format!("https://{value}")
        } else {
            value.to_owned()
        };
        let url = url::Url::parse(&address).ok()?;
        return url.host_str().is_some().then(|| Link::Web(url.to_string()));
    }
    if !explicit
        && (!(3..=400).contains(&value.chars().count())
            || value.starts_with('-')
            || value.chars().any(char::is_whitespace)
            || value.contains("://"))
    {
        return None;
    }
    let file_url = begins("file://");
    let spelling = if file_url {
        let rest = &value[7..];
        // Never send a file authority or network share to the local filesystem.
        let rest = rest
            .strip_prefix("localhost")
            .filter(|s| s.starts_with('/'))
            .unwrap_or(rest);
        if !rest.starts_with('/') || rest.starts_with("//") {
            return None;
        }
        if drive(&rest[1..]) {
            &rest[1..]
        } else {
            rest
        }
    } else {
        value
    };
    let original = if explicit {
        percent_encoding::percent_decode_str(spelling)
            .decode_utf8()
            .ok()?
            .into_owned()
    } else {
        spelling.to_owned()
    };
    let (raw_path, line) = location(&original)?;
    let normalized = raw_path.replace('\\', "/");
    let path = normalized.strip_prefix("./").unwrap_or(&normalized);
    if path.starts_with("//")
        || raw_path.starts_with('\\')
        || path.contains(['?', '#', '*', '<', '>', '|', '"'])
        || path.chars().any(char::is_control)
    {
        return None;
    }
    let tail = if drive(path) {
        &path[3..]
    } else {
        path.strip_prefix('/').unwrap_or(path)
    };
    if tail.contains(':') || tail.split('/').any(|part| matches!(part, "" | ".." | ".")) {
        return None;
    }
    let name = tail.rsplit('/').next()?;
    let absolute = rooted(path);
    if (!explicit || absolute) && !known_file(name) && !(absolute && tail.contains('/')) {
        return None;
    }
    Some(Link::File {
        path: path.to_owned(),
        line,
        original,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn code_spans_follow_deck_filename_rules() {
        for path in [
            "Sources/a.swift",
            "a.swift:42",
            "~/notes/todo.md",
            "/etc/hosts",
            "Package.swift",
            "Makefile",
            "Dockerfile",
            "README",
            "src/中文.RS",
            r"D:\src\README",
        ] {
            assert!(
                matches!(parse(path, false), Some(Link::File { .. })),
                "{path}"
            );
        }
        for text in [
            "store.activeTranscript",
            "foo.bar",
            "let x = 1",
            "--verbose",
            "-config.md",
            "Sources/",
            ".swift",
            "total/count",
            "a/b",
            "https://example.com a",
        ] {
            assert!(parse(text, false).is_none(), "{text}")
        }
        assert!(parse(&format!("{}.swift", "a".repeat(400)), false).is_none());
        assert!(parse("assets/info.custom", true).is_some());
    }
    #[test]
    fn windows_drives_columns_and_file_urls_are_distinct_from_schemes() {
        let file = |path: &str, line, original: &str| {
            Some(Link::File {
                path: path.into(),
                line: Some(line),
                original: original.into(),
            })
        };
        assert_eq!(
            parse(r"D:\repo\app\状态.rs:44:2", false),
            file("D:/repo/app/状态.rs", 44, r"D:\repo\app\状态.rs:44:2")
        );
        assert_eq!(
            parse("file:///D:/repo/a%20b.rs#L3-L8", true),
            file("D:/repo/a b.rs", 3, "D:/repo/a b.rs#L3-L8")
        );
        assert_eq!(
            parse("file:///tmp/a%20b.swift#L3", true),
            file("/tmp/a b.swift", 3, "/tmp/a b.swift#L3")
        );
        assert_eq!(
            parse("file://localhost/D:/repo/main.py:4", true),
            file("D:/repo/main.py", 4, "D:/repo/main.py:4")
        );
        for bad in [
            r"\\host\share\a.rs",
            "file://server/path/file.rs",
            "file:////host/share/test.rs",
            "C:partial.rs",
            "app/file.rs:stream",
            "D:/../outside.rs",
            "file:///D:/root/%2e%2e/a.rs",
            "D:/x/\0a.md",
            "javascript:alert",
            "foo://domain/test.rs",
        ] {
            assert!(parse(bad, true).is_none(), "{bad}");
        }
    }
}
