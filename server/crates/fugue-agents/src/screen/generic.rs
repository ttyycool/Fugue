//! The generic fallback: busy words in the last lines ("esc to interrupt", "thinking",
//! "working"), as Deck's `inferActivity` and `dual_track` read them. Heuristic: the machine uses
//! it only for agents that report nothing natively (grok).

pub fn busy(lines: &[&str]) -> bool {
    let non_empty: Vec<&str> = lines.iter().copied().filter(|l| !l.is_empty()).collect();
    let tail = non_empty[non_empty.len().saturating_sub(6)..]
        .join("\n")
        .to_lowercase();
    ["esc to interrupt", "thinking", "working"]
        .iter()
        .any(|w| tail.contains(w))
}
