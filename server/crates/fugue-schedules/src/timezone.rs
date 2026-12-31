//! IANA time zones for scheduled tasks: a port of
//! `apps/macos/Sources/FugueControlProtocol/FugueScheduleTimeZone.swift`, plus the server's system zone.

use chrono_tz::Tz;
use std::str::FromStr;

/// Identifiers accepted in addition to the database's canonical names.
const EXTRA_IANA_IDENTIFIERS: [&str; 4] = ["UTC", "GMT", "Etc/UTC", "Etc/GMT"];

/// `FugueScheduleTimeZone.validatedIdentifier`: the trimmed identifier when it names an IANA zone
/// that behaves the same in Foundation and in POSIX `TZ`. Rejects offset forms such as `GMT+8`
/// (whose POSIX sign is inverted), abbreviations such as `PST`, paths and anything with a newline.
pub fn validated_identifier(raw: &str) -> Option<String> {
    if raw.contains(['\n', '\r', '\u{2028}', '\u{2029}', '\u{0085}', '\u{000B}', '\u{000C}']) {
        return None;
    }
    let trimmed = raw.trim_matches(|c: char| c == ' ' || c == '\t');
    if trimmed.is_empty() || trimmed == "Etc/Unknown" {
        return None;
    }
    if trimmed.starts_with('/') || trimmed.starts_with('.') || trimmed.contains("..") {
        return None;
    }
    if !trimmed
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '/' | '_' | '-' | '+'))
    {
        return None;
    }
    if EXTRA_IANA_IDENTIFIERS.contains(&trimmed) {
        return Some(trimmed.to_string());
    }
    // `GMT+8`, `UTC-3` and similar: Foundation offsets, not zoneinfo names.
    let upper = trimmed.to_ascii_uppercase();
    if (upper.starts_with("GMT") || upper.starts_with("UTC"))
        && trimmed.len() > 3
        && matches!(trimmed.as_bytes()[3], b'+' | b'-')
    {
        return None;
    }
    Tz::from_str(trimmed).ok().map(|_| trimmed.to_string())
}

/// The zone for a validated identifier.
pub fn time_zone(identifier: &str) -> Option<Tz> {
    validated_identifier(identifier).and_then(|id| Tz::from_str(&id).ok())
}

/// The server machine's time zone (`TimeZone.current`): its IANA name and zone, UTC when the
/// system does not name one the database knows.
pub fn system_time_zone() -> (String, Tz) {
    iana_time_zone::get_timezone()
        .ok()
        .and_then(|name| Tz::from_str(&name).ok().map(|tz| (name, tz)))
        .unwrap_or_else(|| ("UTC".to_string(), Tz::UTC))
}

/// A named zone, as the Swift code passes `TimeZone` values around (identifier and zone).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NamedTimeZone {
    pub identifier: String,
    pub tz: Tz,
}

impl NamedTimeZone {
    pub fn new(identifier: impl Into<String>, tz: Tz) -> Self {
        Self { identifier: identifier.into(), tz }
    }

    /// The zone named `identifier`, if valid.
    pub fn named(identifier: &str) -> Option<Self> {
        let id = validated_identifier(identifier)?;
        let tz = Tz::from_str(&id).ok()?;
        Some(Self { identifier: id, tz })
    }

    pub fn utc() -> Self {
        Self { identifier: "UTC".into(), tz: Tz::UTC }
    }

    /// The server's system zone.
    pub fn system() -> Self {
        let (identifier, tz) = system_time_zone();
        Self { identifier, tz }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn time_zone_identifier_validation_accepts_iana_and_rejects_invalid_or_ambiguous() {
        assert_eq!(validated_identifier("Asia/Singapore").as_deref(), Some("Asia/Singapore"));
        assert_eq!(validated_identifier("  Asia/Shanghai  ").as_deref(), Some("Asia/Shanghai"));
        assert_eq!(validated_identifier("America/Los_Angeles").as_deref(), Some("America/Los_Angeles"));
        assert_eq!(validated_identifier("UTC").as_deref(), Some("UTC"));
        assert_eq!(validated_identifier("GMT").as_deref(), Some("GMT"));
        assert_eq!(validated_identifier("Etc/UTC").as_deref(), Some("Etc/UTC"));
        assert_eq!(validated_identifier("Etc/GMT-8").as_deref(), Some("Etc/GMT-8"));
        for invalid in [
            "",
            "   ",
            "system",
            "Mars/Olympus",
            "Etc/Unknown",
            "GMT+8",
            "UTC+8",
            "PST",
            "../etc/passwd",
            "/Asia/Singapore",
            "Asia/Singapore; rm -rf /",
            "Asia/Singapore\n",
        ] {
            assert_eq!(validated_identifier(invalid), None, "expected {invalid:?} to be rejected");
        }
    }

    #[test]
    fn system_time_zone_is_a_known_zone() {
        let (name, tz) = system_time_zone();
        assert!(!name.is_empty());
        assert_eq!(Tz::from_str(&name).unwrap_or(Tz::UTC), tz);
    }
}
