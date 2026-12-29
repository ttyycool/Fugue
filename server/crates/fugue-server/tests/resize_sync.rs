//! Several clients render the same block (Fugue, Fugue Mobile, the Feishu web terminal), and
//! any of them may resize its PTY. These tests run an Ink-style TUI (the way Claude Code redraws:
//! cursor up over its last frame, erase, print the new frame, counting wrapped rows at the PTY
//! width) and check that a client following the server's frames ends with exactly the server's
//! screen, while a client that keeps its own grid size — what Fugue did — ends garbled.
#![cfg(unix)]

use fugue_protocol::{
    BlockMetaPayload, Frame, FrameKind, PtyResizePayload, PtySizePayload, RpcRequest, RpcResponse,
    SnapshotFormat, SubscribeBlockPayload,
};
use fugue_server::transport::serve_local_ipc;
use fugue_server::ServerState;
use fugue_vt::HeadlessTerminal;
use serde_json::json;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite, ReadHalf, WriteHalf};
use tokio::net::UnixStream;

/// What one client connection has rendered for one subscribed block.
#[derive(Default)]
struct Mirror {
    snapshot: Vec<u8>,
    snapshot_seq: u64,
    snapshot_size: Option<(u16, u16)>,
    /// Applies the snapshot, the output and every `pty_size` notice.
    following: Option<HeadlessTerminal>,
    /// Applies the snapshot and the output but keeps the snapshot's grid (old Fugue behaviour).
    fixed: Option<HeadlessTerminal>,
    last_seq: u64,
    notices: Vec<PtySizePayload>,
}

impl Mirror {
    fn apply(&mut self, frame: &Frame) {
        match frame.kind {
            FrameKind::SnapshotBegin => {
                let begin: fugue_protocol::SnapshotBeginPayload =
                    serde_json::from_slice(&frame.payload).unwrap();
                self.snapshot.clear();
                self.snapshot_seq = begin.seq;
                self.snapshot_size = Some((begin.cols, begin.rows));
            }
            FrameKind::SnapshotChunk => self.snapshot.extend_from_slice(&frame.payload),
            FrameKind::SnapshotReady => {
                self.following = Some(HeadlessTerminal::decode_snapshot(&self.snapshot).unwrap());
                self.fixed = Some(HeadlessTerminal::decode_snapshot(&self.snapshot).unwrap());
                self.last_seq = self.snapshot_seq;
            }
            FrameKind::PtyOutput => {
                let (seq, bytes) = frame.unpack_pty_output().unwrap();
                assert!(
                    seq > self.last_seq,
                    "output frames out of order: {seq} after {}",
                    self.last_seq
                );
                self.following
                    .as_mut()
                    .expect("output before the snapshot")
                    .write(bytes);
                self.fixed.as_mut().unwrap().write(bytes);
                self.last_seq = seq;
            }
            FrameKind::BlockMeta => {
                let meta: BlockMetaPayload = serde_json::from_slice(&frame.payload).unwrap();
                if let Some(size) = meta.pty_size {
                    self.following
                        .as_mut()
                        .expect("a size notice before the snapshot")
                        .resize(size.cols, size.rows, size.cell_width, size.cell_height)
                        .unwrap();
                    self.notices.push(size);
                }
            }
            _ => {}
        }
    }
}

struct Client {
    tx: WriteHalf<UnixStream>,
    mirror: Arc<Mutex<Mirror>>,
    reader: tokio::task::JoinHandle<()>,
}

impl Client {
    async fn connect(path: &Path) -> (ReadHalf<UnixStream>, WriteHalf<UnixStream>) {
        tokio::io::split(UnixStream::connect(path).await.unwrap())
    }

    /// Subscribes on a fresh connection; `resize_first` sends a resize right behind the
    /// subscribe, before any snapshot frame has been read (as Fugue's first layout does).
    async fn subscribe(
        path: &Path,
        block_id: &str,
        stream_id: u32,
        resize_first: Option<(u16, u16)>,
    ) -> Self {
        let (mut rx, mut tx) = Self::connect(path).await;
        let sub = Frame::json(
            FrameKind::SubscribeBlock,
            0,
            &SubscribeBlockPayload {
                block_id: block_id.into(),
                stream_id,
                format: SnapshotFormat::Ghostsnp,
            },
        )
        .unwrap();
        sub.write_to(&mut tx).await.unwrap();
        if let Some((cols, rows)) = resize_first {
            send_resize(&mut tx, block_id, cols, rows).await;
        }
        let mirror = Arc::new(Mutex::new(Mirror::default()));
        let m = Arc::clone(&mirror);
        let reader = tokio::spawn(async move {
            while let Ok(Some(frame)) = Frame::read_from(&mut rx).await {
                if frame.stream_id == stream_id {
                    m.lock().unwrap().apply(&frame);
                }
            }
        });
        Self { tx, mirror, reader }
    }
}

