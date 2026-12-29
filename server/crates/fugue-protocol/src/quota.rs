//! Account-level local quota snapshots for supported coding agents (`agent_quota.v1`).
//!
//! Only Codex, Claude Code and Antigravity (`agy`) expose reliable local account quota data
//! without network requests. Other agents (TRAE, Cursor, etc.) are intentionally
//! excluded so clients never display fabricated or empty quota chrome for them.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// Advertised in `server.version` / `server.info` `features`.
pub const AGENT_QUOTA_FEATURE: &str = "agent_quota.v1";
/// Event emitted whenever any supported agent's local account quota changes.
pub const AGENT_QUOTA_CHANGED_EVENT: &str = "agent.quota_changed";
/// Canonical IDs of agents supported by `agent.quota`.
pub const SUPPORTED_QUOTA_AGENTS: [&str; 3] = ["codex", "claude", "agy"];

fn is_false(v: &bool) -> bool {
    !*v
}

/// Formats a quota window duration dynamically from `window_minutes` (e.g. `300` -> `5h`,
/// `10080` -> `7d`, `1440` -> `1d`, `90` -> `90m`). Never assumes `primary == 5h`.
pub fn format_quota_window_name(window_minutes: i64) -> String {
    if window_minutes > 0 && window_minutes % 1440 == 0 {
        return format!("{}d", window_minutes / 1440);
    }
    if window_minutes > 0 && window_minutes % 60 == 0 {
        return format!("{}h", window_minutes / 60);
    }
    format!("{}m", window_minutes.max(1))
}

/// One account-level rate-limit window.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct QuotaWindowSnapshot {
    /// Stable identifier (`primary`, `secondary`, `five_hour`, `seven_day`, or Antigravity bucket
    /// key such as `gemini-neon-5h`).
    pub id: String,
    /// Window length in minutes (e.g. `300` for 5h, `10080` for 7d).
    pub window_minutes: i64,
    /// Used percentage clamped to `0.0..=100.0`.
    pub used_percent: f64,
    /// Reset deadline as Unix epoch milliseconds, when reported.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resets_at_ms: Option<i64>,
    /// True when `resets_at_ms` came from a relative `reset_in_seconds` countdown.
    #[serde(default, skip_serializing_if = "is_false")]
    pub reset_relative: bool,
}

impl QuotaWindowSnapshot {
    /// Whether this window has passed its reset deadline at `now_ms` (making the old used
    /// percentage invalid). Relative windows that were active when recorded receive `grace_ms`
    /// (typically `WRITE_DEDUPE_MS`, 30 s) so deduped unchanged frames do not expire early.
    pub fn is_expired_at(&self, now_ms: i64, recorded_at_ms: i64, relative_grace_ms: i64) -> bool {
        let Some(resets_at_ms) = self.resets_at_ms else {
            return false;
        };
        let effective_now = now_ms.max(recorded_at_ms);
        let grace = if self.reset_relative && resets_at_ms > recorded_at_ms {
            relative_grace_ms.max(0)
        } else {
            0
        };
        resets_at_ms <= effective_now - grace
    }
}

/// Optional credits metadata reported by Codex.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QuotaCreditsSnapshot {
    #[serde(default)]
    pub has_credits: bool,
    #[serde(default)]
    pub unlimited: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub balance: Option<String>,
}

/// `AgentQuotaSnapshot::unavailable`: Fugue does not read the agent's status line, the only place
/// it tells its quota (the integration is off or older, or the user's settings turn it off).
pub const QUOTA_NOT_CONNECTED: &str = "not_connected";
/// The login in use has no plan with a quota (an API key).
pub const QUOTA_NO_PLAN: &str = "no_plan";
/// The agent has told nothing yet: it does with its next answer.
pub const QUOTA_NO_READING: &str = "no_reading";

/// Account-level local quota snapshot for one supported agent on a host.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct AgentQuotaSnapshot {
    /// Canonical agent id (`codex`, `claude`, `agy`).
    pub agent: String,
    /// Local data source (`codex_rollout`, `codex_app_server`, `statusline`).
    pub source: String,
    /// Unix milliseconds when this reading was recorded/observed.
    pub updated_at_ms: i64,
    /// Primary/secondary or 5h/7d quota windows.
    #[serde(default)]
    pub windows: Vec<QuotaWindowSnapshot>,
    /// Antigravity per-model quota buckets keyed by normalized bucket key.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub buckets: BTreeMap<String, QuotaWindowSnapshot>,
    /// Plan type when reported (e.g. Codex `promax`, `pro`, `plus`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plan_type: Option<String>,
    /// Credits metadata when reported by Codex.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub credits: Option<QuotaCreditsSnapshot>,
    /// Model id at snapshot time (used only as fallback when Antigravity `buckets` is absent).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// Model display name at snapshot time.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_display_name: Option<String>,
    /// Why there is no quota (`QUOTA_*`): `windows` and `buckets` are empty then, which a client
    /// that does not know this field shows as no data. `updated_at_ms` is 0 for a reason that is
    /// no reading of the agent's.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub unavailable: Option<String>,
}

impl AgentQuotaSnapshot {
    pub fn unavailable(agent: &str, source: &str, reason: &str, updated_at_ms: i64) -> Self {
        Self {
            agent: agent.into(),
            source: source.into(),
            unavailable: Some(reason.into()),
            updated_at_ms,
            ..Self::default()
        }
    }

    pub fn has_quota(&self) -> bool {
        !self.windows.is_empty() || !self.buckets.is_empty()
    }
}

/// Reply payload of `agent.quota`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AgentQuotaResponse {
    pub supported_agents: Vec<String>,
    #[serde(default)]
    pub quotas: BTreeMap<String, AgentQuotaSnapshot>,
}

/// Payload of `agent.quota_changed`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AgentQuotaChangedPayload {
    pub agent: String,
    pub quota: AgentQuotaSnapshot,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn window_names_are_derived_from_window_minutes() {
        assert_eq!(format_quota_window_name(300), "5h");
        assert_eq!(format_quota_window_name(10_080), "7d");
        assert_eq!(format_quota_window_name(1_440), "1d");
        assert_eq!(format_quota_window_name(60), "1h");
        assert_eq!(format_quota_window_name(90), "90m");
        assert_eq!(format_quota_window_name(15), "15m");
        assert_eq!(format_quota_window_name(0), "1m");
    }

    #[test]
    fn expiry_checks_absolute_and_relative_deadlines() {
        let now = 1_800_000_000_000i64;
        let abs = QuotaWindowSnapshot {
            id: "primary".into(),
            window_minutes: 300,
            used_percent: 42.0,
            resets_at_ms: Some(now + 10_000),
            reset_relative: false,
        };
        assert!(!abs.is_expired_at(now + 9_999, now, 30_000));
        assert!(abs.is_expired_at(now + 10_000, now, 30_000));

        let rel = QuotaWindowSnapshot {
            id: "gemini-neon-5h".into(),
            window_minutes: 300,
            used_percent: 12.0,
            resets_at_ms: Some(now + 10_000),
            reset_relative: true,
        };
        assert!(!rel.is_expired_at(now + 39_999, now, 30_000));
        assert!(rel.is_expired_at(now + 40_000, now, 30_000));

        let no_deadline = QuotaWindowSnapshot {
            id: "primary".into(),
            window_minutes: 10_080,
            used_percent: 5.0,
            resets_at_ms: None,
            reset_relative: false,
        };
        assert!(!no_deadline.is_expired_at(now + 999_999_999, now, 30_000));
    }
}
