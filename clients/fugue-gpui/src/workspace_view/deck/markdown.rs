//! Deck's block grammar. A reply can still be streaming: an open fence
//! consumes the rest of the reply without modifying the transcript.
pub(super) mod ansi;
mod syntax;
use regex::Regex;
use std::{ops::Range, sync::LazyLock};

#[derive(Debug, PartialEq, Eq)]
pub enum Block {
    Text(usize),
    Heading(usize, usize),
    Quote(usize),
    Code(String, usize),
    List(Vec<(Option<u16>, usize)>),
    Table(Vec<Vec<usize>>),
    Divider,
}

#[derive(Debug, PartialEq, Eq, Clone)]
pub enum Link {
    Web(String),
    File {
        path: String,
        line: Option<usize>,
        original: String,
    },
}

mod target;
pub(super) use target::{known_extension, rooted};
pub(super) fn link(raw: &str, explicit: bool) -> Option<Link> {
    target::parse(raw, explicit)
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub enum Mark {
    #[default]
    Plain,
    Strong,
    Em,
    Mono,
    Comment,
    Keyword,
    Number,
    String,
    Type,
    Addition,
    Deletion,
    Hunk,
    Terminal(ansi::Style),
}

#[derive(Debug, Default)]
pub struct Piece {
    pub text: String,
    pub styles: Vec<(Range<usize>, Mark)>,
    pub links: Vec<(Range<usize>, Link)>,
}
impl Piece {
    // PTY text is literal. Recognize web links without interpreting Markdown or paths.
    pub(super) fn dialog(text: &str) -> Self {
        static URL: LazyLock<Regex> =
            LazyLock::new(|| Regex::new(r"https?://[^\s<>\x60]+").unwrap());
        let mut piece = Self::plain(text);
        for m in URL.find_iter(text) {
            let raw = m
                .as_str()
                .trim_end_matches(['.', ',', ';', ')', ']', '!', '。', '，']);
            if let Some(dest @ Link::Web(_)) = link(raw, false) {
                piece.links.push((m.start()..m.start() + raw.len(), dest));
            }
        }
        piece
    }
    pub(super) fn plain(text: &str) -> Self {
        Self {
            text: text.into(),
            ..Default::default()
        }
    }
    fn inline(raw: &str) -> Self {
        static INLINE: LazyLock<Regex> = LazyLock::new(|| {
            Regex::new(
            r#"\\([\\*_~\[\]\x60])|\x60([^\x60\n]+)\x60|\[([^\]\n]+)\]\(([^()\n]+)\)|\*\*([^*\n]+)\*\*|__([^_\n]+)__|\*([^*\n]+)\*|(?:https?://|www\.)[^\s<>，。！？、\x60]+"#).unwrap()
        });
        let mut out = Self::default();
        let mut offset = 0;
        for cap in INLINE.captures_iter(raw) {
            let m = cap.get(0).unwrap();
            out.text.push_str(&raw[offset..m.start()]);
            let start = out.text.len();
            let mut end = m.end();
            let (body, mark, url) = if let Some(s) = cap.get(1) {
                (s.as_str(), Mark::Plain, None)
            } else if let Some(s) = cap.get(2) {
                (s.as_str(), Mark::Mono, link(s.as_str(), false))
            } else if let Some(s) = cap.get(3) {
                (s.as_str(), Mark::Plain, link(&cap[4], true))
            } else if let Some(s) = cap.get(5).or_else(|| cap.get(6)) {
                (s.as_str(), Mark::Strong, None)
            } else if let Some(s) = cap.get(7) {
                (s.as_str(), Mark::Em, None)
            } else {
                let addr = m.as_str().trim_end_matches(['.', ',', ';', ')', ']', '!']);
                end = m.start() + addr.len();
                (addr, Mark::Plain, link(addr, false))
            };
            out.text.push_str(body);
            let range = start..out.text.len();
            if mark != Mark::Plain {
                out.styles.push((range.clone(), mark));
            }
            if let Some(dest) = url {
                out.links.push((range, dest));
            }
            offset = end;
        }
        out.text.push_str(&raw[offset..]);
        out
    }
    pub(super) fn code(text: String, lang: &str) -> Self {
        let styles = syntax::spans(&text, lang);
        Self {
            text,
            styles,
            links: vec![],
        }
    }
}
fn rule(s: &str) -> bool {
    let mut chars = s.bytes().filter(|b| *b != b' ');
    let Some(first @ (b'-' | b'_' | b'*')) = chars.next() else {
        return false;
    };
    chars.next() == Some(first) && chars.next() == Some(first) && chars.all(|b| b == first)
}
fn item(s: &str) -> Option<(Option<u16>, &str)> {
    for prefix in ["- ", "* ", "+ ", "• "] {
        if let Some(body) = s.strip_prefix(prefix) {
            return Some((None, body.trim()));
        }
    }
    let n = s.bytes().take_while(u8::is_ascii_digit).count();
    if !(1..=4).contains(&n) {
        return None;
    }
    let rest = &s[n..];
    let body = rest
        .strip_prefix(". ")
        .or_else(|| rest.strip_prefix(") "))?;
    Some((Some(s[..n].parse().ok()?), body.trim()))
}
fn cells(s: &str) -> impl Iterator<Item = &str> {
    let s = s.strip_prefix('|').unwrap_or(s);
    s.strip_suffix('|').unwrap_or(s).split('|').map(str::trim)
}

#[derive(Debug, Default)]
pub struct Document {
    pub sent: Vec<super::quotes::SentCard>,
    pub blocks: Vec<Block>,
    pub pieces: Vec<Piece>,
}
impl Document {
    fn add(&mut self, p: Piece) -> usize {
        self.pieces.push(p);
        self.pieces.len() - 1
    }
    pub fn parse(raw: &str, user: bool) -> Self {
        let mut doc = Self::default();
        if user {
            if let Some(sent) = super::quotes::SentPrompt::parse(raw) {
                for (card, body) in sent.quotes {
                    doc.sent.push(card);
                    doc.add(Piece::plain(&body));
                }
                if !sent.body.is_empty() {
                    let id = doc.add(Piece::plain(&sent.body));
                    doc.blocks.push(Block::Text(id));
                }
            } else {
                doc.add(Piece::plain(raw));
                doc.blocks.push(Block::Text(0));
            }
            return doc;
        }
        doc.append(raw);
        doc
    }

    // Append a separate Markdown segment. Fence boundaries never cross a tool call,
    // while selection indices still cover the whole turn.
    pub(super) fn append(&mut self, raw: &str) -> Range<usize> {
        let mut doc = self;
        let start = doc.blocks.len();
        let normalized = raw.replace("\r\n", "\n").replace('\r', "\n");
        let lines: Vec<_> = normalized.split('\n').collect();
        let mut i = 0;
        let mut paragraph = String::new();
        let flush = |doc: &mut Self, text: &mut String| {
            if !text.is_empty() {
                let n = doc.add(Piece::inline(text));
                doc.blocks.push(Block::Text(n));
                text.clear();
            }
        };
        while i < lines.len() {
            let s = lines[i].trim();
            i += 1;
            let level = s.bytes().take_while(|b| *b == b'#').count();
            let table = s.contains('|')
                && lines.get(i).is_some_and(|l| {
                    l.contains('|')
                        && l.contains('-')
                        && l.bytes()
                            .all(|b| matches!(b, b'|' | b'-' | b':' | b' ' | b'\t'))
                });
            let heading = (1..=6).contains(&level) && s[level..].starts_with(' ');
            let fence = s.starts_with("\x60\x60\x60") || s.starts_with("~~~");
            if !(s.is_empty()
                || fence
                || heading
                || rule(s)
                || s.starts_with('>')
                || table
                || item(s).is_some())
            {
                if !paragraph.is_empty() {
                    paragraph.push('\n');
                }
                paragraph.push_str(s);
                continue;
            }
            flush(&mut doc, &mut paragraph);
            if s.is_empty() {
                continue;
            }
            let block = if fence {
                let n = s.bytes().take_while(|b| *b == s.as_bytes()[0]).count();
                let lang = s[n..].trim().to_lowercase();
                let start = i;
                while i < lines.len() && lines[i].trim() != &s[..n] {
                    i += 1;
                }
                let text = lines[start..i].join("\n");
                i += 1;
                let id = doc.add(Piece::code(text, &lang));
                Block::Code(lang, id)
            } else if heading {
                Block::Heading(level, doc.add(Piece::inline(s[level..].trim())))
            } else if rule(s) {
                Block::Divider
            } else if s.starts_with('>') {
                let mut text = vec![];
                i -= 1;
                while let Some(t) = lines.get(i).and_then(|l| l.trim().strip_prefix('>')) {
                    text.push(t.strip_prefix(' ').unwrap_or(t));
                    i += 1;
                }
                Block::Quote(doc.add(Piece::inline(&text.join("\n"))))
            } else if table {
                let headers: Vec<_> = cells(s).map(|v| doc.add(Piece::plain(v))).collect();
                let width = headers.len();
                let mut rows = vec![headers];
                i += 1;
                while i < lines.len() && lines[i].contains('|') {
                    rows.push(
                        cells(lines[i].trim())
                            .take(width)
                            .map(|v| doc.add(Piece::inline(v)))
                            .collect(),
                    );
                    i += 1;
                }
                Block::Table(rows)
            } else {
                let (marker, first) = item(s).unwrap();
                let mut rows = vec![(marker, first.to_owned())];
                while let Some(&next) = lines.get(i) {
                    let t = next.trim();
                    if let Some((m, body)) = item(t) {
                        if m.is_some() != marker.is_some() {
                            break;
                        }
                        rows.push((m, body.to_owned()));
                    } else if (next.starts_with("  ") || next.starts_with('\t'))
                        && !t.is_empty()
                        && !t.starts_with("\x60\x60\x60")
                        && !t.starts_with("~~~")
                    {
                        let body = &mut rows.last_mut().unwrap().1;
                        body.push(' ');
                        body.push_str(t);
                    } else {
                        break;
                    }
                    i += 1;
                }
                Block::List(
                    rows.into_iter()
                        .map(|(m, text)| (m, doc.add(Piece::inline(&text))))
                        .collect(),
                )
            };
            doc.blocks.push(block);
        }
        flush(&mut doc, &mut paragraph);
        start..doc.blocks.len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn streaming_fences_and_block_boundaries() {
        let doc=Document::parse("# 标题\r\none\r\ntwo\n> line\n> two\n- foo\n  bar\n+ b\n3) next\n---\n~~~Rust\n  let a = 2;\n",false);
        assert_eq!(
            doc.blocks,
            [
                Block::Heading(1, 0),
                Block::Text(1),
                Block::Quote(2),
                Block::List(vec![(None, 3), (None, 4)]),
                Block::List(vec![(Some(3), 5)]),
                Block::Divider,
                Block::Code("rust".into(), 6)
            ]
        );
        assert_eq!(doc.pieces[3].text, "foo bar");
        assert_eq!(doc.pieces[6].text, "  let a = 2;\n");
        assert_eq!(doc.pieces[6].styles[0], (2..5, Mark::Keyword));
        assert_eq!(
            Document::parse("~~\n~~~~diff\n+a\n~~~\n-b\n~~~~", false).pieces[1].text,
            "+a\n~~~\n-b"
        );
    }
    #[test]
    fn inline_utf8_offsets_and_restricted_links() {
        let s =
            "**测试** *é* \x60app/状态.rs:2\x60 [web](https://example.com) https://example.org.";
        let p = Piece::inline(s);
        assert_eq!(&p.text[p.styles[0].0.clone()], "测试");
        assert_eq!(
            p.links[0].1,
            Link::File {
                path: "app/状态.rs".into(),
                line: Some(2),
                original: "app/状态.rs:2".into()
            }
        );
        assert_eq!(p.links.len(), 3);
        assert_eq!(&p.text[p.links[2].0.clone()], "https://example.org");
        for url in [
            "file:///C:/secrets",
            "javascript:alert",
            "../x",
            "\\share\\x",
            "C:\\x",
        ] {
            assert_eq!(link(url, true), None);
        }
        assert_eq!(Document::parse(s, true).pieces[0].text, s);
    }
    #[test]
    fn link_copy_keeps_relative_spelling_and_preview_uses_the_first_line() {
        let file = |path: &str, line, original: &str| {
            Some(Link::File {
                path: path.into(),
                line: Some(line),
                original: original.into(),
            })
        };
        assert_eq!(
            link("./a%20b.rs#L12-L16", true),
            file("a b.rs", 12, "./a b.rs#L12-L16")
        );
        assert_eq!(
            link(r"src\状态.rs:52:3", false),
            file("src/状态.rs", 52, r"src\状态.rs:52:3")
        );
        assert!(link("%2e%2e%2foutside.txt", true).is_none());
        assert!(link("app/%00file", true).is_none());
    }
    #[test]
    fn tables_are_bounded_by_the_header() {
        let d = Document::parse("| a | b |\n|:--|--:|\n| *x* | y | z |\n\nplain", false);
        assert_eq!(
            d.blocks,
            [Block::Table(vec![vec![0, 1], vec![2, 3]]), Block::Text(4)]
        );
        assert_eq!(d.pieces[2].text, "x");
    }
}
