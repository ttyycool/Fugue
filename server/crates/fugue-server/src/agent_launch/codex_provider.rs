//! Which model provider Codex runs on, as its `config.toml` says: whose models `agent.catalog`
//! lists (`models::discover_codex`).
//!
//! Only the few keys that choose the provider are read, line by line, so nothing else in the file
//! (keys, tokens) is kept or logged; the provider's own table goes into a hash, never as text.

use super::locate::{self, LocateEnv};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::path::PathBuf;

/// Codex's built-in provider: its models are the ones in the Codex binary.
pub const OPENAI: &str = "openai";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Configured {
    /// `model_provider` (the selected profile's, else the top level's), `openai` when not set.
    pub provider: String,
    /// `model_catalog_json` is set: Codex lists that file's models, whatever the provider.
    pub own_catalog: bool,
    /// Changes when the provider, its table or `model_catalog_json` does.
    pub key: String,
    /// `model` (the selected profile's, else the top level's): what Codex starts on by itself.
    pub model: Option<String>,
}

/// Whether `id` may go into a command line as a provider's name.
pub fn is_safe_provider(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
}

/// What `config.toml` in `$CODEX_HOME` (else `~/.codex`) says; Codex's defaults without one.
pub fn read(env: &LocateEnv) -> Configured {
    let text = config_path(env).and_then(|p| std::fs::read_to_string(p).ok()).unwrap_or_default();
    parse(&text)
}

fn config_path(env: &LocateEnv) -> Option<PathBuf> {
    let home = env.home.as_ref()?;
    // The variable is this process's: it says nothing about another home.
    let set = std::env::var_os("CODEX_HOME").filter(|v| !v.is_empty() && locate::home_dir().as_ref() == Some(home));
    Some(set.map(PathBuf::from).unwrap_or_else(|| home.join(".codex")).join("config.toml"))
}

pub fn parse(text: &str) -> Configured {
    let mut table = String::new();
    let mut fence: Option<&str> = None;
    let mut in_array = false;
    // (table, key, the line)
    let mut lines: Vec<(String, String, &str)> = Vec::new();
    for raw in text.lines() {
        let line = raw.trim();
        // Inside a multi-line string nothing is a key or a table.
        if let Some(mark) = fence {
            if line.contains(mark) {
                fence = None;
            }
            continue;
        }
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        // Nor in an array over several lines, whose rows may start with `[`.
        if in_array {
            in_array = !line.starts_with(']');
            continue;
        }
        if line.starts_with('[') {
            if let Some(name) = table_name(line) {
                table = name;
                continue;
            }
        }
        let Some((key, value)) = line.split_once('=') else { continue };
        for mark in ["\"\"\"", "'''"] {
            if value.trim_start().starts_with(mark) && value.matches(mark).count() == 1 {
                fence = Some(mark);
            }
        }
        in_array = value.trim_start().starts_with('[') && !value.contains(']');
        lines.push((table.clone(), unquoted(key), line));
    }
    let value = |table: &str, key: &str| {
        lines.iter().find(|(t, k, _)| t == table && k == key).and_then(|(_, _, line)| string_value(line.split_once('=')?.1))
    };
    let chosen = |key: &str| {
        value("", "profile").and_then(|profile| value(&format!("profiles.{profile}"), key)).or_else(|| value("", key))
    };
    let provider = chosen("model_provider")
        .filter(|p| is_safe_provider(p))
        .unwrap_or_else(|| OPENAI.to_string());
    let catalog = value("", "model_catalog_json").filter(|v| !v.is_empty());
    let own = format!("model_providers.{provider}");
    let mut hash = DefaultHasher::new();
    catalog.hash(&mut hash);
    for (table, _, line) in &lines {
        if *table == own || table.strip_prefix(&own).is_some_and(|rest| rest.starts_with('.')) {
            line.hash(&mut hash);
        }
    }
    Configured { key: format!("{provider}#{:x}", hash.finish()), own_catalog: catalog.is_some(), model: chosen("model").filter(|m| !m.is_empty()), provider }
}

/// `[a."b c".d]` as `a.b c.d`; None for what is no table header.
fn table_name(line: &str) -> Option<String> {
    let inner = line.trim_start_matches('[');
    let end = inner.find(']')?;
    let name = inner[..end].trim();
    (!name.is_empty()).then(|| name.split('.').map(unquoted).collect::<Vec<_>>().join("."))
}

fn unquoted(text: &str) -> String {
    text.trim().trim_matches(['"', '\'']).to_string()
}

/// A one-line string value, whatever follows it (a comment).
fn string_value(raw: &str) -> Option<String> {
    let raw = raw.trim();
    let quote = raw.chars().next().filter(|c| matches!(c, '"' | '\''))?;
    let rest = &raw[1..];
    Some(rest[..rest.find(quote)?].to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_provider_comes_from_the_top_level_or_the_selected_profile() {
        assert_eq!(parse("").provider, "openai");
        assert_eq!(parse("model = \"x\"\n[model_providers.gate]\nmodel_provider = \"no\"\n").provider, "openai");
        let gate = parse("model_provider = \"gate\" # mine\n[model_providers.gate]\nbase_url = \"https://a\"\n");
        assert_eq!((gate.provider.as_str(), gate.own_catalog), ("gate", false));
        let profile = "profile = 'work'\nmodel_provider = \"gate\"\n[profiles.work]\nmodel_provider = \"other\"\n";
        assert_eq!(parse(profile).provider, "other");
        assert_eq!(parse("profile = \"none\"\nmodel_provider = \"gate\"\n").provider, "gate");
        assert_eq!(parse("model = \"a\"\nprofile = \"work\"\n[profiles.work]\nmodel = \"b\"\n").model.as_deref(), Some("b"));
        assert_eq!(parse("model = \"a\"\n[profiles.work]\nmodel = \"b\"\n").model.as_deref(), Some("a"));
        assert_eq!(parse("[tui]\nmodel = \"c\"\n").model, None);
        // A name that is not fit for a command line is not used.
        assert_eq!(parse("model_provider = \"a b;c\"\n").provider, "openai");
        assert!(parse("model_catalog_json = \"/m.json\"\n").own_catalog);
    }

    #[test]
    fn text_in_a_multi_line_string_is_no_setting() {
        let text = "developer_instructions = \"\"\"\nmodel_provider = \"fake\"\n[profiles.x]\n\"\"\"\nmodel_provider = \"gate\"\n";
        assert_eq!(parse(text).provider, "gate");
        let rows = "hooks = [\n  [\"a\"],\n  [\"b\"]\n]\nnotify = [\"x\", \"y\"]\nmodel_provider = \"gate\"\n";
        assert_eq!(parse(rows).provider, "gate");
    }

    #[test]
    fn the_key_follows_the_providers_table_and_holds_none_of_it() {
        let config = |url: &str, trust: &str| {
            parse(&format!(
                "model_provider = \"gate\"\n[model_providers.gate]\nmodel_catalog_url = \"{url}\"\n[model_providers.gate.auth]\ncommand = \"secret-cmd\"\n[projects.\"/p\"]\ntrust_level = \"{trust}\"\n"
            ))
        };
        let first = config("https://a", "trusted");
        assert_eq!(first.key, config("https://a", "untrusted").key, "Codex writes trust often: no new list for it");
        assert_ne!(first.key, config("https://b", "trusted").key);
        assert!(!first.key.contains("secret") && !first.key.contains("https"));
    }
}
