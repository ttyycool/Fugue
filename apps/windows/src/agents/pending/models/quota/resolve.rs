//! Match DeckQuotaResolver. A shared family bucket is a valid fallback,
//! a different model's bucket is not.
use fugue_protocol::{
    AgentQuotaSnapshot as Snapshot, QuotaWindowSnapshot as Window, QUOTA_NOT_CONNECTED,
    QUOTA_NO_PLAN,
};

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) enum Reason {
    Empty,
    Disconnected,
    NoPlan,
    Reset,
    MissingModel,
    OldServer,
}

pub(super) struct Reading<'a> {
    pub scope: String,
    pub rows: Vec<&'a Window>,
    pub reason: Option<Reason>,
}

pub(super) fn expired(w: &Window, now: i64, recorded: i64) -> bool {
    w.resets_at_ms.is_some_and(|ms| ms > 0) && w.is_expired_at(now.max(0), recorded, 30_000)
}

#[derive(Clone, Copy, PartialEq)]
enum Family {
    Claude,
    OpenAI,
    Gemini(&'static str),
    Unknown,
}

fn family(hint: &str) -> Family {
    let lower = hint.to_ascii_lowercase();
    let words: Vec<_> = lower
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|s| !s.is_empty())
        .collect();
    let any = |keys: &[&str]| keys.iter().any(|s| words.contains(s));
    if any(&["claude", "anthropic", "sonnet", "opus", "haiku"]) {
        return Family::Claude;
    }
    if any(&["gpt", "openai"]) {
        return Family::OpenAI;
    }
    if any(&["orchestrator"]) && (any(&["g1pro"]) || words.windows(2).any(|w| w == ["g1", "pro"])) {
        return Family::Gemini("argon");
    }
    for variant in [
        "argon", "neon", "helium", "hydrogen", "carbon", "flash", "pro",
    ] {
        if words.contains(&variant) {
            return Family::Gemini(variant);
        }
    }
    if any(&["gemini", "orchestrator"]) {
        Family::Gemini("")
    } else {
        Family::Unknown
    }
}

impl Family {
    fn label(self) -> String {
        match self {
            Self::Claude | Self::OpenAI => "3P".into(),
            Self::Gemini("") => "Gemini".into(),
            Self::Gemini(v) => format!("Gemini {}", super::super::name(v)),
            Self::Unknown => String::new(),
        }
    }

    fn rank(self, key: &str, week: bool) -> u8 {
        let suffixes: &[&str] = if week {
            &["weekly", "7d", "sevenday", "seven-day"]
        } else {
            &["5h", "fivehour", "five-hour"]
        };
        if suffixes.contains(&key) {
            return 1;
        }
        let Some((head, tail)) = key.split_once('-') else {
            return 0;
        };
        if let Self::Gemini(v) = self {
            if head == "gemini" && !v.is_empty() && tail.split('-').any(|s| s == v) {
                return 3;
            }
        }
        if !suffixes.contains(&tail) {
            return 0;
        }
        match (self, head) {
            (Self::Claude, "claude" | "anthropic") | (Self::OpenAI, "gpt" | "openai") => 3,
            (Self::Claude | Self::OpenAI, "3p") | (Self::Gemini(_), "gemini") => 2,
            _ => 0,
        }
    }
}