async fn send_resize<W: AsyncWrite + Unpin>(tx: &mut W, block_id: &str, cols: u16, rows: u16) {
    Frame::json(
        FrameKind::PtyResize,
        0,
        &PtyResizePayload {
            block_id: block_id.into(),
            cols,
            rows,
            cell_width: 9,
            cell_height: 20,
        },
    )
    .unwrap()
    .write_to(tx)
    .await
    .unwrap();
}

async fn rpc<R: AsyncRead + Unpin, W: AsyncWrite + Unpin>(
    rx: &mut R,
    tx: &mut W,
    method: &str,
    params: serde_json::Value,
) -> RpcResponse {
    Frame::json(
        FrameKind::RpcRequest,
        0,
        &RpcRequest {
            id: "1".into(),
            method: method.into(),
            params,
        },
    )
    .unwrap()
    .write_to(tx)
    .await
    .unwrap();
    loop {
        let frame = Frame::read_from(rx).await.unwrap().unwrap();
        if frame.kind == FrameKind::RpcResponse {
            return serde_json::from_slice(&frame.payload).unwrap();
        }
    }
}

/// An Ink-style renderer: each frame moves up over the rows the previous one took at the PTY's
/// width, erases to the end of the screen and prints three lines that wrap at narrow widths.
/// It starts drawing once `go` exists and ends by printing `ALL-DRAWN`.
fn ink_like_tui(go: &Path) -> String {
    format!(
        r#"prev=0; frame=0
draw() {{
  set -- $(stty size); c=$2
  if [ "$prev" -gt 0 ]; then printf '\033[%dA\r\033[J' "$prev"; fi
  n=0
  for k in 1 2 3; do
    s="frame-$frame line-$k ............................................................... end"
    printf '%s\r\n' "$s"
    n=$((n + (${{#s}} + c - 1) / c))
  done
  prev=$n; frame=$((frame + 1))
}}
printf 'ready\r\n'
while [ ! -f '{go}' ]; do sleep 0.02; done
i=0; while [ $i -lt 6 ]; do draw; i=$((i + 1)); sleep 0.02; done
printf 'ALL-DRAWN\r\n'
exec sleep 600
"#,
        go = go.display()
    )
}

struct Harness {
    dir: PathBuf,
    ipc: PathBuf,
    state: Arc<ServerState>,
    server: tokio::task::JoinHandle<()>,
}

impl Harness {
    async fn start() -> Self {
        let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
        let dir = PathBuf::from(format!("/tmp/fg-rs-{short}"));
        std::fs::create_dir_all(&dir).unwrap();
        let ipc = dir.join("server.sock");
        let state = ServerState::new(dir.clone(), None);
        state.set_endpoints(Some(ipc.to_string_lossy().into_owned()), None, None);
        let (s, p) = (Arc::clone(&state), ipc.clone());
        let server = tokio::spawn(async move {
            let _ = serve_local_ipc(s, &p).await;
        });
        for _ in 0..100 {
            if ipc.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        Self {
            dir,
            ipc,
            state,
            server,
        }
    }

    async fn create_tui_block(&self, cols: u16, rows: u16) -> (String, PathBuf) {
        let go = self.dir.join("go");
        let (mut rx, mut tx) = Client::connect(&self.ipc).await;
        let resp = rpc(
            &mut rx,
            &mut tx,
            "session.create",
            json!({
                "label": "resize-sync",
                "cwd": self.dir.to_string_lossy(),
                "command": ["/bin/sh", "-c", ink_like_tui(&go)],
                "cols": cols,
                "rows": rows,
            }),
        )
        .await;
        assert!(resp.ok, "session.create failed: {:?}", resp.error);
        let block_id = resp.result.unwrap()["windows"][0]["blocks"][0]["block_id"]
            .as_str()
            .unwrap()
            .to_string();
        let block = self.state.get_block(&block_id).unwrap();
        wait_until(Duration::from_secs(5), || {
            block.format_viewport(true).unwrap().contains("ready")
        })
        .await;
        (block_id, go)
    }

    /// Waits until the TUI has finished and `client` has applied every byte the server has.
    async fn settle(&self, block_id: &str, clients: &[&Client]) {
        let block = self.state.get_block(block_id).unwrap();
        wait_until(Duration::from_secs(10), || {
            block.format_viewport(true).unwrap().contains("ALL-DRAWN")
        })
        .await;
        let seq = block.snapshot().output_seq;
        for client in clients {
            wait_until(Duration::from_secs(5), || {
                client.mirror.lock().unwrap().last_seq >= seq
            })
            .await;
        }
    }

    fn server_screen(&self, block_id: &str) -> ((u16, u16), String) {
        let block = self.state.get_block(block_id).unwrap();
        let snap = block.snapshot();
        (
            (snap.cols, snap.rows),
            block.format_viewport(false).unwrap(),
        )
    }

    fn stop(self, clients: Vec<Client>) {
        for c in clients {
            c.reader.abort();
            drop(c.tx);
        }
        self.state.shutdown_all();
        self.server.abort();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

async fn wait_until(timeout: Duration, mut cond: impl FnMut() -> bool) {
    let deadline = tokio::time::Instant::now() + timeout;
    while !cond() {
        assert!(tokio::time::Instant::now() < deadline, "timed out waiting");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

fn screen(t: &HeadlessTerminal) -> ((u16, u16), String) {
    (t.dimensions(), t.viewport_plain(false).unwrap())
}

/// Another client (Fugue Mobile, the Feishu web terminal) resizes the PTY while Fugue shows the block. Every
/// subscriber hears the new size, in order with the output, and following it keeps Fugue's
/// screen identical to the server's; Fugue's old fixed grid ends up garbled.
#[tokio::test]
async fn a_resize_from_another_client_reaches_every_subscriber_in_order() {
    let h = Harness::start().await;
    let (block_id, go) = h.create_tui_block(50, 20).await;

    let fugue = Client::subscribe(&h.ipc, &block_id, 1, None).await;
    let mut mobile = Client::subscribe(&h.ipc, &block_id, 7, None).await;
    wait_until(Duration::from_secs(5), || {
        fugue.mirror.lock().unwrap().following.is_some()
            && mobile.mirror.lock().unwrap().following.is_some()
    })
    .await;
    send_resize(&mut mobile.tx, &block_id, 100, 30).await;
    std::fs::write(&go, b"").unwrap();
    h.settle(&block_id, &[&fugue, &mobile]).await;

    let server = h.server_screen(&block_id);
    assert_eq!(server.0, (100, 30));
    {
        let f = fugue.mirror.lock().unwrap();
        assert_eq!(
            f.notices
                .iter()
                .map(|n| (n.cols, n.rows))
                .collect::<Vec<_>>(),
            vec![(100, 30)]
        );
        assert_eq!(
            screen(f.following.as_ref().unwrap()),
            server,
            "a client following the notices drifted"
        );
        let fixed = screen(f.fixed.as_ref().unwrap());
        assert_eq!(fixed.0, (50, 20));
        assert_ne!(
            fixed.1, server.1,
            "the fixed-size client was expected to show the garbled screen"
        );
        // The garbling is the Ink redraw going wrong: the TUI moves up over the rows its frame
        // took at 100 columns, fewer than it took on the narrower grid, so earlier frames stay.
        assert!(
            fixed.1.contains("frame-4 line-"),
            "fixed client:\n{}",
            fixed.1
        );
        assert!(!server.1.contains("frame-4 line-"), "server:\n{}", server.1);
    }
    {
        let m = mobile.mirror.lock().unwrap();
        // The client that asked hears its own size too, so it can tell when its request is live.
        assert_eq!(
            m.notices
                .iter()
                .map(|n| (n.cols, n.rows))
                .collect::<Vec<_>>(),
            vec![(100, 30)]
        );
        assert_eq!(screen(m.following.as_ref().unwrap()), server);
    }
    h.stop(vec![fugue, mobile]);
}

/// Fugue reattaching (after a relaunch) subscribes and then, at its first layout, resizes the
/// PTY to its pane before the snapshot has arrived. The snapshot still has the old size, and
/// Fugue used to adopt it, leaving its grid at the old size while the PTY runs at the pane's.
/// The notice after the snapshot brings the client to the size the TUI draws for.
#[tokio::test]
async fn a_resize_sent_before_the_snapshot_arrives_is_announced_after_it() {
    let h = Harness::start().await;
    let (block_id, go) = h.create_tui_block(50, 20).await;

    let fugue = Client::subscribe(&h.ipc, &block_id, 3, Some((100, 30))).await;
    wait_until(Duration::from_secs(5), || {
        fugue.mirror.lock().unwrap().notices.len() == 1
    })
    .await;
    std::fs::write(&go, b"").unwrap();
    h.settle(&block_id, &[&fugue]).await;

    let server = h.server_screen(&block_id);
    assert_eq!(server.0, (100, 30));
    let f = fugue.mirror.lock().unwrap();
    assert_eq!(
        f.snapshot_size,
        Some((50, 20)),
        "the snapshot predates the resize"
    );
    assert_eq!(screen(f.following.as_ref().unwrap()), server);
    let fixed = screen(f.fixed.as_ref().unwrap());
    assert_eq!(fixed.0, (50, 20));
    assert_ne!(fixed.1, server.1);
    drop(f);
    h.stop(vec![fugue]);
}

/// Asking for the size the PTY already has is still acknowledged, so a client waiting for its
/// request to be live is never left waiting.
#[tokio::test]
async fn resizing_to_the_current_size_is_acknowledged_without_resizing() {
    let h = Harness::start().await;
    let (block_id, _go) = h.create_tui_block(60, 20).await;
    let mut fugue = Client::subscribe(&h.ipc, &block_id, 5, None).await;
    wait_until(Duration::from_secs(5), || {
        fugue.mirror.lock().unwrap().following.is_some()
    })
    .await;
    send_resize(&mut fugue.tx, &block_id, 60, 20).await;
    wait_until(Duration::from_secs(5), || {
        fugue.mirror.lock().unwrap().notices.len() == 1
    })
    .await;
    let n = fugue.mirror.lock().unwrap().notices[0];
    assert_eq!((n.cols, n.rows), (60, 20));
    h.stop(vec![fugue]);
}
