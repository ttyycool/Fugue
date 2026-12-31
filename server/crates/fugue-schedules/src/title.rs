//! Topic titles of scheduled runs (`{{name}} {{date}}`...): a port of
//! `apps/macos/Sources/Terminal/FeishuScheduleTitleTemplate.swift`.
//!
//! - `name`: the task's name
//! - `date`: the scheduled date in the task's zone (`yyyy-MM-dd`; `+Nd`/`-Nd`, |N| <= 366;
//!   `|format` in date-format pattern letters)
//! - `time`: the scheduled time (`HH:mm`; `|format`)
//! - `weekday`: `周一`…`周日` / `Mon`…`Sun` in the bridge's language
//! - `week`: ISO 8601 week `YYYY-Www` (`+Nw`/`-Nw`, |N| <= 53)
//! - `run`: the 1-based run number
//! - `agent`: the agent's name

use super::timezone::NamedTimeZone;
use super::types::{LauncherAgent, ScheduleTrigger};
use chrono::{DateTime, Datelike, Duration, Timelike, Utc};
use chrono_tz::Tz;
use fugue_conversations::i18n::Language;
use std::fmt;

pub const MAX_RENDERED_LENGTH: usize = 120;
pub const MAX_DATE_OFFSET_DAYS: i64 = 366;
pub const MAX_WEEK_OFFSET_WEEKS: i64 = 53;
pub const MAX_FORMAT_LENGTH: usize = 128;

/// What a template is rendered with.
#[derive(Debug, Clone)]
pub struct TitleContext {
    pub task_name: String,
    pub scheduled_at: DateTime<Utc>,
    pub time_zone: Tz,
    pub run_number: i64,
    pub agent_name: String,
    /// `None`: the bridge's language (`fugue_conversations::i18n::language()`).
    pub language: Option<Language>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TitleValidationError {
    UnmatchedOpenBrace(String),
    UnmatchedCloseBrace(String),
    EmptyPlaceholder(String),
    UnknownVariable { placeholder: String, name: String },
    UnsupportedArgument { placeholder: String, variable: String },
    UnsupportedFormat { placeholder: String, variable: String },
    InvalidOffset { placeholder: String, argument: String },
    OffsetOutOfRange { placeholder: String, argument: String, max_abs: i64 },
    EmptyFormat { placeholder: String },
    InvalidFormat { placeholder: String, format: String },
}

impl fmt::Display for TitleValidationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let text = match self {
            Self::UnmatchedOpenBrace(s) => fugue_conversations::lf!("Title template has an unclosed placeholder: %@", s),
            Self::UnmatchedCloseBrace(s) => fugue_conversations::lf!("Title template has an unmatched closing delimiter: %@", s),
            Self::EmptyPlaceholder(p) => fugue_conversations::lf!("Title template contains an empty placeholder: %@", p),
            Self::UnknownVariable { placeholder, .. } => {
                fugue_conversations::lf!("Unknown variable in title template placeholder: %@", placeholder)
            }
            Self::UnsupportedArgument { placeholder, .. } => {
                fugue_conversations::lf!("Unsupported argument in title template placeholder: %@", placeholder)
            }
            Self::UnsupportedFormat { placeholder, .. } => {
                fugue_conversations::lf!("Unsupported format in title template placeholder: %@", placeholder)
            }
            Self::InvalidOffset { placeholder, .. } => {
                fugue_conversations::lf!("Invalid offset in title template placeholder: %@", placeholder)
            }
            Self::OffsetOutOfRange { placeholder, max_abs, .. } => fugue_conversations::lf!(
                "Offset out of range (max ±%d) in title template placeholder: %@",
                *max_abs,
                placeholder
            ),
            Self::EmptyFormat { placeholder } => fugue_conversations::lf!("Empty format in title template placeholder: %@", placeholder),
            Self::InvalidFormat { placeholder, .. } => {
                fugue_conversations::lf!("Invalid format in title template placeholder: %@", placeholder)
            }
        };
        f.write_str(&text)
    }
}

