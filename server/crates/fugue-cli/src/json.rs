//! JSON text exactly as the Swift CLI printed it, so scripts that read `fugue … --json` see the
//! same bytes.
//!
//! The Swift CLI wrote replies with Foundation's `JSONSerialization` and its error envelope with
//! `JSONEncoder`. Both sort keys with a collation, not by code point (`_` and `-` before digits,
//! digits by value, letters case-insensitively with lower case first), pretty-print with two
//! spaces and `" : "`, and print an empty object as `{`, a blank line, `}`. They differ in
//! numbers (`JSONSerialization`: `%.17g`; `JSONEncoder`: the shortest form, exponent from 1e16)
//! and in `/` (escaped as `\/` by `JSONSerialization` and by `JSONEncoder` unless told not to).

use serde_json::{Map, Value};
use std::cmp::Ordering;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Style {
    /// `JSONSerialization` (replies, `api call`, browser and open output).
    Serialization,
    /// `JSONEncoder` with `.withoutEscapingSlashes` (the `--json` error envelope).
    Encoder,
    /// `JSONEncoder` without `.withoutEscapingSlashes` (`remotes.json`).
    EncoderEscapingSlashes,
}

pub fn to_string(value: &Value, pretty: bool, style: Style) -> String {
    let mut out = String::new();
    write_value(&mut out, value, pretty, style, 0);
    out
}

/// `ControlCLIFormatter.jsonLine`: the text and a newline.
pub fn line(value: &Value, pretty: bool) -> String {
    let mut s = to_string(value, pretty, Style::Serialization);
    s.push('\n');
    s
}

fn indent(out: &mut String, level: usize) {
    for _ in 0..level {
        out.push_str("  ");
    }
}

fn write_value(out: &mut String, value: &Value, pretty: bool, style: Style, level: usize) {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        Value::Number(n) => out.push_str(&format_number(n, style)),
        Value::String(s) => write_string(out, s, style != Style::Encoder),
        Value::Array(items) => {
            out.push('[');
            if pretty {
                out.push('\n');
                if items.is_empty() {
                    out.push('\n');
                }
                for (i, item) in items.iter().enumerate() {
                    indent(out, level + 1);
                    write_value(out, item, pretty, style, level + 1);
                    if i + 1 < items.len() {
                        out.push(',');
                    }
                    out.push('\n');
                }
                indent(out, level);
            } else {
                for (i, item) in items.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    write_value(out, item, pretty, style, level + 1);
                }
            }
            out.push(']');
        }
        Value::Object(map) => {
            let keys = sorted_keys(map);
            out.push('{');
            if pretty {
                out.push('\n');
                if keys.is_empty() {
                    out.push('\n');
                }
                for (i, key) in keys.iter().enumerate() {
                    indent(out, level + 1);
                    write_string(out, key, style != Style::Encoder);
                    out.push_str(" : ");
                    write_value(out, &map[key.as_str()], pretty, style, level + 1);
                    if i + 1 < keys.len() {
                        out.push(',');
                    }
                    out.push('\n');
                }
                indent(out, level);
            } else {
                for (i, key) in keys.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    write_string(out, key, style != Style::Encoder);
                    out.push(':');
                    write_value(out, &map[key.as_str()], pretty, style, level + 1);
                }
            }
            out.push('}');
        }
    }
}

pub fn sorted_keys(map: &Map<String, Value>) -> Vec<&String> {
    let mut keys: Vec<&String> = map.keys().collect();
    keys.sort_by(|a, b| collate(a, b));
    keys
}