pub(super) fn resolve<'a>(s: &'a Snapshot, hint: &str, now: i64) -> Reading<'a> {
    let mut rows: Vec<_> = s.windows.iter().filter(|w| w.window_minutes > 0).collect();
    let mut scope = s
        .plan_type
        .as_deref()
        .map(|s| match s.trim().to_ascii_lowercase().as_str() {
            "promax" => "ProMax".into(),
            "plus" | "pro" | "team" | "enterprise" => {
                super::super::name(&s.trim().to_ascii_lowercase())
            }
            _ => s.trim().to_string(),
        })
        .unwrap_or_default();
    let mut empty = match s.unavailable.as_deref() {
        Some(QUOTA_NOT_CONNECTED) => Reason::Disconnected,
        Some(QUOTA_NO_PLAN) => Reason::NoPlan,
        _ => Reason::Empty,
    };
    if s.agent == "agy" && !(s.windows.is_empty() && s.buckets.is_empty()) {
        let specified = |h: &&str| {
            !matches!(
                h.trim().to_ascii_lowercase().as_str(),
                "" | "auto" | "default"
            )
        };
        let reported = [s.model.as_deref(), s.model_display_name.as_deref()]
            .into_iter()
            .flatten()
            .filter(specified);
        let fallback;
        let expected = if specified(&hint) {
            hint
        } else {
            fallback = reported.clone().collect::<Vec<_>>().join(" ");
            fallback.as_str()
        };
        let model = family(expected);
        scope = model.label();
        if !s.buckets.is_empty() {
            rows.clear();
            for week in [false, true] {
                let candidates = s
                    .buckets
                    .iter()
                    .filter(|(_, w)| w.window_minutes > 0 && (w.window_minutes > 1440) == week);
                let best = candidates
                    .filter_map(|(k, w)| {
                        let rank = model.rank(&k.to_ascii_lowercase().replace('_', "-"), week);
                        (rank > 0).then_some((rank, k, w))
                    })
                    .max_by(|(ra, ka, a), (rb, kb, b)| {
                        ra.cmp(rb)
                            .then_with(|| {
                                expired(b, now, s.updated_at_ms).cmp(&expired(
                                    a,
                                    now,
                                    s.updated_at_ms,
                                ))
                            })
                            .then_with(|| {
                                a.used_percent
                                    .clamp(0., 100.)
                                    .total_cmp(&b.used_percent.clamp(0., 100.))
                            })
                            .then_with(|| kb.cmp(ka))
                    });
                if let Some((_, _, w)) = best {
                    rows.push(w);
                }
            }
            empty = Reason::MissingModel;
        } else if reported.clone().next().is_some()
            && !reported.clone().any(|h| {
                h.eq_ignore_ascii_case(expected)
                    || (!scope.is_empty() && family(h).label() == scope)
            })
        {
            rows.clear();
            empty = Reason::MissingModel;
        }
    }
    rows.sort_by_key(|w| (w.window_minutes, &w.id));
    let reason = if rows.is_empty() {
        Some(empty)
    } else if rows.iter().all(|w| expired(w, now, s.updated_at_ms)) {
        Some(Reason::Reset)
    } else {
        None
    };
    Reading {
        scope,
        rows,
        reason,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn window(minutes: i64, used: f64) -> Window {
        Window {
            id: minutes.to_string(),
            window_minutes: minutes,
            used_percent: used,
            resets_at_ms: None,
            reset_relative: false,
        }
    }
    #[test]
    fn per_model_routing_keeps_family_and_week_separate() {
        let s = Snapshot {
            agent: "agy".into(),
            buckets: [
                ("gemini_neon_5h".into(), window(300, 88.)),
                ("gemini-carbon-5h".into(), window(300, 20.)),
                ("gemini-weekly".into(), window(10080, 71.)),
                ("3p-5h".into(), window(300, 90.)),
                ("claude-5h".into(), window(300, 30.)),
            ]
            .into(),
            ..Default::default()
        };
        let carbon = resolve(&s, "gemini-4-carbon-pro", 0);
        assert_eq!(carbon.scope, "Gemini Carbon");
        assert_eq!(
            carbon
                .rows
                .iter()
                .map(|w| w.used_percent)
                .collect::<Vec<_>>(),
            [20., 71.]
        );
        assert_eq!(resolve(&s, "Claude Sonnet", 0).rows[0].used_percent, 30.);
        assert_eq!(resolve(&s, "gpt", 0).rows[0].used_percent, 90.);
        assert_eq!(resolve(&s, "default", 0).reason, Some(Reason::MissingModel));
    }

    #[test]
    fn no_plan_is_distinct_from_missing_readings() {
        let mut s = Snapshot {
            agent: "codex".into(),
            unavailable: Some(QUOTA_NO_PLAN.into()),
            ..Default::default()
        };
        assert_eq!(resolve(&s, "", 0).reason, Some(Reason::NoPlan));
        s.unavailable = Some(QUOTA_NOT_CONNECTED.into());
        assert_eq!(resolve(&s, "", 0).reason, Some(Reason::Disconnected));
        s.plan_type = Some("promax".into());
        s.windows = vec![window(10080, 31.)];
        assert_eq!(resolve(&s, "", 0).scope, "ProMax");
        assert_eq!(resolve(&s, "", 0).reason, None);
    }

    #[test]
    fn reset_grace_and_legacy_scope() {
        let mut w = window(300, 97.);
        w.resets_at_ms = Some(2000);
        w.reset_relative = true;
        let mut s = Snapshot {
            agent: "agy".into(),
            model: Some("gemini-neon".into()),
            updated_at_ms: 1000,
            windows: vec![w],
            ..Default::default()
        };
        assert_eq!(
            resolve(&s, "carbon", 1900).reason,
            Some(Reason::MissingModel)
        );
        assert_eq!(resolve(&s, "neon", 31999).reason, None);
        assert_eq!(resolve(&s, "neon", 32000).reason, Some(Reason::Reset));
        s.windows.push(window(10080, 12.));
        assert_eq!(resolve(&s, "neon", 32000).reason, None);
    }
}