impl std::error::Error for TitleValidationError {}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Kind {
    Name,
    Date { day_offset: i64, format: String },
    Time { format: String },
    Weekday,
    Week { week_offset: i64 },
    Run,
    Agent,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Token {
    Literal(String),
    Placeholder(Kind),
}

pub fn validate(template: &str) -> Result<(), TitleValidationError> {
    parse(template).map(|_| ())
}

/// The title: placeholders filled, trimmed, the task name when that leaves nothing, cut to 120
/// characters with `…`.
pub fn render(template: &str, context: &TitleContext) -> Result<String, TitleValidationError> {
    let tokens = parse(template)?;
    let language = context.language.unwrap_or_else(fugue_conversations::i18n::language);
    let mut output = String::new();
    for token in tokens {
        match token {
            Token::Literal(text) => output.push_str(&text),
            Token::Placeholder(kind) => output.push_str(&evaluate(&kind, context, language)),
        }
    }
    let trimmed = output.trim();
    let base = if trimmed.is_empty() { context.task_name.trim() } else { trimmed };
    Ok(truncate(base))
}

fn truncate(text: &str) -> String {
    if text.chars().count() > MAX_RENDERED_LENGTH {
        let mut cut: String = text.chars().take(MAX_RENDERED_LENGTH - 1).collect();
        cut.push('…');
        cut
    } else {
        text.to_string()
    }
}

/// The task fields a title preview needs (`FeishuScheduledTask`'s name, template, trigger, agent).
#[derive(Debug, Clone, Copy)]
pub struct TitleTask<'a> {
    pub name: &'a str,
    pub title_template: Option<&'a str>,
    pub trigger: &'a ScheduleTrigger,
    pub agent: LauncherAgent,
}

/// `FeishuScheduleTitleTemplate.preview`: the topic title of the run at `next_run_at`, in the
/// task's runtime zone, from its own template or `default_template`; the task name on any error.
pub fn preview(
    task: TitleTask<'_>,
    next_run_at: DateTime<Utc>,
    default_template: &str,
    default_time_zone_id: Option<&str>,
    system: &NamedTimeZone,
    next_run_number: i64,
    language: Option<Language>,
) -> String {
    let template = match task.title_template.map(str::trim).filter(|t| !t.is_empty()) {
        Some(custom) => custom,
        None => default_template,
    };
    let context = TitleContext {
        task_name: task.name.to_string(),
        scheduled_at: next_run_at,
        time_zone: task.trigger.runtime_time_zone(default_time_zone_id, system).tz,
        run_number: next_run_number.max(1),
        agent_name: task.agent.display_name().to_string(),
        language,
    };
    render(template, &context).unwrap_or_else(|_| truncate(task.name.trim()))
}

fn parse(template: &str) -> Result<Vec<Token>, TitleValidationError> {
    let chars: Vec<char> = template.chars().collect();
    let mut tokens = Vec::new();
    let mut literal = String::new();
    let mut i = 0;
    let is_pair = |j: usize, c: char| chars.get(j) == Some(&c) && chars.get(j + 1) == Some(&c);
    while i < chars.len() {
        if is_pair(i, '{') {
            if !literal.is_empty() {
                tokens.push(Token::Literal(std::mem::take(&mut literal)));
            }
            let content_start = i + 2;
            let mut scan = content_start;
            let mut close = None;
            while scan < chars.len() {
                if is_pair(scan, '{') {
                    return Err(TitleValidationError::UnmatchedOpenBrace(chars[i..scan].iter().collect()));
                }
                if is_pair(scan, '}') {
                    close = Some(scan);
                    break;
                }
                scan += 1;
            }
            let Some(close) = close else {
                return Err(TitleValidationError::UnmatchedOpenBrace(chars[i..].iter().collect()));
            };
            let raw: String = chars[i..close + 2].iter().collect();
            let inner: String = chars[content_start..close].iter().collect();
            tokens.push(Token::Placeholder(parse_placeholder(&raw, &inner)?));
            i = close + 2;
        } else if is_pair(i, '}') {
            return Err(TitleValidationError::UnmatchedCloseBrace("}}".into()));
        } else {
            literal.push(chars[i]);
            i += 1;
        }
    }
    if !literal.is_empty() {
        tokens.push(Token::Literal(literal));
    }
    Ok(tokens)
}

