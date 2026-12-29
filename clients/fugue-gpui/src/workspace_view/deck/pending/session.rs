//! Session labels exist before the first terminal. Sibling drafts share a
//! host and session ID, even if their tab titles and directories differ.
use super::*;

// Keep these in step with DeckWorkspaceSlug and the server's default names.
const ADJECTIVES: [&str; 36] = [
    "amber",
    "arid",
    "bold",
    "brave",
    "calm",
    "cosmic",
    "crisp",
    "dawn",
    "drifting",
    "dusty",
    "eager",
    "electric",
    "fading",
    "floral",
    "gentle",
    "hidden",
    "humming",
    "icy",
    "lively",
    "lunar",
    "misty",
    "morning",
    "polished",
    "quiet",
    "restless",
    "rolling",
    "shy",
    "silent",
    "solar",
    "sparkling",
    "still",
    "sunlit",
    "tidal",
    "twilight",
    "wandering",
    "wispy",
];
const NOUNS: [&str; 48] = [
    "atoll", "basin", "bay", "brook", "canyon", "cedar", "cliff", "cove", "dune", "ember", "fjord",
    "forest", "glade", "harbour", "hollow", "lagoon", "meadow", "mesa", "moor", "orchard", "pine",
    "prairie", "reef", "ridge", "river", "shoal", "sierra", "spire", "steppe", "summit", "thicket",
    "tundra", "valley", "willow", "alcove", "bluff", "creek", "delta", "grotto", "isle", "marsh",
    "narrows", "oasis", "quarry", "savanna", "strait", "terrace", "vale",
];

fn default_name(taken: &HashSet<String>) -> String {
    for _ in 0..64 {
        let bytes = *Uuid::new_v4().as_bytes();
        let adjective =
            ADJECTIVES[u16::from_le_bytes([bytes[0], bytes[1]]) as usize % ADJECTIVES.len()];
        let noun = NOUNS[u16::from_le_bytes([bytes[2], bytes[3]]) as usize % NOUNS.len()];
        let name = format!("{adjective}-{noun}");
        if !taken.contains(&name) {
            return name;
        }
    }
    // Near saturation visit every pair once, starting in a random position.
    let count = ADJECTIVES.len() * NOUNS.len();
    let start = Uuid::new_v4().as_u128() as usize % count;
    for i in 0..count {
        let n = (start + i) % count;
        let name = format!("{}-{}", ADJECTIVES[n / NOUNS.len()], NOUNS[n % NOUNS.len()]);
        if !taken.contains(&name) {
            return name;
        }
    }
    let mut suffix = 2;
    loop {
        let name = format!("{}-{}-{suffix}", ADJECTIVES[0], NOUNS[0]);
        if !taken.contains(&name) {
            return name;
        }
        suffix += 1;
    }
}

impl Tab {
    fn in_group(&self, row: &Row) -> bool {
        self.session.is_none()
            && self.row.key.host == row.key.host
            && self.row.session == row.session
    }
}

impl Pending {
    pub(in crate::workspace_view::deck) fn group_busy(&self, row: &Row) -> bool {
        self.tabs.iter().any(|tab| tab.in_group(row) && tab.busy())
    }
}

impl Agents {
    pub(super) fn next_session_name(&self, host: Option<Uuid>, cx: &App) -> String {
        let mut names = HashSet::new();
        for window in cx
            .windows()
            .into_iter()
            .filter_map(|w| w.downcast::<FugueWorkspace>())
        {
            let Ok(view) = window.read(cx) else { continue };
            names.extend(
                view.sessions
                    .iter()
                    .filter(|s| s.remote_host_id == host)
                    .map(|s| s.name.to_lowercase()),
            );
        }
        names.extend(
            self.pending
                .tabs
                .iter()
                .filter(|t| t.row.key.host == host && t.session.is_none())
                .map(|t| t.row.group.to_lowercase()),
        );
        default_name(&names)
    }

    // A draft under an existing workspace session uses that session's menu,
    // including when it has no server connection.
    pub(in crate::workspace_view::deck) fn draft_session(&self, row: &Row, cx: &App) -> bool {
        self.pending.tab(row.key).is_some_and(|t| t.in_group(row))
            && !row.window.read(cx).is_ok_and(|v| {
                v.sessions
                    .iter()
                    .any(|s| s.id == row.session && s.remote_host_id == row.key.host)
            })
    }
    pub(in crate::workspace_view::deck) fn rename_draft_session(
        &mut self,
        row: &Row,
        title: &str,
        cx: &mut Context<Self>,
    ) {
        if self.pending.group_busy(row) {
            return;
        }
        for tab in self.pending.tabs.iter_mut().filter(|t| t.in_group(row)) {
            tab.row.group = title.to_owned();
        }
        self.sync(cx);
    }
    pub(in crate::workspace_view::deck) fn close_draft_session(
        &mut self,
        row: &Row,
        cx: &mut Context<Self>,
    ) {
        if self.pending.group_busy(row) {
            return;
        }
        let removed: HashSet<_> = self
            .pending
            .tabs
            .iter()
            .filter(|t| t.in_group(row))
            .map(|t| t.row.key)
            .collect();
        self.pending.tabs.retain(|t| !removed.contains(&t.row.key));
        for &key in &removed {
            self.composer.forget(key);
            self.pending.launches.remove(&key);
        }
        if self.selection.is_some_and(|key| removed.contains(&key)) {
            if let Some(next) = self.pending.tabs.first().map(|t| t.row.key) {
                self.select(Some(next), cx);
            }
        }
        self.sync(cx);
        self.show_selection(cx);
        cx.notify();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn generated_session_name_matches_deck_dictionary() {
        let name = default_name(&HashSet::new());
        let (a, n) = name.split_once('-').unwrap();
        assert!(ADJECTIVES.contains(&a) && NOUNS.contains(&n));
    }
    #[test]
    fn crowded_host_exhausts_pairs_before_using_a_suffix() {
        let mut names: HashSet<_> = ADJECTIVES
            .iter()
            .flat_map(|a| NOUNS.iter().map(move |n| format!("{a}-{n}")))
            .collect();
        names.remove("shy-cliff");
        assert_eq!(default_name(&names), "shy-cliff");
        names.insert("SHY-Cliff".to_lowercase());
        names.insert("amber-atoll-2".into());
        assert_eq!(default_name(&names), "amber-atoll-3");
    }
}
