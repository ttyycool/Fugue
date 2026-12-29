//! `LocalControlFailure` and the loose JSON reads the Swift CLI made of replies
//! (`value["x"] as? Int` and friends), so a reply prints the same way in both.

use serde_json::{Map, Value};
use std::fmt;

/// A CLI failure: the message printed after `fugue: `, and any extra fields an error reply
/// carried (`--json` prints them in the error envelope).
#[derive(Debug, Clone, PartialEq)]
pub struct Failure {
    pub message: String,
    pub details: Option<Map<String, Value>>,
}

impl Failure {
    pub fn new(message: impl Into<String>) -> Self {
        Self { message: message.into(), details: None }
    }

    pub fn with_details(message: impl Into<String>, details: Option<Map<String, Value>>) -> Self {
        Self { message: message.into(), details }
    }
}

impl fmt::Display for Failure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for Failure {}

impl From<std::io::Error> for Failure {
    fn from(err: std::io::Error) -> Self {
        Failure::new(err.to_string())
    }
}

pub type Result<T> = std::result::Result<T, Failure>;

/// `value as? Int` on a value `JSONSerialization` produced.
pub fn as_int(value: &Value) -> Option<i64> {
    match value {
        Value::Number(n) => n
            .as_i64()
            .or_else(|| n.as_f64().filter(|f| f.fract() == 0.0 && f.abs() < 9.2e18).map(|f| f as i64)),
        Value::Bool(b) => Some(*b as i64),
        _ => None,
    }
}

/// `value as? Bool`.
pub fn as_bool(value: &Value) -> Option<bool> {
    match value {
        Value::Bool(b) => Some(*b),
        Value::Number(n) => match n.as_f64() {
            Some(x) if x == 0.0 => Some(false),
            Some(x) if x == 1.0 => Some(true),
            _ => None,
        },
        _ => None,
    }
}

/// `value as? String`.
pub fn as_str(value: &Value) -> Option<&str> {
    value.as_str()
}

/// `value[key] as? String`, where `value` may be anything.
pub fn str_at<'a>(value: &'a Value, key: &str) -> Option<&'a str> {
    value.get(key).and_then(Value::as_str)
}

/// `"\(value)"` for a value `JSONSerialization` produced.
pub fn describe(value: &Value) -> String {
    match value {
        Value::String(s) => s.clone(),
        Value::Bool(b) => if *b { "1" } else { "0" }.to_string(),
        Value::Number(n) => {
            if let Some(i) = n.as_i64() {
                i.to_string()
            } else if let Some(u) = n.as_u64() {
                u.to_string()
            } else {
                crate::json::format_shortest(n.as_f64().unwrap_or(0.0))
            }
        }
        Value::Null => "<null>".to_string(),
        other => crate::json::to_string(other, false, crate::json::Style::Serialization),
    }
}