fn parse_placeholder(raw: &str, inner: &str) -> Result<Kind, TitleValidationError> {
    if inner.trim().is_empty() {
        return Err(TitleValidationError::EmptyPlaceholder(raw.into()));
    }
    // The format after `|` may contain `:` (`HH:mm`), so split on `|` first.
    let (left, format) = match inner.find('|') {
        Some(idx) => {
            let raw_format = &inner[idx + 1..];
            if raw_format.trim().is_empty() {
                return Err(TitleValidationError::EmptyFormat { placeholder: raw.into() });
            }
            if raw_format.len() > MAX_FORMAT_LENGTH || raw_format.chars().any(|c| (c as u32) < 0x20 || c as u32 == 0x7F) {
                return Err(TitleValidationError::InvalidFormat { placeholder: raw.into(), format: raw_format.into() });
            }
            (&inner[..idx], Some(raw_format.to_string()))
        }
        None => (inner, None),
    };
    let (var, arg) = match left.find(':') {
        Some(idx) => (left[..idx].trim(), Some(left[idx + 1..].trim().to_string())),
        None => (left.trim(), None),
    };
    if var.is_empty() {
        return Err(TitleValidationError::EmptyPlaceholder(raw.into()));
    }
    let name = var.to_lowercase();
    let no_arg = |arg: &Option<String>| -> Result<(), TitleValidationError> {
        if arg.is_some() {
            Err(TitleValidationError::UnsupportedArgument { placeholder: raw.into(), variable: name.clone() })
        } else {
            Ok(())
        }
    };
    let no_format = |format: &Option<String>| -> Result<(), TitleValidationError> {
        if format.is_some() {
            Err(TitleValidationError::UnsupportedFormat { placeholder: raw.into(), variable: name.clone() })
        } else {
            Ok(())
        }
    };
    match name.as_str() {
        "name" => {
            no_arg(&arg)?;
            no_format(&format)?;
            Ok(Kind::Name)
        }
        "date" => {
            let day_offset = match &arg {
                Some(a) => parse_offset(a, 'd', MAX_DATE_OFFSET_DAYS, raw)?,
                None => 0,
            };
            Ok(Kind::Date { day_offset, format: format.unwrap_or_else(|| "yyyy-MM-dd".into()) })
        }
        "time" => {
            no_arg(&arg)?;
            Ok(Kind::Time { format: format.unwrap_or_else(|| "HH:mm".into()) })
        }
        "weekday" => {
            no_arg(&arg)?;
            no_format(&format)?;
            Ok(Kind::Weekday)
        }
        "week" => {
            no_format(&format)?;
            let week_offset = match &arg {
                Some(a) => parse_offset(a, 'w', MAX_WEEK_OFFSET_WEEKS, raw)?,
                None => 0,
            };
            Ok(Kind::Week { week_offset })
        }
        "run" => {
            no_arg(&arg)?;
            no_format(&format)?;
            Ok(Kind::Run)
        }
        "agent" => {
            no_arg(&arg)?;
            no_format(&format)?;
            Ok(Kind::Agent)
        }
        _ => Err(TitleValidationError::UnknownVariable { placeholder: raw.into(), name: var.into() }),
    }
}

