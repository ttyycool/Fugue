//! The page's diagnostics (`webDiag`). Deck mode on a phone keeps a short record of each return
//! from a conversation to the list (timings and labels only: palette.js, `dgBegin`). It sends one that
//! looks like a lock as it happens, and every one it kept when the user asks (Settings ▸ Send
//! Diagnostics). Each report becomes one line of `web-diag.jsonl` in the server's state folder,
//! `{"received": <RFC 3339>, "report": {…}}`. Past 1 MB the file starts again and the previous one
//! is kept as `web-diag.jsonl.1`.
//!
//! Nav action (any page with a session, as the other actions): `webDiag {reports: [{…}]}` answers
//! `{ok: true, kept: n}`. At most 40 reports a request; a report that is not an object or is over
//! 8 KB of JSON is dropped. A server without a state folder answers 503 `unavailable`.

use super::{NavOutcome, WebTerminalState};
use axum::http::StatusCode;
use chrono::{SecondsFormat, Utc};
use parking_lot::Mutex;
use serde_json::{json, Value};
use std::io::Write;
use std::path::Path;

pub(super) const FILE: &str = "web-diag.jsonl";
const FILE_MAX: u64 = 1024 * 1024;
const REPORTS_MAX: usize = 40;
const REPORT_MAX: usize = 8 * 1024;
/// The largest `webDiag` request body: its reports and the request around them.
const BODY_MAX: usize = REPORTS_MAX * REPORT_MAX + 4096;

/// One writer at a time (two pages can send at once).
static WRITING: Mutex<()> = Mutex::new(());

/// The largest nav request body allowed for a `webDiag` request (0 for any other action). The
/// action is found without parsing the body, as `deck_ui::body_max` does.
pub(super) fn body_max(body: &[u8]) -> usize {
    let head = String::from_utf8_lossy(&body[..body.len().min(256)]);
    if head.contains("\"action\":\"webDiag\"") { BODY_MAX } else { 0 }
}

pub(super) fn perform(state: &WebTerminalState, request: &Value) -> Option<NavOutcome> {
    if request.get("action").and_then(Value::as_str) != Some("webDiag") {
        return None;
    }
    Some(match &state.state_dir {
        Some(dir) => record(dir, request),
        None => NavOutcome::failure("unavailable", StatusCode::SERVICE_UNAVAILABLE),
    })
}

fn record(dir: &Path, request: &Value) -> NavOutcome {
    let Some(reports) = request.get("reports").and_then(Value::as_array) else {
        return NavOutcome::failure("request", StatusCode::BAD_REQUEST);
    };
    let received = Utc::now().to_rfc3339_opts(SecondsFormat::Millis, true);
    let mut lines = String::new();
    let mut kept = 0;
    for report in reports.iter().take(REPORTS_MAX).filter(|r| r.is_object()) {
        let line = json!({ "received": received, "report": report }).to_string();
        if line.len() <= REPORT_MAX + 64 {
            lines.push_str(&line);
            lines.push('\n');
            kept += 1;
        }
    }
    if kept > 0 {
        if let Err(error) = append(dir, &lines) {
            tracing::warn!(%error, "web diagnostics: could not write {FILE}");
            return NavOutcome::failure("write", StatusCode::INTERNAL_SERVER_ERROR);
        }
    }
    NavOutcome::with(json!({ "kept": kept }))
}

fn append(dir: &Path, lines: &str) -> std::io::Result<()> {
    let _one = WRITING.lock();
    std::fs::create_dir_all(dir)?;
    let path = dir.join(FILE);
    let size = std::fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
    if size > 0 && size + lines.len() as u64 > FILE_MAX {
        std::fs::rename(&path, dir.join(format!("{FILE}.1")))?;
    }
    let mut file = std::fs::OpenOptions::new().create(true).append(true).open(&path)?;
    file.write_all(lines.as_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch() -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("fugue-web-diag-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn lines(dir: &Path) -> Vec<Value> {
        std::fs::read_to_string(dir.join(FILE)).unwrap().lines().map(|l| serde_json::from_str(l).unwrap()).collect()
    }

    #[test]
    fn each_report_is_one_line_with_the_time_it_arrived() {
        let dir = scratch();
        let first = json!({ "how": "swipe", "maxGap": 31, "touch": 2600, "snapRisk": 1 });
        let out = record(&dir, &json!({ "action": "webDiag", "reports": [first, { "how": "button", "maxGap": 12 }] }));
        assert!(out.error.is_none());
        assert_eq!(out.extra, Some(json!({ "kept": 2 })));
        record(&dir, &json!({ "action": "webDiag", "reports": [{ "how": "edge" }] }));
        let all = lines(&dir);
        assert_eq!(all.len(), 3);
        assert_eq!(all[0]["report"], first);
        assert_eq!(all[2]["report"]["how"], "edge");
        assert!(chrono::DateTime::parse_from_rfc3339(all[0]["received"].as_str().unwrap()).is_ok());
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn what_is_not_a_report_is_dropped() {
        let dir = scratch();
        let big = json!({ "how": "swipe", "pad": "x".repeat(REPORT_MAX) });
        let many: Vec<Value> = (0..REPORTS_MAX + 5).map(|i| json!({ "i": i })).collect();
        let out = record(&dir, &json!({ "action": "webDiag", "reports": ["text", 3, big, { "how": "button" }] }));
        assert_eq!(out.extra, Some(json!({ "kept": 1 })));
        assert_eq!(record(&dir, &json!({ "action": "webDiag", "reports": many })).extra, Some(json!({ "kept": REPORTS_MAX })));
        assert_eq!(lines(&dir).len(), 1 + REPORTS_MAX);
        assert_eq!(record(&dir, &json!({ "action": "webDiag" })).status, StatusCode::BAD_REQUEST);
        // Nothing to keep writes nothing.
        let empty = scratch();
        assert_eq!(record(&empty, &json!({ "action": "webDiag", "reports": [] })).extra, Some(json!({ "kept": 0 })));
        assert!(!empty.join(FILE).exists());
        std::fs::remove_dir_all(&dir).ok();
        std::fs::remove_dir_all(&empty).ok();
    }

    #[test]
    fn the_file_starts_again_past_its_size_keeping_the_previous_one() {
        let dir = scratch();
        let report = json!({ "how": "swipe", "pad": "y".repeat(7000) });
        let per_request: Vec<Value> = (0..10).map(|_| report.clone()).collect();
        for _ in 0..20 {
            record(&dir, &json!({ "action": "webDiag", "reports": per_request }));
        }
        let size = std::fs::metadata(dir.join(FILE)).unwrap().len();
        let old = std::fs::metadata(dir.join(format!("{FILE}.1"))).unwrap().len();
        assert!(size <= FILE_MAX && old <= FILE_MAX, "{size} {old}");
        assert!(size > 0 && old > FILE_MAX / 2, "{size} {old}");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_diagnostics_request_may_be_larger_than_other_actions() {
        assert_eq!(body_max(br#"{"action":"webDiag","reports":[]}"#), BODY_MAX);
        assert_eq!(body_max(br#"{"action":"noteFocus","pane":"a"}"#), 0);
        assert!(BODY_MAX >= REPORTS_MAX * REPORT_MAX);
    }
}
