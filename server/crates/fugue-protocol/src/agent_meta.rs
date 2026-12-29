//! Agent identity, conversation titles and window mute as fugue-server resolves them (contract C1).
//!
//! A server that publishes them lists [`AGENT_META_FEATURE`] in `server.version`/`server.info`
//! `features`. Each block in `server.state`, `BlockMeta` and the legacy control `list` carries
//! optional `agent` (a canonical id from [`CANONICAL_AGENTS`], absent for none) and `agent_title`;
//! each window carries `muted`, set with RPC `window.set_muted {window_id, muted}` and announced as
//! event `window.muted_changed {window_id, muted}`.

/// The feature string for `agent`, `agent_title`, `muted` and `window.set_muted`.
pub const AGENT_META_FEATURE: &str = "agent_meta.v1";

/// Every id `agent` may take.
pub const CANONICAL_AGENTS: &[&str] = &[
    "claude", "codex", "traex", "agy", "cursor", "grok", "gemini",
];