fn parse_offset(raw_arg: &str, unit: char, max_abs: i64, placeholder: &str) -> Result<i64, TitleValidationError> {
    let invalid = || TitleValidationError::InvalidOffset { placeholder: placeholder.into(), argument: raw_arg.into() };
    let chars: Vec<char> = raw_arg.chars().collect();
    if chars.len() < 3 {
        return Err(invalid());
    }
    let sign = chars[0];
    let suffix = chars[chars.len() - 1];
    if !(sign == '+' || sign == '-') || suffix.to_ascii_lowercase() != unit {
        return Err(invalid());
    }
    let digits: String = chars[1..chars.len() - 1].iter().collect();
    if digits.is_empty() || !digits.chars().all(|c| c.is_ascii_digit()) {
        return Err(invalid());
    }
    let magnitude: i64 = digits.parse().map_err(|_| invalid())?;
    if magnitude > max_abs {
        return Err(TitleValidationError::OffsetOutOfRange {
            placeholder: placeholder.into(),
            argument: raw_arg.into(),
            max_abs,
        });
    }
    Ok(if sign == '-' { -magnitude } else { magnitude })
}

fn evaluate(kind: &Kind, context: &TitleContext, language: Language) -> String {
    let local = context.scheduled_at.with_timezone(&context.time_zone);
    match kind {
        Kind::Name => context.task_name.clone(),
        Kind::Date { day_offset, format } => {
            // Calendar days in the zone: the same wall time `day_offset` days away.
            let target = if *day_offset != 0 {
                let date = local.date_naive() + Duration::days(*day_offset);
                date.and_time(local.time())
                    .and_local_timezone(context.time_zone)
                    .earliest()
                    .unwrap_or(local)
            } else {
                local
            };
            format_date(&target, format, language)
        }
        Kind::Time { format } => format_date(&local, format, language),
        Kind::Weekday => localized_weekday(local.weekday().num_days_from_sunday() as usize, language),
        Kind::Week { week_offset } => {
            let target = local.date_naive() + Duration::weeks(*week_offset);
            let iso = target.iso_week();
            format!("{:04}-W{:02}", iso.year(), iso.week())
        }
        Kind::Run => context.run_number.max(1).to_string(),
        Kind::Agent => context.agent_name.clone(),
    }
}

const WEEKDAYS_EN: [&str; 7] = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const WEEKDAYS_ZH: [&str; 7] = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"];
const WEEKDAYS_EN_FULL: [&str; 7] = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
const WEEKDAYS_ZH_FULL: [&str; 7] = ["星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"];
const MONTHS_EN: [&str; 12] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const MONTHS_EN_FULL: [&str; 12] = [
    "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November",
    "December",
];

/// `周一` / `Mon` (`0` = Sunday). Chinese follows the app's own translation of the English name.
fn localized_weekday(index: usize, language: Language) -> String {
    let idx = index.min(6);
    match language {
        Language::English => WEEKDAYS_EN[idx].to_string(),
        Language::SimplifiedChinese => {
            let translated = fugue_conversations::i18n::l_in(Language::SimplifiedChinese, WEEKDAYS_EN[idx]);
            if translated == WEEKDAYS_EN[idx] {
                WEEKDAYS_ZH[idx].to_string()
            } else {
                translated
            }
        }
    }
}

