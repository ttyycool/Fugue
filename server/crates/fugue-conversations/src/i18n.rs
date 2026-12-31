//! The server's user-facing text, as the Mac app words it. The app keys its strings by
//! their English source (`L("…")`) and translates them with
//! `shared/resources/Localization/zh-Hans.lproj/Localizable.strings`; the server reads the same file
//! (embedded at build time), so a card or message the server sends reads as the app's did.
//!
//! The language is the one the app pushes with the Feishu settings (`language`): `zh-Hans`
//! (the default, as the server's own messages always were) or `en`.

use parking_lot::RwLock;
use std::collections::HashMap;
use std::sync::OnceLock;

const ZH_STRINGS: &str = include_str!("../../../../shared/resources/Localization/zh-Hans.lproj/Localizable.strings");

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Language {
    SimplifiedChinese,
    English,
}

impl Language {
    /// `zh`, `zh-Hans`, `zh_CN`... are Chinese; `en*` English; anything else the default.
    pub fn parse(raw: &str) -> Option<Self> {
        let lower = raw.trim().to_ascii_lowercase();
        if lower.starts_with("zh") {
            Some(Self::SimplifiedChinese)
        } else if lower.starts_with("en") {
            Some(Self::English)
        } else {
            None
        }
    }

    pub fn code(self) -> &'static str {
        match self {
            Self::SimplifiedChinese => "zh-Hans",
            Self::English => "en",
        }
    }
}

static LANGUAGE: RwLock<Language> = RwLock::new(Language::SimplifiedChinese);

#[cfg(any(test, feature = "test-support"))]
thread_local! {
    static THREAD_LANGUAGE: std::cell::Cell<Option<Language>> = const { std::cell::Cell::new(None) };
}

pub fn set_language(language: Language) {
    *LANGUAGE.write() = language;
}

/// Unit tests run in parallel threads: a test's language is its own thread's, so one test
/// asking for English does not change another's Chinese texts.
#[cfg(any(test, feature = "test-support"))]
pub fn set_thread_language(language: Language) {
    THREAD_LANGUAGE.with(|l| l.set(Some(language)));
}

pub fn language() -> Language {
    #[cfg(any(test, feature = "test-support"))]
    if let Some(language) = THREAD_LANGUAGE.with(|l| l.get()) {
        return language;
    }
    *LANGUAGE.read()
}

fn zh_table() -> &'static HashMap<String, String> {
    static TABLE: OnceLock<HashMap<String, String>> = OnceLock::new();
    TABLE.get_or_init(|| parse_strings_file(ZH_STRINGS))
}

/// `"key" = "value";` lines of a `.strings` file (comments and blank lines skipped).
pub fn parse_strings_file(text: &str) -> HashMap<String, String> {
    let mut map = HashMap::new();
    for line in text.lines() {
        let line = line.trim();
        if !line.starts_with('"') {
            continue;
        }
        let Some((key, rest)) = read_quoted(line) else { continue };
        let rest = rest.trim_start();
        let Some(rest) = rest.strip_prefix('=') else { continue };
        let Some((value, _)) = read_quoted(rest.trim_start()) else { continue };
        map.insert(key, value);
    }
    map
}

/// A quoted string at the start of `s` (escapes `\"`, `\\`, `\n`, `\t` decoded) and what follows.
fn read_quoted(s: &str) -> Option<(String, &str)> {
    let mut chars = s.char_indices();
    if chars.next()?.1 != '"' {
        return None;
    }
    let mut out = String::new();
    while let Some((i, c)) = chars.next() {
        match c {
            '"' => return Some((out, &s[i + 1..])),
            '\\' => {
                let (_, e) = chars.next()?;
                match e {
                    'n' => out.push('\n'),
                    't' => out.push('\t'),
                    '"' => out.push('"'),
                    '\\' => out.push('\\'),
                    other => {
                        out.push('\\');
                        out.push(other);
                    }
                }
            }
            other => out.push(other),
        }
    }
    None
}

/// `english` in the current language (itself when it has no translation).
pub fn l(english: &str) -> String {
    l_in(language(), english)
}

pub fn l_in(language: Language, english: &str) -> String {
    match language {
        Language::English => english.to_string(),
        Language::SimplifiedChinese => zh_table().get(english).cloned().unwrap_or_else(|| english.to_string()),
    }
}

/// One argument of a formatted string (`%@`, `%d`/`%ld`/`%lld`, `%.Nf`).
#[derive(Debug, Clone)]
pub enum Arg {
    Str(String),
    Int(i64),
    Float(f64),
}

impl From<&str> for Arg {
    fn from(v: &str) -> Self {
        Self::Str(v.to_string())
    }
}
impl From<String> for Arg {
    fn from(v: String) -> Self {
        Self::Str(v)
    }
}
impl From<&String> for Arg {
    fn from(v: &String) -> Self {
        Self::Str(v.clone())
    }
}
impl From<i64> for Arg {
    fn from(v: i64) -> Self {
        Self::Int(v)
    }
}
impl From<i32> for Arg {
    fn from(v: i32) -> Self {
        Self::Int(v as i64)
    }
}
impl From<usize> for Arg {
    fn from(v: usize) -> Self {
        Self::Int(v as i64)
    }
}
impl From<u64> for Arg {
    fn from(v: u64) -> Self {
        Self::Int(v as i64)
    }
}
impl From<f64> for Arg {
    fn from(v: f64) -> Self {
        Self::Float(v)
    }
}

