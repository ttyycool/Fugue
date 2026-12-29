//! Decode the server's git porcelain and unified patch without losing file
//! names or counting hunk headers as changes.
use serde_json::Value;

#[derive(Default, PartialEq)]
pub(super) struct Changes {
    pub repo: bool,
    pub branch: String,
    pub files: Vec<Patch>,
    pub truncated: bool,
}
#[derive(Default, PartialEq)]
pub(super) struct Patch {
    pub path: String,
    pub status: String,
    pub lines: Vec<Line>,
    pub binary: bool,
    pub added: usize,
    pub removed: usize,
}
#[derive(PartialEq)]
pub(super) struct Line {
    pub old: Option<u64>,
    pub new: Option<u64>,
    pub mark: char,
    pub text: String,
}

fn unquote(name: &str) -> String {
    let Some(inner) = name.strip_prefix('"').and_then(|v| v.strip_suffix('"')) else {
        return name.to_owned();
    };
    let mut bytes = inner.bytes().peekable();
    let mut result = Vec::new();
    while let Some(c) = bytes.next() {
        if c != b'\\' {
            result.push(c);
            continue;
        }
        let Some(next) = bytes.next() else { break };
        match next {
            b'0'..=b'3' => {
                let mut n = next - b'0';
                for _ in 0..2 {
                    if let Some(d) = bytes.next_if(|b| matches!(b, b'0'..=b'7')) {
                        n = n * 8 + (d - b'0');
                    }
                }
                result.push(n);
            }
            b'n' => result.push(b'\n'),
            b't' => result.push(b'\t'),
            b'r' => result.push(b'\r'),
            _ => result.push(next),
        }
    }
    String::from_utf8_lossy(&result).into_owned()
}

fn hunk(header: &str) -> Option<(u64, u64)> {
    let mut parts = header.strip_prefix("@@ ")?.split_ascii_whitespace();
    let number = |part: &str, sign: char| {
        part.strip_prefix(sign)?
            .split(',')
            .next()?
            .parse::<u64>()
            .ok()
    };
    Some((number(parts.next()?, '-')?, number(parts.next()?, '+')?))
}

impl Changes {
    pub fn totals(&self) -> (usize, usize) {
        self.files
            .iter()
            .fold((0, 0), |(a, d), f| (a + f.added, d + f.removed))
    }
    pub fn parse(data: &Value) -> Self {
        let mut result = Self {
            repo: data["is_repo"] == true,
            branch: data["branch"].as_str().unwrap_or("").into(),
            ..Default::default()
        };
        if let Some(rows) = data["files"].as_array() {
            for row in rows {
                let Some(raw) = row["path"].as_str() else {
                    continue;
                };
                let status = row["status"].as_str().unwrap_or("").trim();
                let name = if status.contains(['R', 'C']) {
                    raw.split_once(" -> ").map_or(raw, |(_, new)| new)
                } else {
                    raw
                };
                result.files.push(Patch {
                    path: unquote(name),
                    status: if status == "??" {
                        "?".into()
                    } else {
                        status.to_owned()
                    },
                    ..Default::default()
                });
            }
        }
        let mut current: Option<usize> = None;
        let mut nums = None;
        for text in data["diff"].as_str().unwrap_or("").lines() {
            if text == "… (diff truncated)" {
                result.truncated = true;
                break;
            }
            if let Some(rest) = text.strip_prefix("diff --git ") {
                nums = None;
                current = result
                    .files
                    .iter()
                    .position(|p| rest == format!("a/{} b/{}", p.path, p.path));
                if current.is_none() {
                    let tail = rest
                        .rsplit_once(" \"b/")
                        .map(|(_, p)| format!("\"b/{p}"))
                        .or_else(|| rest.rsplit_once(" b/").map(|(_, p)| format!("b/{p}")));
                    if let Some(tail) = tail {
                        let path = unquote(&tail);
                        current = result
                            .files
                            .iter()
                            .position(|p| Some(p.path.as_str()) == path.strip_prefix("b/"));
                    }
                }
                continue;
            }
            if nums.is_none() {
                if let Some(path) = text.strip_prefix("+++ ") {
                    let name = unquote(path.trim_end_matches('\t'));
                    if let Some(rel) = name.strip_prefix("b/") {
                        current = result.files.iter().position(|p| p.path == rel);
                    }
                    continue;
                }
            }
            let Some(file) = current.and_then(|i| result.files.get_mut(i)) else {
                continue;
            };
            if text.starts_with("Binary files ") || text == "GIT binary patch" {
                file.binary = true;
                continue;
            }
            if text.starts_with("@@ ") {
                nums = hunk(text);
                file.lines.push(Line {
                    mark: '@',
                    text: text.into(),
                    old: None,
                    new: None,
                });
                continue;
            }
            let Some((old, new)) = &mut nums else {
                continue;
            };
            let Some(mark) = text.chars().next() else {
                continue;
            };
            let advance = |n: &mut u64| {
                let pos = *n;
                *n = n.saturating_add(1);
                Some(pos)
            };
            let (left, right) = match mark {
                '+' => {
                    file.added += 1;
                    (None, advance(new))
                }
                '-' => {
                    file.removed += 1;
                    (advance(old), None)
                }
                ' ' => (advance(old), advance(new)),
                '\\' => (None, None),
                _ => continue,
            };
            file.lines.push(Line {
                old: left,
                new: right,
                mark,
                text: text[1..].to_owned(),
            });
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn utf8_quoted_paths_and_hunks_keep_dual_gutters() {
        let path = r#""src/\344\270\255 \346\226\207.rs""#;
        let data = json!({"is_repo":true,"files":[{"path":path,"status":"M"},{"path":"new.md","status":"??"}],
            "diff":"diff --git a/foo b/foo\n--- a/foo\n+++ b/src/中 文.rs\n@@ -1,2 +3,2 @@\n context\n-old\n+++ value\n@@ -14 +35 @@\n-a\n+b\n… (diff truncated)"});
        let s = Changes::parse(&data);
        let p = &s.files[0];
        assert_eq!(p.path, "src/中 文.rs");
        assert_eq!((p.added, p.removed), (2, 2));
        assert_eq!(p.lines[3].text, "++ value");
        assert_eq!((p.lines[2].old, p.lines[2].new), (Some(2), None));
        assert_eq!(p.lines[6].new, Some(35));
        assert_eq!(s.files[1].status, "?");
        assert!(s.truncated);
    }
    #[test]
    fn deleted_and_binary_files_do_not_bleed_into_each_other() {
        let r = Changes::parse(
            &json!({"files":[{"path":"first a.rs","status":"D"},{"path":"image","status":"M"}],
            "diff":"diff --git a/first a.rs b/first a.rs\n+++ /dev/null\n@@ -1 +0,0 @@\n-x\ndiff --git a/image b/image\nBinary files a/image and b/image differ"}),
        );
        assert_eq!(r.files[0].removed, 1);
        assert!(!r.files[0].binary);
        assert!(r.files[1].binary);
    }
}