fn write_string(out: &mut String, s: &str, escape_slash: bool) {
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '/' if escape_slash => out.push_str("\\/"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{8}' => out.push_str("\\b"),
            '\u{c}' => out.push_str("\\f"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

fn format_number(n: &serde_json::Number, style: Style) -> String {
    if let Some(i) = n.as_i64() {
        return i.to_string();
    }
    if let Some(u) = n.as_u64() {
        return u.to_string();
    }
    let f = n.as_f64().unwrap_or(0.0);
    match style {
        Style::Serialization => format_g17(f),
        Style::Encoder | Style::EncoderEscapingSlashes => format_shortest(f),
    }
}

/// C's `%.17g`, as `JSONSerialization` writes a double.
pub fn format_g17(x: f64) -> String {
    if x == 0.0 {
        return if x.is_sign_negative() { "-0".into() } else { "0".into() };
    }
    let sci = format!("{:.16e}", x);
    let (mantissa, exp) = sci.split_once('e').unwrap_or((&sci, "0"));
    let exp: i32 = exp.parse().unwrap_or(0);
    if !(-4..17).contains(&exp) {
        let mantissa = strip_fraction_zeros(mantissa);
        format!("{mantissa}e{}{:02}", if exp < 0 { '-' } else { '+' }, exp.abs())
    } else {
        let decimals = (16 - exp).max(0) as usize;
        strip_fraction_zeros(&format!("{:.*}", decimals, x))
    }
}

/// Swift's `Double.description` as `JSONEncoder` writes it: the shortest digits that read back,
/// without a fraction for whole numbers, with an exponent from 1e16 and below 1e-4.
pub fn format_shortest(x: f64) -> String {
    if x == 0.0 {
        return if x.is_sign_negative() { "-0".into() } else { "0".into() };
    }
    let sci = format!("{:e}", x);
    let (mantissa, exp) = sci.split_once('e').unwrap_or((&sci, "0"));
    let exp: i32 = exp.parse().unwrap_or(0);
    if !(-4..16).contains(&exp) {
        format!("{mantissa}e{}{:02}", if exp < 0 { '-' } else { '+' }, exp.abs())
    } else {
        format!("{}", x)
    }
}

fn strip_fraction_zeros(s: &str) -> String {
    if !s.contains('.') {
        return s.to_string();
    }
    s.trim_end_matches('0').trim_end_matches('.').to_string()
}

/// A number as Swift's `JSONEncoder` writes a `Double` (the CLI kept request arguments as
/// doubles): whole numbers without a fraction, so a server reading an integer gets one.
pub fn encoder_number(x: f64) -> Value {
    if x.is_finite() && x.fract() == 0.0 && x.abs() < 1e16 && !(x == 0.0 && x.is_sign_negative()) {
        Value::from(x as i64)
    } else {
        serde_json::Number::from_f64(x).map(Value::Number).unwrap_or(Value::Null)
    }
}

/// Every number turned into a double, as `JSONDecoder` reads `ConfigurationValue`, then written
/// back the way `JSONEncoder` writes it.
pub fn as_configuration_value(value: &Value) -> Value {
    match value {
        Value::Number(n) => encoder_number(n.as_f64().unwrap_or(0.0)),
        Value::Array(items) => Value::Array(items.iter().map(as_configuration_value).collect()),
        Value::Object(map) => Value::Object(
            map.iter()
                .map(|(k, v)| (k.clone(), as_configuration_value(v)))
                .collect(),
        ),
        other => other.clone(),
    }
}

// MARK: - Key collation

#[derive(Debug, PartialEq, Eq, Clone)]
enum Element {
    /// A non-alphanumeric ASCII character, by its place in the collation.
    Punct(u8),
    /// A run of digits: the digits without leading zeros, and how many zeros led.
    Number(String, usize),
    /// A letter: lower case, and whether it was upper case.
    Letter(char, bool),
    /// Anything else, by code point.
    Other(char),
}

const PUNCT_ORDER: &str = " _-,;:!?.'\"()[]{}@*/\\&#%`^+<=>|~$";

fn elements(s: &str) -> Vec<Element> {
    let mut out = Vec::new();
    let chars: Vec<char> = s.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        if c.is_ascii_digit() {
            let start = i;
            while i < chars.len() && chars[i].is_ascii_digit() {
                i += 1;
            }
            let run: String = chars[start..i].iter().collect();
            let trimmed = run.trim_start_matches('0');
            let zeros = run.len() - trimmed.len();
            out.push(Element::Number(trimmed.to_string(), zeros));
            continue;
        }
        if c.is_ascii_alphabetic() {
            out.push(Element::Letter(c.to_ascii_lowercase(), c.is_ascii_uppercase()));
        } else if let Some(rank) = c.is_ascii().then(|| PUNCT_ORDER.find(c)).flatten() {
            out.push(Element::Punct(rank as u8));
        } else {
            out.push(Element::Other(c));
        }
        i += 1;
    }
    out
}

fn primary(a: &Element, b: &Element) -> Ordering {
    fn class(e: &Element) -> u8 {
        match e {
            Element::Punct(_) => 0,
            Element::Number(..) => 1,
            Element::Letter(..) => 2,
            Element::Other(_) => 3,
        }
    }
    match (a, b) {
        (Element::Punct(x), Element::Punct(y)) => x.cmp(y),
        (Element::Number(x, _), Element::Number(y, _)) => x.len().cmp(&y.len()).then_with(|| x.cmp(y)),
        (Element::Letter(x, _), Element::Letter(y, _)) => x.cmp(y),
        (Element::Other(x), Element::Other(y)) => x.cmp(y),
        _ => class(a).cmp(&class(b)),
    }
}

/// The order Foundation's sorted JSON output gives keys.
pub fn collate(a: &str, b: &str) -> Ordering {
    let (ea, eb) = (elements(a), elements(b));
    for (x, y) in ea.iter().zip(eb.iter()) {
        let o = primary(x, y);
        if o != Ordering::Equal {
            return o;
        }
    }
    let by_len = ea.len().cmp(&eb.len());
    if by_len != Ordering::Equal {
        return by_len;
    }
    for (x, y) in ea.iter().zip(eb.iter()) {
        if let (Element::Number(_, zx), Element::Number(_, zy)) = (x, y) {
            if zx != zy {
                return zx.cmp(zy);
            }
        }
    }
    for (x, y) in ea.iter().zip(eb.iter()) {
        if let (Element::Letter(_, ux), Element::Letter(_, uy)) = (x, y) {
            if ux != uy {
                return ux.cmp(uy);
            }
        }
    }
    a.cmp(b)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn keys_sort_as_foundation_sorts_them() {
        let mut keys = vec!["a10", "aB", "a9", "_z", "A", "a", "a-b", "ab", "a_b", "b", "big", "k01", "k1", "k001", "k1x"];
        keys.sort_by(|a, b| collate(a, b));
        assert_eq!(keys, vec!["_z", "a", "A", "a_b", "a-b", "a9", "a10", "ab", "aB", "b", "big", "k1", "k01", "k001", "k1x"]);
    }

    #[test]
    fn pretty_output_matches_json_serialization() {
        let v: Value = serde_json::from_str(r#"{"b":[1,2.5,0.1,3.0,true,null,"x/y\u0001\t"],"a":{},"A":[],"n":1e-7}"#).unwrap();
        assert_eq!(
            to_string(&v, true, Style::Serialization),
            "{\n  \"a\" : {\n\n  },\n  \"A\" : [\n\n  ],\n  \"b\" : [\n    1,\n    2.5,\n    0.10000000000000001,\n    3,\n    true,\n    null,\n    \"x\\/y\\u0001\\t\"\n  ],\n  \"n\" : 9.9999999999999995e-08\n}"
        );
        assert_eq!(to_string(&json!({"s": "a/b"}), false, Style::Encoder), "{\"s\":\"a/b\"}");
    }

    #[test]
    fn doubles_print_as_foundation_prints_them() {
        assert_eq!(format_g17(1e16), "10000000000000000");
        assert_eq!(format_g17(1e17), "1e+17");
        assert_eq!(format_g17(123456789.123), "123456789.123");
        assert_eq!(format_g17(1e-5), "1.0000000000000001e-05");
        assert_eq!(format_g17(0.5), "0.5");
        assert_eq!(format_g17(1e300), "1.0000000000000001e+300");
        assert_eq!(format_shortest(1e300), "1e+300");
        assert_eq!(format_shortest(1e16), "1e+16");
        assert_eq!(format_shortest(1e15), "1000000000000000");
        assert_eq!(format_shortest(1e-5), "1e-05");
        assert_eq!(format_shortest(0.0001), "0.0001");
        assert_eq!(format_shortest(123.456), "123.456");
        assert_eq!(encoder_number(5.0), json!(5));
        assert_eq!(encoder_number(1.5), json!(1.5));
    }
}
