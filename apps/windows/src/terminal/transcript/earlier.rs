//! Deck log cursors are byte offsets (or ordinal positions for Cursor).
//! Only the owner of a block resolves and opens its log.
use super::*;
use serde_json::json;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Tail {
    pub source: String,
    pub before: Option<u64>,
    pub offsets: Vec<(String, u64)>,
}

impl Tail {
    pub(super) fn read(data: &Value) -> Self {
        Self {
            source: data["source"].as_str().unwrap_or_default().to_owned(),
            before: data["earlier_offset"].as_u64(),
            offsets: data["turns"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|m| Some((m["id"].as_str()?.to_owned(), m["at"].as_u64()?)))
                .collect(),
        }
    }
}

pub(crate) struct Page {
    pub messages: Vec<Message>,
    pub before: Option<u64>,
}

// The server and local Deck log readers already skip up to eight empty windows.
fn previous(from: u64, next: Option<u64>) -> Option<u64> {
    next.filter(|&cursor| cursor < from)
}

impl Target {
    // A server-backed pane reads its own block over the existing connection.
    // Only a direct PTY uses the local filesystem.
    pub(crate) fn can_page_for(&self, host: Option<Uuid>) -> bool {
        match &self.origin {
            Origin::Host(client, _) => client.host_id == host && client.is_connected(),
            Origin::Local(_) => host.is_none(),
        }
    }

    pub(crate) fn earlier(&self, source: &str, path: &str, before: u64) -> Option<Page> {
        let mut data = match &self.origin {
            Origin::Host(client, block) => {
                let reply = client
                    .call_rpc(
                        // block.transcript with deck=true forwards only composer.
                        "block.deck_transcript",
                        json!({"block_id":block,"before":before}),
                    )
                    .ok()?;
                // Never prepend a full snapshot in place of a page.
                if reply.get("earlier_offset").is_none() || reply.get("source").is_some() {
                    return None;
                }
                reply
            }
            Origin::Local(id) => {
                // Recheck session ownership before reading the earlier window.
                verified_rollout(Path::new(path), *id)?;
                let page = fugue_conversations::deck_log::codex_earlier(Path::new(path), before);
                json!({"earlier_offset":page.earlier_offset,"turns":fugue_conversations::deck_log::wire_turns(&page.turns)})
            }
        };
        data["source"] = json!(source);
        data["agent_name"] = json!(self.program);
        Some(Page {
            before: previous(before, data["earlier_offset"].as_u64()),
            messages: deck_messages(&data)?,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn direct_pty_history_is_never_used_for_a_remote_selection() {
        let local = Target::fixture(Uuid::new_v4());
        assert!(local.can_page_for(None));
        assert!(!local.can_page_for(Some(Uuid::new_v4())));
    }

    #[test]
    fn stationary_or_growing_offsets_end_paging() {
        assert_eq!(previous(9, Some(8)), Some(8));
        assert_eq!(previous(9, Some(9)), None);
        assert_eq!(previous(9, Some(10)), None);
        assert_eq!(previous(9, None), None);
    }
    #[test]
    fn deck_pages_keep_all_messages_and_find_has_its_own_limit() {
        let turns: Vec<_> = (0..230)
            .map(|i| json!({"id":i.to_string(),"kind":"user","at":10+i,"text":"line"}))
            .collect();
        let data = json!({"source":"track_a_claude","turns":turns,"earlier_offset":10});
        let tail = Tail::read(&data);
        assert_eq!(tail.offsets[0].1, tail.before.unwrap());
        assert_eq!(deck_messages(&data).unwrap().len(), 230);
        assert_eq!(server_messages(&data).unwrap().len(), 200);
    }
}
