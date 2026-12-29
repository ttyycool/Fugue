//! A client that reads too slowly fills its queue. The server used to drop it from the block
//! without a word, and that client's terminal stopped where it was for good (2026-12-17: four of
//! the Terminal's panes froze while a release build loaded the Mac). Now it is marked as fallen
//! behind, gets the terminal as it is now once its queue has room, and live output follows.
#![cfg(unix)]

use fugue_protocol::{Frame, FrameKind, SnapshotBeginPayload, SnapshotFormat};
use fugue_server::ServerState;
use fugue_vt::HeadlessTerminal;
use std::path::PathBuf;
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

fn drain(rx: &mut mpsc::Receiver<Frame>, into: &mut Vec<Frame>) {
    while let Ok(frame) = rx.try_recv() {
        into.push(frame);
    }
}

async fn wait_until(limit: Duration, mut ok: impl FnMut() -> bool) -> bool {
    let start = Instant::now();
    while start.elapsed() < limit {
        if ok() {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    ok()
}

/// The screen of the last complete snapshot in `frames`, and its seq.
fn last_snapshot(frames: &[Frame]) -> Option<(String, u64)> {
    let mut found = None;
    let mut bytes = Vec::new();
    let mut seq = 0;
    for frame in frames {
        match frame.kind {
            FrameKind::SnapshotBegin => {
                let begin: SnapshotBeginPayload = serde_json::from_slice(&frame.payload).unwrap();
                bytes.clear();
                seq = begin.seq;
            }
            FrameKind::SnapshotChunk => bytes.extend_from_slice(&frame.payload),
            FrameKind::SnapshotReady => {
                let term = HeadlessTerminal::decode_snapshot(&bytes).unwrap();
                found = Some((term.format_plain(true, false).unwrap(), seq));
            }
            _ => {}
        }
    }
    found
}

fn output_after(frames: &[Frame], seq: u64) -> String {
    frames
        .iter()
        .filter(|f| f.kind == FrameKind::PtyOutput)
        .filter_map(|f| f.unpack_pty_output())
        .filter(|(s, _)| *s > seq)
        .map(|(_, b)| String::from_utf8_lossy(b).into_owned())
        .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn initial_snapshot_waits_for_room_even_after_the_program_exits() {
    let dir = std::env::temp_dir().join(format!("fg-first-{}", uuid::Uuid::new_v4().simple()));
    std::fs::create_dir_all(&dir).unwrap();
    let state = ServerState::new(dir.clone(), None);
    let session = state.create_session(
        None,
        Some(dir.to_string_lossy().into_owned()),
        Some(vec!["/bin/sh".into(), "-c".into(), "echo FINAL-SCREEN".into()]),
        80, 24,
    ).unwrap();
    let block = state.get_block(&session.windows[0].blocks[0].block_id).unwrap();
    assert!(wait_until(Duration::from_secs(5), || {
        block.snapshot().exited.is_some() && block.format_viewport(true).unwrap().contains("FINAL-SCREEN")
    }).await);

    // Another pane has left only two slots. Neither Begin nor a partial
    // screen should be visible until a complete batch fits.
    let (tx, mut rx) = mpsc::channel(16);
    for _ in 0..14 {
        tx.try_send(Frame::new(FrameKind::Pong, 0, Vec::new())).unwrap();
    }
    block.subscribe_framed(1, 7, SnapshotFormat::Ghostsnp, tx).unwrap();
    assert_eq!(rx.len(), 14);
    for _ in 0..14 {
        assert_eq!(rx.try_recv().unwrap().kind, FrameKind::Pong);
    }
    let mut frames = Vec::new();
    assert!(wait_until(Duration::from_secs(5), || {
        drain(&mut rx, &mut frames);
        frames.iter().any(|f| f.kind == FrameKind::BlockMeta)
    }).await);
    assert_eq!(frames.first().unwrap().kind, FrameKind::SnapshotBegin);
    assert_eq!(frames.last().unwrap().kind, FrameKind::BlockMeta);
    assert_eq!(frames.iter().filter(|f| f.kind == FrameKind::SnapshotReady).count(), 1);
    assert!(last_snapshot(&frames).unwrap().0.contains("FINAL-SCREEN"));
    block.unsubscribe_framed(1, 7);
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_subscriber_that_falls_behind_catches_up_from_a_fresh_snapshot() {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let dir = PathBuf::from(format!("/tmp/fg-slow-{short}"));
    std::fs::create_dir_all(&dir).unwrap();
    let state = ServerState::new(dir.clone(), None);
    let script = "while [ ! -f go ]; do sleep 0.05; done; \
                  i=0; while [ $i -lt 300 ]; do echo \"line $i\"; i=$((i+1)); sleep 0.002; done; echo FLOOD-DONE; \
                  while [ ! -f go2 ]; do sleep 0.05; done; echo AFTER-CATCH-UP; sleep 30";
    let session = state
        .create_session(None, Some(dir.to_string_lossy().into_owned()), Some(vec!["/bin/sh".into(), "-c".into(), script.into()]), 80, 24)
        .unwrap();
    let block_id = session.windows[0].blocks[0].block_id.clone();
    let block = state.get_block(&block_id).unwrap();

    // A queue of 16 that nobody reads while the program prints 300 lines.
    let (tx, mut rx) = mpsc::channel::<Frame>(16);
    block.subscribe_framed(1, 7, SnapshotFormat::Ghostsnp, tx).unwrap();
    std::fs::write(dir.join("go"), b"").unwrap();
    assert!(
        wait_until(Duration::from_secs(10), || block.format_viewport(true).unwrap().contains("FLOOD-DONE")).await,
        "the program printed its lines"
    );

    // The client catches up on its queue; the server sends what the terminal is now.
    let mut frames = Vec::new();
    drain(&mut rx, &mut frames);
    let caught_up = wait_until(Duration::from_secs(5), || {
        block.resync_lagging_subscribers();
        drain(&mut rx, &mut frames);
        last_snapshot(&frames).is_some_and(|(screen, _)| screen.contains("FLOOD-DONE"))
    })
    .await;
    assert!(caught_up, "a fresh snapshot shows the end of the output");
    let (_, snapshot_seq) = last_snapshot(&frames).unwrap();

    // Live output resumes after it.
    std::fs::write(dir.join("go2"), b"").unwrap();
    let live = wait_until(Duration::from_secs(5), || {
        drain(&mut rx, &mut frames);
        output_after(&frames, snapshot_seq).contains("AFTER-CATCH-UP")
    })
    .await;
    assert!(live, "output after the snapshot reaches the client");

    let _ = std::fs::remove_dir_all(&dir);
}
