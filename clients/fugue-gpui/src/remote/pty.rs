//! The server serializes snapshots, size changes and output for each
//! subscription. A new snapshot can also arrive after a slow reader catches up.
use super::*;
use fugue_protocol::{
    BlockMetaPayload, PtyResizePayload, PtySizePayload, SnapshotBeginPayload, SnapshotFormat,
    SnapshotReadyPayload, SubscribeBlockPayload, UnsubscribeBlockPayload,
};
use tokio::time::Instant;

const SNAPSHOT_IDLE: Duration = Duration::from_secs(1);

pub(crate) type Reports = std::collections::BTreeMap<String, fugue_protocol::ProgramStatusRecord>;

pub(crate) enum Update<'a> {
    Metadata(Box<BlockMetaPayload>),
    Snapshot {
        cols: u16,
        rows: u16,
        bytes: &'a [u8],
        // Newer PTY bytes must be applied before publishing the restored screen.
        tail: &'a [u8],
        prompts: &'a [i64],
        graphics: Option<&'a [u8]>,
    },
    Output(&'a [u8]),
    Resize(PtySizePayload),
}

type Callback = Box<dyn Fn(Update<'_>) + Send + Sync>;
pub(super) type Handlers = Arc<Mutex<HashMap<u32, Arc<Subscription>>>>;
pub(super) struct Subscription {
    block_id: String,
    state: Mutex<Stream>,
    published: Publication,
    apply: Callback,
    retry: Option<Retry>,
}

#[derive(Default, PartialEq, Eq)]
enum Screen {
    #[default]
    Waiting,
    Ready,
    Detached,
}

// The stream mutex covers VT decoding, which may still be processing a
// large snapshot at the rejoin deadline. Neither the waiter nor a UI close
// should have to acquire that mutex. Keep the predicate and wakeup together.
#[derive(Default)]
struct Publication {
    screen: Mutex<Screen>,
    changed: std::sync::Condvar,
}

impl Publication {
    fn set(&self, next: Screen) {
        let mut screen = self.screen.lock().unwrap();
        // A reader can already be inside the last callback when we detach.
        if *screen != Screen::Detached {
            *screen = next;
            if *screen != Screen::Waiting {
                self.changed.notify_all();
            }
        }
    }

    fn wait(&self, deadline: std::time::Instant) -> bool {
        let screen = self.screen.lock().unwrap();
        let remaining = deadline.saturating_duration_since(std::time::Instant::now());
        let (screen, _) = self.changed.wait_timeout_while(
            screen, remaining, |s| *s == Screen::Waiting,
        ).unwrap();
        *screen == Screen::Ready
    }
}

pub(super) fn detach_all(handlers: &Handlers) {
    let removed = std::mem::take(&mut *handlers.lock().unwrap());
    for sub in removed.into_values() {
        sub.published.set(Screen::Detached);
    }
}

struct Retry {
    handlers: std::sync::Weak<Mutex<HashMap<u32, Arc<Subscription>>>>,
    tx: mpsc::WeakUnboundedSender<Frame>,
    request: Frame,
    stream_id: u32,
}
struct Assembly {
    meta: SnapshotBeginPayload,
    bytes: Vec<u8>,
    output: Vec<u8>,
    last_seq: u64,
    last_progress: Instant,
}
#[derive(Default)]
struct Stream {
    snapshot: Option<Assembly>,
    seq: Option<u64>,
    // One retry timer per incomplete screen. Malformed chunks and live
    // output cannot create more timers or reset backoff.
    retry_pending: Option<Arc<()>>,
}

impl Subscription {
    // Older servers can drop part of the initial snapshot under backpressure.
    // Allow an interleaved Ready to arrive before requesting another screen.
    fn retry_incomplete(&self, stream: &mut Stream) {
        let Some(retry) = &self.retry else { return };
        if stream.retry_pending.is_some() {
            return;
        }
        let ticket = Arc::new(());
        stream.retry_pending = Some(ticket.clone());
        let handlers = retry.handlers.clone();
        let id = retry.stream_id;
        runtime().spawn(async move {
            let mut backoff = SNAPSHOT_IDLE;
            let mut deadline = Instant::now() + backoff;
            loop {
                tokio::time::sleep_until(deadline).await;
                let Some(handlers) = handlers.upgrade() else { return };
                let sub = handlers.lock().unwrap().get(&id).cloned();
                let Some(sub) = sub else { return };
                let state = sub.state.lock().unwrap();
                if !state.retry_pending.as_ref().is_some_and(|t| Arc::ptr_eq(t, &ticket)) {
                    return;
                }
                // A slow transfer can span several seconds. Only actual snapshot
                // progress buys more time, never a busy program's live output.
                if let Some(snap) = &state.snapshot {
                    deadline = snap.last_progress + SNAPSHOT_IDLE;
                    if Instant::now() < deadline {
                        continue;
                    }
                }
                // Serialize with unsubscribe, so closing a pane cannot resurrect it.
                let active = handlers.lock().unwrap();
                if !active.get(&id).is_some_and(|s| Arc::ptr_eq(s, &sub)) {
                    return;
                }
                let Some(retry) = &sub.retry else { return };
                let Some(tx) = retry.tx.upgrade() else { return };
                if tx.send(retry.request.clone()).is_err() {
                    return;
                }
                // A replacement can itself be lost. Keep the stream ID
                // and increase the delay instead of waiting forever for
                // another frame to trigger a new timer.
                backoff = (backoff * 3).min(Duration::from_secs(60));
                deadline = Instant::now() + backoff;
            }
        });
    }

    pub(super) fn receive(&self, frame: Frame) {
        let mut stream = self.state.lock().unwrap();
        match frame.kind {
            FrameKind::SnapshotBegin => {
                let Ok(meta) = serde_json::from_slice::<SnapshotBeginPayload>(&frame.payload)
                else {
                    return;
                };
                if !matches!(meta.format, SnapshotFormat::Vt | SnapshotFormat::VtImages)
                    || meta.stream_id != frame.stream_id
                    || meta.block_id != self.block_id
                {
                    return;
                }
                self.published.set(Screen::Waiting);
                stream.seq = None;
                stream.snapshot = Some(Assembly {
                    last_seq: meta.seq,
                    last_progress: Instant::now(),
                    meta,
                    bytes: Vec::new(),
                    output: Vec::new(),
                });
                // A quiet shell may never produce another frame after a lost Ready.
                self.retry_incomplete(&mut stream);
            }
            FrameKind::SnapshotChunk => {
                if let Some(snap) = &mut stream.snapshot {
                    if frame.payload.len() > snap.meta.total_bytes.saturating_sub(snap.bytes.len()) {
                        stream.snapshot = None;
                        return;
                    }
                    if !frame.payload.is_empty() {
                        snap.bytes.extend_from_slice(&frame.payload);
                        snap.last_progress = Instant::now();
                    }
                }
            }
            FrameKind::SnapshotReady => {
                let Some(snap) = stream.snapshot.as_ref() else {
                    if stream.seq.is_none() {
                        self.retry_incomplete(&mut stream);
                    }
                    return;
                };
                let Ok(ready) = serde_json::from_slice::<SnapshotReadyPayload>(&frame.payload)
                else {
                    return;
                };
                // A delayed Ready from a superseded transfer must not consume
                // the new assembly. Its own timer is already armed.
                if ready.stream_id != frame.stream_id
                    || ready.block_id != self.block_id
                    || ready.seq != snap.meta.seq
                {
                    return;
                }
                let Assembly { meta, bytes: buf, output, last_seq, .. } =
                    stream.snapshot.take().unwrap();
                if buf.len() != meta.total_bytes {
                    return;
                }
                let (bytes, graphics) = if meta.format == SnapshotFormat::VtImages {
                    let Some((vt, images)) = fugue_protocol::vt_images::split(&buf) else {
                        return;
                    };
                    (vt, Some(images))
                } else {
                    (buf.as_slice(), None)
                };
                (self.apply)(Update::Snapshot {
                    cols: meta.cols,
                    rows: meta.rows,
                    bytes,
                    tail: &output,
                    graphics,
                    prompts: meta.prompts.as_deref().unwrap_or_default(),
                });
                stream.seq = Some(last_seq);
                stream.retry_pending = None;
                self.published.set(Screen::Ready);
            }
            FrameKind::PtyOutput => {
                // The eight-byte sequence prefix must never reach the VT parser.
                let Some((seq, bytes)) = frame.unpack_pty_output() else {
                    return;
                };
                if stream.seq.is_none() {
                    // As on macOS, apply bytes newer than the snapshot only
                    // after the VT screen has been restored. Bound orphan data
                    // if a server never sends Ready.
                    self.retry_incomplete(&mut stream);
                    if let Some(snap) = &mut stream.snapshot {
                        if seq <= snap.last_seq {
                            return;
                        }
                        if bytes.len() > fugue_protocol::MAX_FRAME_PAYLOAD_LEN.saturating_sub(snap.output.len()) {
                            stream.snapshot = None;
                            return;
                        }
                        snap.output.extend_from_slice(bytes);
                        snap.last_seq = seq;
                    }
                } else if stream.seq.is_some_and(|last| seq > last) {
                    (self.apply)(Update::Output(bytes));
                    stream.seq = Some(seq);
                }
            }
            FrameKind::BlockMeta => {
                let Ok(meta) = serde_json::from_slice::<BlockMetaPayload>(&frame.payload) else {
                    return;
                };
                if meta.block_id == self.block_id {
                    let size = meta.pty_size;
                    (self.apply)(Update::Metadata(Box::new(meta)));
                    if let Some(size) = size {
                        (self.apply)(Update::Resize(size));
                    }
                }
            }
            _ => {}
        }
    }
}

impl FugueClient {
    pub(crate) fn subscribe_block(&self, block_id: &str, apply: Callback) -> Result<u32> {
        let stream_id = self.next_stream_id.fetch_add(1, Ordering::Relaxed);
        let payload = SubscribeBlockPayload {
            block_id: block_id.into(),
            stream_id,
            format: if self.vt_images.load(Ordering::Relaxed) {
                SnapshotFormat::VtImages
            } else {
                SnapshotFormat::Vt
            },
        };
        let frame = Frame::json(FrameKind::SubscribeBlock, 0, &payload)?;
        let subscription = Arc::new(Subscription {
            block_id: payload.block_id,
            state: Mutex::default(),
            published: Default::default(),
            apply,
            retry: Some(Retry {
                handlers: Arc::downgrade(&self.pty_handlers),
                tx: self.tx.downgrade(),
                request: frame.clone(),
                stream_id,
            }),
        });
        // Take the lock before publishing the handler. The caller must
        // never wait behind an incoming, potentially large VT snapshot.
        let mut state = subscription.state.lock().unwrap();
        {
            let mut handlers = self.pty_handlers.lock().unwrap();
            // A disconnect marks the client offline before draining the map.
            // Never insert a waiter after the final drain.
            if !self.is_connected() || self.tx.send(frame).is_err() {
                bail!("Failed to subscribe to block {block_id}");
            }
            handlers.insert(stream_id, subscription.clone());
        }
        // A quiet shell cannot trigger recovery through output when even
        // SnapshotBegin was lost. Arm the same bounded retry from the start.
        subscription.retry_incomplete(&mut state);
        Ok(stream_id)
    }

    // Called only by the blocking reattachment worker. An enqueued
    // SubscribeBlock alone is no indication that a terminal is usable.
    pub(crate) fn await_screen(&self, id: u32, deadline: std::time::Instant) -> bool {
        let sub = self.pty_handlers.lock().unwrap().get(&id).cloned();
        let Some(sub) = sub else { return false };
        self.is_connected() && sub.published.wait(deadline) && self.is_connected()
    }

    pub(crate) fn unsubscribe_block(&self, stream_id: u32) {
        let Some(sub) = self.pty_handlers.lock().unwrap().remove(&stream_id) else {
            return;
        };
        sub.published.set(Screen::Detached);
        let payload = UnsubscribeBlockPayload {
            block_id: sub.block_id.clone(),
            stream_id,
        };
        if let Ok(frame) = Frame::json(FrameKind::UnsubscribeBlock, 0, &payload) {
            let _ = self.tx.send(frame);
        }
    }

    pub(crate) fn send_pty_resize(&self, block_id: &str, grid: PtySizePayload) -> bool {
        let size = PtyResizePayload {
            block_id: block_id.into(),
            cols: grid.cols,
            rows: grid.rows,
            cell_width: grid.cell_width,
            cell_height: grid.cell_height,
        };
        self.is_connected()
            && Frame::json(FrameKind::PtyResize, 0, &size)
                .is_ok_and(|frame| self.tx.send(frame).is_ok())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::DuplexStream;

    async fn next(stream: &mut DuplexStream, kind: FrameKind) -> Frame {
        let frame = tokio::time::timeout(Duration::from_secs(3), Frame::read_from(stream))
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(frame.kind, kind);
        frame
    }
    #[test]
    fn closing_a_block_preserves_fifo_and_does_not_wait_for_a_reply() {
        runtime().block_on(async {
            let (client, mut wire) = tokio::io::duplex(4096);
            let (client, _) = FugueClient::from_async_stream(client, None, None);
            let old = client
                .subscribe_block("block:old", Box::new(|_| {}))
                .unwrap();
            let active = client
                .subscribe_block("block:active", Box::new(|_| {}))
                .unwrap();
            for _ in 0..2 {
                next(&mut wire, FrameKind::SubscribeBlock).await;
            }
            client.unsubscribe_block(old);
            client.close_block("block:old");
            assert!(client.send_pty_input(active, b"k"));
            next(&mut wire, FrameKind::UnsubscribeBlock).await;
            let close = next(&mut wire, FrameKind::RpcRequest).await;
            let rpc: RpcRequest = serde_json::from_slice(&close.payload).unwrap();
            assert_eq!(rpc.method, "block.close");
            assert_eq!(rpc.params, json!({"block_id":"block:old"}));
            let key = next(&mut wire, FrameKind::PtyInput).await;
            assert_eq!(key.stream_id, active);
            assert_eq!(&key.payload[..], b"k");
            assert!(client.pending.lock().unwrap().contains_key(&rpc.id));
            let ack = RpcResponse::ok(rpc.id, json!({"ok":true}));
            Frame::new(FrameKind::RpcResponse, 0, serde_json::to_vec(&ack).unwrap())
                .write_to(&mut wire)
                .await
                .unwrap();
            tokio::time::timeout(Duration::from_secs(2), async {
                while !client.pending.lock().unwrap().is_empty() {
                    tokio::task::yield_now().await;
                }
            })
            .await
            .unwrap();
        });
    }

    #[test]
    fn requests_graphics_only_when_the_server_advertises_it() {
        runtime().block_on(async {
            let (client, mut wire) = tokio::io::duplex(4096);
            let (client, _) = FugueClient::from_async_stream(client, None, None);
            for (enabled, format) in [(false, SnapshotFormat::Vt), (true, SnapshotFormat::VtImages)] {
                client.vt_images.store(enabled, Ordering::Relaxed);
                client.subscribe_block("block:images", Box::new(|_| {})).unwrap();
                let frame = next(&mut wire, FrameKind::SubscribeBlock).await;
                let req: SubscribeBlockPayload = serde_json::from_slice(&frame.payload).unwrap();
                assert_eq!(req.format, format);
            }
        });
    }

    #[test]
    fn controls_use_typed_payloads_and_input_uses_subscribed_stream() {
        runtime().block_on(async {
            let (client, mut wire) = tokio::io::duplex(4096);
            let (client, _) = FugueClient::from_async_stream(client, None, None);
            let block = "block:terminal";
            let id = client.subscribe_block(block, Box::new(|_| {})).unwrap();
            let request = next(&mut wire, FrameKind::SubscribeBlock).await;
            let sub: SubscribeBlockPayload = serde_json::from_slice(&request.payload).unwrap();
            assert_eq!(request.stream_id, 0);
            assert_eq!(
                sub,
                SubscribeBlockPayload {
                    block_id: block.into(),
                    stream_id: id,
                    format: SnapshotFormat::Vt
                }
            );
            assert!(client.send_pty_input(id, b"\x1b[B"));
            let key = next(&mut wire, FrameKind::PtyInput).await;
            assert_eq!(key.stream_id, id);
            assert_eq!(&key.payload[..], b"\x1b[B");
            assert!(client.send_pty_resize(
                block,
                PtySizePayload {
                    cols: 101,
                    rows: 29,
                    cell_width: 11,
                    cell_height: 23,
                }
            ));
            let resize = next(&mut wire, FrameKind::PtyResize).await;
            let size: PtyResizePayload = serde_json::from_slice(&resize.payload).unwrap();
            assert_eq!(
                (size.block_id.as_str(), size.cols, size.rows),
                (block, 101, 29)
            );
            assert_eq!((size.cell_width, size.cell_height), (11, 23));
            client.unsubscribe_block(id);
            let end = next(&mut wire, FrameKind::UnsubscribeBlock).await;
            let end: UnsubscribeBlockPayload = serde_json::from_slice(&end.payload).unwrap();
            assert_eq!(end.stream_id, id);
            assert_eq!(end.block_id, block);
            assert!(client.pty_handlers.lock().unwrap().is_empty());
        })
    }

    #[test]
    fn metadata_replaces_process_records_only_on_the_matching_stream() {
        let observed = Arc::new(Mutex::new(Vec::new()));
        let result = observed.clone();
        let s = Subscription {
            block_id: "active".into(),
            state: Mutex::default(),
            published: Default::default(),
            retry: None,
            apply: Box::new(move |update| {
                if let Update::Metadata(meta) = update {
                    result.lock().unwrap().push(meta.statuses.len());
                }
            }),
        };
        for (block, idle) in [("other", true), ("active", true), ("active", false)] {
            let mut meta = serde_json::json!({"block_id":block, "title":"", "program_name":"", "cwd":"", "pid":0, "foreground_group":0});
            if idle {
                meta["statuses"] = serde_json::json!({"job":{"id":"job","state":0,"kind":0,"progress":0,
                    "app":"probe","message":"","title":"Queued","updated_at_ms":42}});
            }
            s.receive(Frame::json(FrameKind::BlockMeta, 7, &meta).unwrap());
        }
        assert_eq!(*observed.lock().unwrap(), [1, 0]);
    }

    #[test]
    fn incomplete_screen_retries_on_the_same_stream_and_stops_after_unsubscribe() {
        runtime().block_on(async {
            let (client, mut wire) = tokio::io::duplex(4096);
            let (client, _) = FugueClient::from_async_stream(client, None, None);
            let id = client.subscribe_block("tui", Box::new(|_| {})).unwrap();
            let first = next(&mut wire, FrameKind::SubscribeBlock).await;
            for seq in 1..=3 {
                Frame::pty_output(id, seq, b"x").write_to(&mut wire).await.unwrap();
            }
            assert_eq!(next(&mut wire, FrameKind::SubscribeBlock).await, first);
            assert!(client.send_pty_input(id, b"a"));
            let key = next(&mut wire, FrameKind::PtyInput).await;
            assert_eq!(key.stream_id, id);
            assert_eq!(&key.payload[..], b"a");

            let other = client.subscribe_block("other", Box::new(|_| {})).unwrap();
            next(&mut wire, FrameKind::SubscribeBlock).await;
            let sub = client.pty_handlers.lock().unwrap().get(&other).unwrap().clone();
            sub.receive(Frame::pty_output(other, 1, b"x"));
            client.unsubscribe_block(other);
            next(&mut wire, FrameKind::UnsubscribeBlock).await;
            assert!(tokio::time::timeout(Duration::from_millis(1250), Frame::read_from(&mut wire))
                .await.is_err());
        });
    }

    #[test]
    fn detach_wakes_rejoin_even_while_the_snapshot_is_being_applied() {
        use std::time::Instant as Clock;
        runtime().block_on(async {
            for reason in ["unsubscribe", "disconnect", "eof"] {
                let (stream, mut peer) = tokio::io::duplex(4096);
                let (client, _) = FugueClient::from_async_stream(stream, None, None);
                let id = client.subscribe_block("draft", Box::new(|_| {})).unwrap();
                next(&mut peer, FrameKind::SubscribeBlock).await;
                let sub = client.pty_handlers.lock().unwrap()[&id].clone();
                // Model a reader decoding VT data, not available to signal Ready.
                let decoding = sub.state.lock().unwrap();
                let waiter = client.clone();
                let task = std::thread::spawn(move || {
                    waiter.await_screen(id, Clock::now() + Duration::from_secs(6))
                });
                let limit = Clock::now() + Duration::from_secs(2);
                // The map and this test hold two references until the waiter starts.
                while Arc::strong_count(&sub) < 3 {
                    assert!(Clock::now() < limit, "rejoin did not start");
                    std::thread::yield_now();
                }
                match reason {
                    "unsubscribe" => client.unsubscribe_block(id),
                    "disconnect" => client.disconnect(),
                    _ => drop(peer),
                }
                while !task.is_finished() {
                    assert!(Clock::now() < limit, "rejoin still waiting after {reason}");
                    std::thread::sleep(Duration::from_millis(2));
                }
                assert!(!task.join().unwrap());
                drop(decoding);
                assert!(client.pty_handlers.lock().unwrap().is_empty());
                // A delayed callback for the removed stream cannot publish it.
                sub.published.set(Screen::Waiting);
                sub.published.set(Screen::Ready);
                assert!(!sub.published.wait(Clock::now()));
                if reason != "unsubscribe" {
                    assert!(client.subscribe_block("dead", Box::new(|_| {})).is_err());
                }
            }
        });
    }

    #[test]
    fn rejoin_deadline_is_independent_of_the_vt_decoder_lock() {
        let (stream, _peer) = tokio::io::duplex(4096);
        let (client, _) = FugueClient::from_async_stream(stream, None, None);
        let id = client.subscribe_block("busy", Box::new(|_| {})).unwrap();
        let sub = client.pty_handlers.lock().unwrap()[&id].clone();
        let decoding = sub.state.lock().unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        let waiter = client.clone();
        let task = std::thread::spawn(move || {
            let deadline = std::time::Instant::now() + Duration::from_millis(30);
            let _ = tx.send(waiter.await_screen(id, deadline));
        });
        let result = rx.recv_timeout(Duration::from_secs(1));
        drop(decoding);
        task.join().unwrap();
        assert_eq!(result, Ok(false));
        client.unsubscribe_block(id);
    }

    #[test]
    fn silent_subscription_retries_with_backoff_until_a_screen_arrives() {
        runtime().block_on(async {
            let (client, mut wire) = tokio::io::duplex(4096);
            let (client, _) = FugueClient::from_async_stream(client, None, None);
            let id = client.subscribe_block("quiet", Box::new(|_| {})).unwrap();
            let request = next(&mut wire, FrameKind::SubscribeBlock).await;
            assert_eq!(next(&mut wire, FrameKind::SubscribeBlock).await, request);
            assert!(!client.await_screen(id, std::time::Instant::now()));
            assert!(tokio::time::timeout(Duration::from_millis(1250), Frame::read_from(&mut wire))
                .await.is_err());
            assert_eq!(next(&mut wire, FrameKind::SubscribeBlock).await, request);
            let sub = client.pty_handlers.lock().unwrap().get(&id).unwrap().clone();
            let meta = SnapshotBeginPayload {
                block_id: "quiet".into(), stream_id: id, seq: 8, format: SnapshotFormat::Vt,
                cols: 80, rows: 24, total_bytes: 0, prompts: None,
            };
            sub.receive(Frame::json(FrameKind::SnapshotBegin, id, &meta).unwrap());
            let ready = SnapshotReadyPayload { block_id: "quiet".into(), stream_id: id, seq: 8 };
            sub.receive(Frame::json(FrameKind::SnapshotReady, id, &ready).unwrap());
            assert!(client.await_screen(id, std::time::Instant::now()));
            assert!(sub.state.lock().unwrap().retry_pending.is_none());
            client.unsubscribe_block(id);
        });
    }

    #[test]
    fn quiet_snapshot_missing_ready_requests_a_replacement_and_resumes() {
        runtime().block_on(async {
            let (client, mut wire) = tokio::io::duplex(4096);
            let (client, _) = FugueClient::from_async_stream(client, None, None);
            let seen = Arc::new(Mutex::new(Vec::new()));
            let result = seen.clone();
            let id = client.subscribe_block("tui", Box::new(move |update| {
                let mut out = result.lock().unwrap();
                match update {
                    Update::Snapshot { bytes, tail, .. } => {
                        out.extend_from_slice(bytes);
                        out.extend_from_slice(tail);
                    }
                    Update::Output(bytes) => out.extend_from_slice(bytes),
                    _ => panic!("unexpected update"),
                }
            })).unwrap();
            let first = next(&mut wire, FrameKind::SubscribeBlock).await;
            let sub = client.pty_handlers.lock().unwrap().get(&id).unwrap().clone();
            let begin = |seq, bytes: &[u8]| {
                let meta = SnapshotBeginPayload {
                    block_id: "tui".into(),
                    stream_id: id,
                    seq,
                    format: SnapshotFormat::Vt,
                    cols: 80,
                    rows: 24,
                    total_bytes: bytes.len(),
                    prompts: None,
                };
                sub.receive(Frame::json(FrameKind::SnapshotBegin, id, &meta).unwrap());
                sub.receive(Frame::new(FrameKind::SnapshotChunk, id, bytes.to_vec()));
            };
            assert!(!client.await_screen(id, std::time::Instant::now()));
            begin(1, b"old");
            assert!(!client.await_screen(id, std::time::Instant::now()));
            assert_eq!(next(&mut wire, FrameKind::SubscribeBlock).await, first);
            assert!(seen.lock().unwrap().is_empty());
            begin(2, b"new");
            let ready = SnapshotReadyPayload { block_id: "tui".into(), stream_id: id, seq: 2 };
            sub.receive(Frame::json(FrameKind::SnapshotReady, id, &ready).unwrap());
            sub.receive(Frame::pty_output(id, 3, b"!"));
            assert!(client.await_screen(id, std::time::Instant::now()));
            assert_eq!(&*seen.lock().unwrap(), b"new!");
            assert!(sub.state.lock().unwrap().retry_pending.is_none());
        });
    }

    #[test]
    fn chunked_snapshot_resync_and_sequence_bytes_are_not_terminal_output() {
        let observed = Arc::new(Mutex::new(Vec::new()));
        let result = observed.clone();
        let s = Subscription {
            block_id: "tui".into(),
            state: Mutex::default(),
            published: Default::default(),
            retry: None,
            apply: Box::new(move |update| {
                let mut out = result.lock().unwrap();
                match update {
                    Update::Snapshot { bytes, tail, .. } => {
                        if bytes == b"abc" {
                            assert_eq!(tail, b"!?");
                        }
                        *out = bytes.to_vec();
                        out.extend_from_slice(tail);
                    }
                    Update::Output(bytes) => out.extend_from_slice(bytes),
                    _ => panic!("unexpected resize"),
                }
            }),
        };
        let begin = |seq| {
            s.receive(
                Frame::json(
                    FrameKind::SnapshotBegin,
                    7,
                    &SnapshotBeginPayload {
                        block_id: "tui".into(),
                        stream_id: 7,
                        seq,
                        format: SnapshotFormat::Vt,
                        cols: 80,
                        rows: 24,
                        total_bytes: 3,
                        prompts: None,
                    },
                )
                .unwrap(),
            )
        };
        let ready = |seq| {
            s.receive(
                Frame::json(
                    FrameKind::SnapshotReady,
                    7,
                    &SnapshotReadyPayload {
                        block_id: "tui".into(),
                        stream_id: 7,
                        seq,
                    },
                )
                .unwrap(),
            )
        };
        let part = |b: &[u8]| s.receive(Frame::new(FrameKind::SnapshotChunk, 7, b.to_vec()));
        begin(20);
        part(&[0xe7]);
        part(&[0x95, 0x8c]);
        assert!(observed.lock().unwrap().is_empty());
        ready(20);
        s.receive(Frame::pty_output(7, 20, b"stale"));
        s.receive(Frame::pty_output(7, 27, b"\x1b[2Jnew"));
        s.receive(Frame::pty_output(7, 27, b"repeat"));
        s.receive(Frame::new(FrameKind::PtyOutput, 7, vec![1, 2, 3]));
        assert_eq!(&*observed.lock().unwrap(), "界\x1b[2Jnew".as_bytes());
        begin(30);
        part(b"xy");
        s.receive(Frame::pty_output(7, 32, b"discard with incomplete screen"));
        ready(30);
        assert_eq!(&*observed.lock().unwrap(), "界\x1b[2Jnew".as_bytes());
        begin(40);
        part(b"a");
        s.receive(Frame::pty_output(7, 40, b"stale"));
        s.receive(Frame::pty_output(7, 41, b"!"));
        s.receive(Frame::pty_output(7, 41, b"duplicate"));
        part(b"bc");
        s.receive(Frame::pty_output(7, 42, b"?"));
        assert_eq!(&*observed.lock().unwrap(), "界\x1b[2Jnew".as_bytes());
        ready(40);
        s.receive(Frame::pty_output(7, 42, b"duplicate"));
        s.receive(Frame::pty_output(7, 43, b"."));
        assert_eq!(&*observed.lock().unwrap(), b"abc!?.");
        assert!(s.published.wait(std::time::Instant::now()));
        begin(50);
        assert!(!s.published.wait(std::time::Instant::now()));
        part(b"old");
        s.receive(Frame::pty_output(7, 51, b"superseded"));
        begin(60);
        part(b"n");
        ready(50);
        assert!(!s.published.wait(std::time::Instant::now()));
        part(b"ew");
        ready(60);
        assert!(s.published.wait(std::time::Instant::now()));
        assert_eq!(&*observed.lock().unwrap(), b"new");
    }
}
