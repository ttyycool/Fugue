//! "Trust this folder?", answered for an agent that was launched with `trust_folder`
//! (`agent.launch`; Fugue Agents starts every agent so): the user picked the folder there, and is
//! not asked again. The agent's own screen is answered with the keys the user would press, so each
//! agent keeps the trust where it keeps it, and Claude Code and Antigravity, which have no option
//! for it, are started like the others.
//!
//! Only that screen, only of the program this launch started, and only the option that trusts the
//! folder and nothing more ([`Interstitial::trusting_option`]). While it is being answered the
//! agent does not count as waiting for the user (`state/activity.rs`). A screen that does not
//! take the answer is left to the user, as one of an agent started by hand is.

use crate::state::BlockActor;
use fugue_agents::screen::interstitial::{detect, Interstitial};
use fugue_agents::screen::screen_lines;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// How long after its start an agent may still come to ask (its shell's profile, a slow start).
const LIMIT: Duration = Duration::from_secs(180);
const TICK: Duration = Duration::from_millis(60);
/// How long a highlight may take to move, and the screen to go once answered.
const MOVE_LIMIT: Duration = Duration::from_millis(1200);
const ANSWER_LIMIT: Duration = Duration::from_secs(6);
/// Keys sent before the screen is left to the user, and how many of them may answer it (one that
/// was taken late could reach the agent's next screen).
const MOST_KEYS: usize = 8;
const MOST_ANSWERS: usize = 2;

/// Whether a launch's trust screen is still to be answered.
#[derive(Debug, Default)]
pub struct FolderTrust(AtomicBool);

impl FolderTrust {
    pub fn ask_nothing(&self) {
        self.0.store(true, Ordering::Release);
    }

    /// The agent was not started, or has no answer to wait for any more.
    pub fn done(&self) {
        self.0.store(false, Ordering::Release);
    }

    pub fn is_pending(&self) -> bool {
        self.0.load(Ordering::Acquire)
    }
}

/// The key that answers `screen`, or brings its highlight one closer to the answer.
fn next_key(screen: &Interstitial) -> Option<Vec<u8>> {
    let wanted = screen.trusting_option()?;
    if let Some(key) = screen.options[wanted].hotkey {
        return Some(key.to_string().into_bytes());
    }
    Some(match screen.highlighted? {
        at if at == wanted => b"\r".to_vec(),
        at if at < wanted => b"\x1b[B".to_vec(),
        _ => b"\x1b[A".to_vec(),
    })
}

/// Answers the trust screen of the agent just typed into `block`, if one comes up. Blocking; the
/// launch's own thread.
pub fn answer(block: &Arc<BlockActor>) {
    let trust = &block.folder_trust;
    if !trust.is_pending() {
        return;
    }
    let outcome = watch(block);
    trust.done();
    match outcome {
        Some(true) => tracing::info!(block = %block.id, "the folder was trusted for the agent just started"),
        Some(false) => {
            tracing::warn!(block = %block.id, "the agent's trust screen did not take the answer: left to the user");
            block.read_screen_again();
        }
        None => {}
    }
}

/// Some(true): asked, and answered. Some(false): it still asks. None: it did not ask.
fn watch(block: &BlockActor) -> Option<bool> {
    let read = || block.format_viewport(true).ok().and_then(|text| detect(&screen_lines(&text))).filter(|s| s.detail == "folder_trust");
    let mut output = block.subscribe_raw();
    let started = Instant::now();
    let (mut ran, mut dirty, mut seen, mut keys, mut answers) = (false, true, None::<Interstitial>, 0, 0);
    while started.elapsed() < LIMIT {
        std::thread::sleep(TICK);
        if block.is_closed() {
            return None;
        }
        // The agent quit (its own "No, exit", a failed start): what runs here next is not ours.
        let shell = block.shell_in_front();
        if ran && shell {
            return None;
        }
        ran |= !shell;
        loop {
            match output.try_recv() {
                Ok(_) | Err(tokio::sync::broadcast::error::TryRecvError::Lagged(_)) => dirty = true,
                Err(tokio::sync::broadcast::error::TryRecvError::Closed) => return None,
                Err(tokio::sync::broadcast::error::TryRecvError::Empty) => break,
            }
        }
        if !std::mem::take(&mut dirty) && seen.is_none() {
            continue;
        }
        let now = read();
        // Drawn whole and still: the same in two looks.
        if now.is_none() || now != seen {
            seen = now;
            continue;
        }
        let Some(screen) = &now else { continue };
        let Some(key) = next_key(screen).filter(|_| keys < MOST_KEYS && answers < MOST_ANSWERS) else { return Some(false) };
        if block.write_input(&key).is_err() {
            return None;
        }
        keys += 1;
        let moves = key.starts_with(b"\x1b");
        answers += usize::from(!moves);
        let sent = Instant::now();
        let mut after = read();
        while after == now && sent.elapsed() < if moves { MOVE_LIMIT } else { ANSWER_LIMIT } {
            std::thread::sleep(TICK);
            after = read();
        }
        if !moves && after.is_none() {
            return Some(true);
        }
        seen = after;
    }
    seen.map(|_| false)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key(rows: &[&str]) -> Option<Vec<u8>> {
        next_key(&detect(rows).expect("a trust screen"))
    }

    #[test]
    fn each_agents_screen_is_answered_with_its_own_keys() {
        let claude = |first, second| key(&["Quick safety check: Is this a project you created or one you trust?", "", first, second, "", "Enter to confirm · Esc to cancel"]);
        assert_eq!(claude("❯ No, exit", "  Yes, I trust this folder").as_deref(), Some(b"\x1b[B".as_slice()));
        assert_eq!(claude("  No, exit", "❯ Yes, I trust this folder").as_deref(), Some(b"\r".as_slice()));
        assert_eq!(claude("  Yes, I trust this folder", "❯ No, exit").as_deref(), Some(b"\x1b[A".as_slice()));
        assert_eq!(claude("  No, exit", "  Yes, I trust this folder"), None, "nothing highlighted: Enter would pick what is not known");
        assert_eq!(key(&["Trust this folder? Codex can read, edit, and run files here", "› 1. Trust and continue", "  2. Open restricted"]).as_deref(), Some(b"\r".as_slice()));
        assert_eq!(key(&["Do you trust the contents of this directory?", "  1. Yes, continue", "❯ 2. No, quit"]).as_deref(), Some(b"\x1b[A".as_slice()));
        assert_eq!(key(&["Trust this folder?", "❯ Yes, I trust this folder", "  No, exit"]).as_deref(), Some(b"\r".as_slice()));
    }

    #[test]
    fn cursors_mcp_servers_are_not_turned_on_with_the_folder() {
        let head = ["Workspace Trust Required", "Do you trust the contents of this directory?"];
        assert_eq!(key(&[head[0], head[1], "▶ [a] Trust this workspace", "  [q] Quit"]).as_deref(), Some(b"a".as_slice()));
        assert_eq!(key(&[head[0], head[1], "▶ [a] Trust this workspace", "  [w] Trust this workspace, but don't enable all MCP servers", "  [q] Quit"]).as_deref(), Some(b"w".as_slice()));
    }

    #[test]
    fn no_other_screen_is_answered() {
        for rows in [
            ["1 hook is new or changed.", "› 1. Review hooks", "  2. Trust all and continue"],
            ["Update available! 1.0 -> 1.1", "› 1. Update now", "  2. Skip"],
        ] {
            assert_eq!(key(&rows), None, "{rows:?}");
        }
    }
}