impl Arg {
    fn as_text(&self) -> String {
        match self {
            Self::Str(s) => s.clone(),
            Self::Int(i) => i.to_string(),
            Self::Float(f) => f.to_string(),
        }
    }
}

/// `L(format:)`: `english` translated, then its `%@`, `%d`, `%ld`, `%lld`, `%.Nf`, `%N$@` and
/// `%%` filled from `args` as `String(format:)` does.
pub fn lf(english: &str, args: &[Arg]) -> String {
    format_with(&l(english), args)
}

pub fn lf_in(language: Language, english: &str, args: &[Arg]) -> String {
    format_with(&l_in(language, english), args)
}

/// `String(format:)` for the specifiers the app's strings use.
pub fn format_with(template: &str, args: &[Arg]) -> String {
    let mut out = String::new();
    let chars: Vec<char> = template.chars().collect();
    let mut i = 0;
    let mut next_arg = 0usize;
    while i < chars.len() {
        let c = chars[i];
        if c != '%' {
            out.push(c);
            i += 1;
            continue;
        }
        if chars.get(i + 1) == Some(&'%') {
            out.push('%');
            i += 2;
            continue;
        }
        // %[N$][.P](@|d|i|u|ld|lld|lu|f)
        let start = i;
        let mut j = i + 1;
        let mut position: Option<usize> = None;
        let digits_start = j;
        while j < chars.len() && chars[j].is_ascii_digit() {
            j += 1;
        }
        if j > digits_start && chars.get(j) == Some(&'$') {
            position = chars[digits_start..j].iter().collect::<String>().parse::<usize>().ok();
            j += 1;
        } else {
            j = digits_start;
        }
        let mut precision: Option<usize> = None;
        if chars.get(j) == Some(&'.') {
            let p_start = j + 1;
            let mut k = p_start;
            while k < chars.len() && chars[k].is_ascii_digit() {
                k += 1;
            }
            precision = chars[p_start..k].iter().collect::<String>().parse::<usize>().ok();
            j = k;
        }
        while chars.get(j) == Some(&'l') || chars.get(j) == Some(&'q') {
            j += 1;
        }
        let Some(&conv) = chars.get(j) else {
            out.extend(&chars[start..]);
            break;
        };
        if !matches!(conv, '@' | 'd' | 'i' | 'u' | 'f') {
            out.extend(&chars[start..=j]);
            i = j + 1;
            continue;
        }
        let index = match position {
            Some(p) if p > 0 => p - 1,
            _ => {
                let n = next_arg;
                next_arg += 1;
                n
            }
        };
        let arg = args.get(index);
        let text = match (conv, arg) {
            (_, None) => String::new(),
            ('f', Some(a)) => {
                let v = match a {
                    Arg::Float(f) => *f,
                    Arg::Int(i) => *i as f64,
                    Arg::Str(s) => s.parse::<f64>().unwrap_or(0.0),
                };
                format!("{:.*}", precision.unwrap_or(6), v)
            }
            ('d' | 'i' | 'u', Some(a)) => match a {
                Arg::Float(f) => (*f as i64).to_string(),
                other => other.as_text(),
            },
            (_, Some(a)) => a.as_text(),
        };
        out.push_str(&text);
        i = j + 1;
    }
    out
}

/// `lf!("Started %@ in %@", agent, workspace)`.
#[macro_export]
macro_rules! lf {
    ($english:expr $(, $arg:expr)* $(,)?) => {
        $crate::i18n::lf($english, &[$($crate::i18n::Arg::from($arg)),*])
    };
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_apps_translations() {
        assert_eq!(l_in(Language::SimplifiedChinese, "%@: Workday (%@)"), "%@：工作日（%@）");
        assert_eq!(l_in(Language::English, "%@: Workday (%@)"), "%@: Workday (%@)");
        assert_eq!(l_in(Language::SimplifiedChinese, "no such string here"), "no such string here");
    }

    #[test]
    fn formats_like_string_format() {
        let args = [Arg::from("中国"), Arg::from("2026-01-02")];
        assert_eq!(format_with("%@：工作日（%@）", &args), "中国：工作日（2026-01-02）");
        assert_eq!(format_with("%2$@ before %1$@", &args), "2026-01-02 before 中国");
        assert_eq!(format_with("%d results, %lld runs, 100%%", &[Arg::from(3), Arg::from(7i64)]), "3 results, 7 runs, 100%");
        assert_eq!(format_with("%.0f°", &[Arg::from(21.6)]), "22°");
        assert_eq!(format_with("%.1f h", &[Arg::from(1.25)]), "1.2 h");
    }

    #[test]
    fn parses_escapes() {
        let map = parse_strings_file("/* c */\n\"a \\\"b\\\"\\n\" = \"x\\\\y\";\n");
        assert_eq!(map.get("a \"b\"\n").map(String::as_str), Some("x\\y"));
    }

    #[test]
    fn languages_parse() {
        assert_eq!(Language::parse("zh-Hans"), Some(Language::SimplifiedChinese));
        assert_eq!(Language::parse("en-US"), Some(Language::English));
        assert_eq!(Language::parse("fr"), None);
    }
}