/// The date-format patterns `DateFormatter` takes, for the letters a title uses: `y`, `Y`, `M`,
/// `L`, `d`, `D`, `E`, `e`, `c`, `a`, `H`, `h`, `k`, `K`, `m`, `s`, `S`, `w`, `Z`-less; text in
/// `'quotes'` is literal (`''` is a quote). Other letters are written as they are.
pub fn format_date<T: Datelike + Timelike>(date: &T, pattern: &str, language: Language) -> String {
    let chars: Vec<char> = pattern.chars().collect();
    let mut out = String::new();
    let mut i = 0;
    let zh = language == Language::SimplifiedChinese;
    while i < chars.len() {
        let c = chars[i];
        if c == '\'' {
            if chars.get(i + 1) == Some(&'\'') {
                out.push('\'');
                i += 2;
                continue;
            }
            i += 1;
            while i < chars.len() {
                if chars[i] == '\'' {
                    if chars.get(i + 1) == Some(&'\'') {
                        out.push('\'');
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                out.push(chars[i]);
                i += 1;
            }
            continue;
        }
        if !c.is_ascii_alphabetic() {
            out.push(c);
            i += 1;
            continue;
        }
        let mut n = 1;
        while chars.get(i + n) == Some(&c) {
            n += 1;
        }
        i += n;
        let pad = |v: i64, width: usize| format!("{:0width$}", v, width = width);
        let month = date.month() as usize;
        let weekday = date.weekday().num_days_from_sunday() as usize;
        let hour = date.hour() as i64;
        match c {
            'y' => {
                let y = date.year() as i64;
                out.push_str(&if n == 2 { pad(y.rem_euclid(100), 2) } else { pad(y, n) });
            }
            'Y' => {
                let y = date.iso_week().year() as i64;
                out.push_str(&if n == 2 { pad(y.rem_euclid(100), 2) } else { pad(y, n) });
            }
            'M' | 'L' => out.push_str(&match n {
                1 | 2 => pad(month as i64, n),
                3 => {
                    if zh {
                        format!("{month}月")
                    } else {
                        MONTHS_EN[month - 1].to_string()
                    }
                }
                _ => {
                    if zh {
                        format!("{month}月")
                    } else {
                        MONTHS_EN_FULL[month - 1].to_string()
                    }
                }
            }),
            'd' => out.push_str(&pad(date.day() as i64, n.min(2))),
            'D' => out.push_str(&pad(date.ordinal() as i64, n.min(3))),
            'E' | 'e' | 'c' => out.push_str(&if (c == 'e' || c == 'c') && n <= 2 {
                pad(weekday as i64 + 1, n)
            } else if n >= 4 {
                if zh { WEEKDAYS_ZH_FULL[weekday] } else { WEEKDAYS_EN_FULL[weekday] }.to_string()
            } else {
                localized_weekday(weekday, language)
            }),
            'a' => out.push_str(if hour < 12 {
                if zh { "上午" } else { "AM" }
            } else if zh {
                "下午"
            } else {
                "PM"
            }),
            'H' => out.push_str(&pad(hour, n.min(2))),
            'k' => out.push_str(&pad(if hour == 0 { 24 } else { hour }, n.min(2))),
            'h' => out.push_str(&pad(if hour % 12 == 0 { 12 } else { hour % 12 }, n.min(2))),
            'K' => out.push_str(&pad(hour % 12, n.min(2))),
            'm' => out.push_str(&pad(date.minute() as i64, n.min(2))),
            's' => out.push_str(&pad(date.second() as i64, n.min(2))),
            'S' => {
                let nanos = date.nanosecond() as i64;
                let digits = format!("{:09}", nanos);
                out.push_str(&digits[..n.min(9)]);
            }
            'w' => out.push_str(&pad(date.iso_week().week() as i64, n.min(2))),
            other => {
                for _ in 0..n {
                    out.push(other);
                }
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;

    fn tz(name: &str) -> Tz {
        name.parse().unwrap()
    }

    fn make_date(y: i32, m: u32, d: u32, h: u32, min: u32, s: u32, zone: &str) -> DateTime<Utc> {
        tz(zone).with_ymd_and_hms(y, m, d, h, min, s).single().unwrap().with_timezone(&Utc)
    }

    fn ctx(name: &str, at: DateTime<Utc>, zone: &str, run: i64, agent: &str, language: Language) -> TitleContext {
        TitleContext {
            task_name: name.into(),
            scheduled_at: at,
            time_zone: tz(zone),
            run_number: run,
            agent_name: agent.into(),
            language: Some(language),
        }
    }

    #[test]
    fn render_all_variables_case_insensitive_and_custom_formats() {
        let instant = make_date(2026, 12, 1, 9, 5, 30, "Asia/Shanghai");
        let en = ctx("AI Daily", instant, "Asia/Shanghai", 7, LauncherAgent::Claude.display_name(), Language::English);
        assert_eq!(
            render("⏰ {{name}} {{date}} {{time}} {{weekday}} {{week}} #{{run}} ({{agent}})", &en).unwrap(),
            "⏰ AI Daily 2026-12-01 09:05 Tue 2026-W49 #7 (Claude Code)"
        );
        assert_eq!(
            render("{{NAME}} {{DATE:-1d|M月d日}} {{TIME|HH:mm:ss}} {{AGENT}}", &en).unwrap(),
            "AI Daily 11月30日 09:05:30 Claude Code"
        );
        assert_eq!(
            render("{{date:+0d}} / {{date:+1d}} / {{date:+366d}} / {{date:-366d}}", &en).unwrap(),
            "2026-12-01 / 2026-12-02 / 2027-12-02 / 2025-11-30"
        );
    }

    #[test]
    fn weekday_follows_app_language_in_chinese_and_english() {
        let zh = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"];
        let en = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"];
        for offset in 0..7 {
            let date = make_date(2026, 11, 30, 9, 0, 0, "Asia/Shanghai") + Duration::days(offset);
            let c = ctx("T", date, "Asia/Shanghai", 1, "Codex", Language::SimplifiedChinese);
            assert_eq!(render("{{weekday}}", &c).unwrap(), zh[offset as usize]);
            let c = ctx("T", date, "Asia/Shanghai", 1, "Codex", Language::English);
            assert_eq!(render("{{weekday}}", &c).unwrap(), en[offset as usize]);
        }
    }

    #[test]
    fn iso_week_cross_year_boundaries_and_offsets() {
        let week = |tpl: &str, y, m, d| {
            render(tpl, &ctx("Weekly", make_date(y, m, d, 10, 0, 0, "Asia/Shanghai"), "Asia/Shanghai", 1, "Claude Code", Language::English))
                .unwrap()
        };
        assert_eq!(week("{{week}}", 2026, 12, 31), "2026-W53");
        assert_eq!(week("{{week}}", 2027, 1, 1), "2026-W53");
        assert_eq!(week("{{week}}", 2027, 1, 3), "2026-W53");
        assert_eq!(week("{{week}}", 2027, 1, 4), "2027-W01");
        assert_eq!(week("{{week:-1w}}", 2027, 1, 4), "2026-W53");
        assert_eq!(week("{{week:+1w}}", 2026, 12, 31), "2027-W01");
    }

    #[test]
    fn validation_rejects_invalid_templates_and_names_offending_placeholder() {
        let cases = [
            ("Hello {{unknown}}", "{{unknown}}"),
            ("Unclosed {{date", "{{date"),
            ("Extra close date}}", "}}"),
            ("Nested {{a {{b}}}}", "{{a "),
            ("Empty {{}}", "{{}}"),
            ("Blank {{   }}", "{{   }}"),
            ("Bad date offset {{date:1d}}", "{{date:1d}}"),
            ("Bad date unit {{date:+1w}}", "{{date:+1w}}"),
            ("Date offset > 366 {{date:+367d}}", "{{date:+367d}}"),
            ("Date offset < -366 {{date:-400d}}", "{{date:-400d}}"),
            ("Empty format {{date|}}", "{{date|}}"),
            ("Unsupported arg on name {{name:+1d}}", "{{name:+1d}}"),
            ("Unsupported format on name {{name|upper}}", "{{name|upper}}"),
            ("Unsupported arg on time {{time:+1h}}", "{{time:+1h}}"),
            ("Unsupported arg on weekday {{weekday:+1d}}", "{{weekday:+1d}}"),
            ("Unsupported format on week {{week|YYYY}}", "{{week|YYYY}}"),
            ("Bad week unit {{week:-1d}}", "{{week:-1d}}"),
            ("Week offset out of range {{week:+54w}}", "{{week:+54w}}"),
            ("Unsupported format on run {{run|02d}}", "{{run|02d}}"),
            ("Unsupported arg on agent {{agent:short}}", "{{agent:short}}"),
        ];
        for (template, fragment) in cases {
            let err = validate(template).expect_err(template);
            assert!(err.to_string().contains(fragment), "{err} should reference {fragment} for {template}");
        }
        assert!(validate("{literal} {{name}} [ok]").is_ok());
    }

    #[test]
    fn truncation_empty_fallback_and_cron_time_zone_preview() {
        let instant = make_date(2026, 12, 1, 23, 30, 0, "UTC");
        let long_name = "A".repeat(130);
        let long = render("   {{name}}   ", &ctx(&long_name, instant, "UTC", 1, "Claude Code", Language::English)).unwrap();
        assert_eq!(long.chars().count(), 120);
        assert_eq!(long, format!("{}…", "A".repeat(119)));
        let exact = "B".repeat(120);
        assert_eq!(render("{{name}}", &ctx(&exact, instant, "UTC", 1, "Claude Code", Language::English)).unwrap(), exact);
        assert_eq!(
            render("   \n\t  ", &ctx("Fallback Task", instant, "UTC", 1, "Claude Code", Language::English)).unwrap(),
            "Fallback Task"
        );

        let system = NamedTimeZone::named("America/Los_Angeles").unwrap();
        let tokyo_trigger = ScheduleTrigger::Cron { expression: "30 8 * * *".into(), time_zone_id: Some("Asia/Tokyo".into()) };
        let tokyo = TitleTask {
            name: "Tokyo Report",
            title_template: Some("{{name}} {{date}} {{time}} #{{run}}"),
            trigger: &tokyo_trigger,
            agent: LauncherAgent::Claude,
        };
        assert_eq!(
            preview(tokyo, instant, "⏰ {{name}} {{date}}", None, &system, 3, Some(Language::English)),
            "Tokyo Report 2026-12-02 08:30 #3"
        );
        let utc_trigger = ScheduleTrigger::Cron { expression: "30 23 * * *".into(), time_zone_id: Some("UTC".into()) };
        let default_task =
            TitleTask { name: "Global Default Task", title_template: None, trigger: &utc_trigger, agent: LauncherAgent::Codex };
        assert_eq!(
            preview(default_task, instant, "⏰ {{name}} {{date}}", None, &system, 1, Some(Language::English)),
            "⏰ Global Default Task 2026-12-01"
        );
        // An invalid template falls back to the name.
        let broken = TitleTask { name: " Broken ", title_template: Some("{{nope}}"), trigger: &utc_trigger, agent: LauncherAgent::Codex };
        assert_eq!(preview(broken, instant, "", None, &system, 1, Some(Language::English)), "Broken");
    }

    #[test]
    fn title_template_preview_uses_task_runtime_time_zone_when_system_is_los_angeles() {
        // From FeishuScheduleTimeZoneTests: an interval task with a default zone renders in it.
        let system = NamedTimeZone::named("America/Los_Angeles").unwrap();
        let at = make_date(2026, 12, 10, 1, 0, 0, "UTC");
        let every = ScheduleTrigger::Interval { minutes: 60 };
        let task = TitleTask { name: "SG", title_template: Some("{{date}} {{time}}"), trigger: &every, agent: LauncherAgent::Claude };
        assert_eq!(preview(task, at, "", Some("Asia/Singapore"), &system, 1, Some(Language::English)), "2026-12-10 09:00");
        assert_eq!(preview(task, at, "", None, &system, 1, Some(Language::English)), "2026-12-09 17:00");
    }

    #[test]
    fn date_patterns() {
        let d = tz("UTC").with_ymd_and_hms(2026, 3, 5, 14, 7, 9).unwrap();
        assert_eq!(format_date(&d, "yyyy/MM/dd HH:mm:ss", Language::English), "2026/03/05 14:07:09");
        assert_eq!(format_date(&d, "yy-M-d h:mm a", Language::English), "26-3-5 2:07 PM");
        assert_eq!(format_date(&d, "MMM d, EEE", Language::English), "Mar 5, Thu");
        assert_eq!(format_date(&d, "MMMM EEEE", Language::English), "March Thursday");
        assert_eq!(format_date(&d, "M月d日 EEE a", Language::SimplifiedChinese), "3月5日 周四 下午");
        assert_eq!(format_date(&d, "'week' w, 'o''clock'", Language::English), "week 10, o'clock");
    }
}
