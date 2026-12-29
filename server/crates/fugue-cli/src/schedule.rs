//! `FugueScheduleTimeZone` and `FugueScheduleWorkspaceName`: what `feishu schedule` flags accept.

use std::str::FromStr;

/// An IANA time zone that behaves the same in Foundation and POSIX `TZ`: no offset forms such as
/// `GMT+8` (whose POSIX sign is inverted), no abbreviations such as `PST`.
pub fn validated_time_zone(raw: &str) -> Option<String> {
    if raw.contains(['\n', '\r', '\u{2028}', '\u{2029}', '\u{85}', '\u{b}', '\u{c}']) {
        return None;
    }
    let trimmed = raw.trim_matches(|c: char| c == ' ' || c == '\t');
    if trimmed.is_empty() || trimmed == "Etc/Unknown" {
        return None;
    }
    if trimmed.starts_with('/') || trimmed.starts_with('.') || trimmed.contains("..") {
        return None;
    }
    if !trimmed.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '/' | '_' | '-' | '+')) {
        return None;
    }
    if ["UTC", "GMT", "Etc/UTC", "Etc/GMT"].contains(&trimmed) {
        return Some(trimmed.to_string());
    }
    // Foundation's known identifiers are the IANA names; a name only zoneinfo has also counts.
    let canonical = chrono_tz::Tz::from_str(trimmed).is_ok() && !is_offset_form(trimmed);
    if canonical {
        return Some(trimmed.to_string());
    }
    let zone = std::path::Path::new("/usr/share/zoneinfo").join(trimmed);
    if zone.is_file() && !is_offset_form(trimmed) {
        return Some(trimmed.to_string());
    }
    None
}

/// `GMT+8`, `UTC-3`: Foundation-only offset names (the `Etc/GMT±N` files are real zones).
fn is_offset_form(name: &str) -> bool {
    ["GMT+", "GMT-", "UTC+", "UTC-"].iter().any(|p| name.starts_with(p))
}

#[derive(Debug, PartialEq, Eq)]
pub enum NameError {
    ControlCharacters,
    TooLong(usize),
}

pub const MAX_LENGTH: usize = 60;
pub const MAX_SCALAR_COUNT: usize = 128;

/// A user-supplied workspace name; None when blank.
pub fn validate_workspace_name(raw: &str) -> Result<Option<String>, NameError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    if trimmed.chars().any(char::is_control) {
        return Err(NameError::ControlCharacters);
    }
    if grapheme_count(trimmed) > MAX_LENGTH || trimmed.chars().count() > MAX_SCALAR_COUNT {
        return Err(NameError::TooLong(MAX_LENGTH));
    }
    Ok(Some(trimmed.to_string()))
}

/// Characters as Swift counts them, near enough: combining marks, variation selectors and
/// zero-width joiners (with what they join) do not start a new character.
fn grapheme_count(s: &str) -> usize {
    let mut count = 0;
    let mut join_next = false;
    for c in s.chars() {
        let u = c as u32;
        let extends = matches!(u, 0x0300..=0x036F | 0x1AB0..=0x1AFF | 0x1DC0..=0x1DFF | 0x20D0..=0x20FF | 0xFE00..=0xFE0F | 0xFE20..=0xFE2F | 0x1F3FB..=0x1F3FF | 0xE0020..=0xE007F)
            || u == 0x200D;
        if join_next || (extends && count > 0) {
            join_next = u == 0x200D;
            continue;
        }
        join_next = u == 0x200D;
        count += 1;
    }
    count
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn time_zones_are_iana_names_only() {
        assert_eq!(validated_time_zone("Asia/Singapore").as_deref(), Some("Asia/Singapore"));
        assert_eq!(validated_time_zone("UTC").as_deref(), Some("UTC"));
        assert_eq!(validated_time_zone("GMT+8"), None);
        assert_eq!(validated_time_zone("PST"), None);
        assert_eq!(validated_time_zone("../etc/passwd"), None);
    }

    #[test]
    fn workspace_names_are_trimmed_and_bounded() {
        assert_eq!(validate_workspace_name("  "), Ok(None));
        assert_eq!(validate_workspace_name(" Jobs "), Ok(Some("Jobs".into())));
        assert_eq!(validate_workspace_name("a\u{7}b"), Err(NameError::ControlCharacters));
        assert_eq!(validate_workspace_name(&"x".repeat(61)), Err(NameError::TooLong(60)));
        assert_eq!(grapheme_count("e\u{301}👍🏽"), 2);
    }
}
