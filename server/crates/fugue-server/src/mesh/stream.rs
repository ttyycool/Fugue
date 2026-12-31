//! End-to-end ordered byte streams. Forwarders never terminate the inner
//! Noise session. Retain bounded ciphertext until the destination confirms
//! receipt, so changing next-hop cannot duplicate keystrokes or replay RPCs.
use super::*;
use crypto::Wire;
use route::{DATA, HANDSHAKE, OPEN};
use snow::StatelessTransportState;
use std::collections::VecDeque;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt, DuplexStream},
    time::{timeout, Instant},
};

const CHUNK: usize = 32 * 1024;
const WINDOW: usize = 16;
const EXPIRE: Duration = Duration::from_secs(60);

struct Circuit {
    mesh: Arc<Mesh>,
    other: Uuid,
    id: Uuid,
    first: bool,
    rx: mpsc::Receiver<Packet>,
    owner: mpsc::WeakSender<Packet>,
}
impl Drop for Circuit {
    fn drop(&mut self) {
        let mut sessions = self.mesh.sessions.lock();
        if sessions.get(&(self.other, self.id)).is_some_and(|tx| {
            self.owner
                .upgrade()
                .is_some_and(|owner| tx.same_channel(&owner))
        }) {
            sessions.remove(&(self.other, self.id));
        }
    }
}

impl Circuit {
    fn new(mesh: &Arc<Mesh>, other: Uuid, id: Uuid, opening: Option<Packet>) -> Result<Self> {
        let (tx, rx) = mpsc::channel(2 * WINDOW + 8);
        let mut sessions = mesh.sessions.lock();
        ensure!(
            other != mesh.id
                && sessions.len() < MAX_STREAMS
                && !sessions.contains_key(&(other, id))
        );
        let first = opening.is_none();
        if let Some(p) = opening {
            tx.try_send(p).map_err(|_| anyhow::anyhow!("closed"))?;
        }
        let owner = tx.downgrade();
        sessions.insert((other, id), tx);
        Ok(Self {
            mesh: mesh.clone(),
            other,
            id,
            first,
            rx,
            owner,
        })
    }
    fn packet(&self, kind: u8, bytes: Vec<u8>) -> Packet {
        Packet {
            src: self.mesh.id,
            dst: self.other,
            stream: self.id,
            kind,
            ttl: MAX_HOPS as u8,
            bytes,
        }
    }
    async fn authenticate(&mut self, key: &[u8; 32]) -> Result<StatelessTransportState> {
        let caller = self.first;
        let (src, dst) = if caller {
            (self.mesh.id, self.other)
        } else {
            (self.other, self.mesh.id)
        };
        let prologue = format!("{FEATURE}/stream/{src}/{dst}/{}", self.id);
        let cipher = timeout(
            CONNECT,
            crypto::handshake(self, caller, key, prologue.as_bytes()),
        )
        .await??;
        Ok(cipher.into_state())
    }
}
impl Wire for Circuit {
    async fn send(&mut self, bytes: Vec<u8>) -> Result<()> {
        let kind = if self.first { OPEN } else { HANDSHAKE };
        self.first = false;
        while !self.mesh.send(self.packet(kind, bytes.clone())) {
            tokio::time::sleep(Duration::from_millis(60)).await;
        }
        Ok(())
    }
    async fn recv(&mut self) -> Result<Vec<u8>> {
        let p = self.rx.recv().await.context("mesh disabled")?;
        ensure!(matches!(p.kind, OPEN | HANDSHAKE) && p.bytes.len() <= 128);
        Ok(p.bytes)
    }
}

pub(super) fn accept(m: &Arc<Mesh>, packet: Packet) {
    let Ok(slot) = m.connecting.clone().try_acquire_owned() else {
        return;
    };
    let Some(token) = m.token() else { return };
    let key = crypto::key(&token, b"target");
    let Ok(mut c) = Circuit::new(m, packet.src, packet.stream, Some(packet)) else {
        return;
    };
    tokio::spawn(async move {
        let Ok(noise) = c.authenticate(&key).await else {
            return;
        };
        drop(slot);
        if !c.mesh.enabled() || c.mesh.token().as_deref() != Some(&token) {
            return;
        }
        let Some(state) = c.mesh.state.upgrade() else {
            return;
        };
        let io = start(c, noise, Some(key));
        let (r, w) = tokio::io::split(io);
        crate::transport::handle_framed_io(state, r, w, false).await;
    });
}
pub(super) async fn connect(m: &Arc<Mesh>, other: Uuid, token: &str) -> Result<DuplexStream> {
    ensure!(!token.trim().is_empty() && m.enabled());
    let mut c = Circuit::new(m, other, Uuid::new_v4(), None)?;
    let noise = c.authenticate(&crypto::key(token, b"target")).await?;
    Ok(start(c, noise, None))
}
fn start(c: Circuit, noise: StatelessTransportState, key: Option<[u8; 32]>) -> DuplexStream {
    let (app, wire) = tokio::io::duplex(CHUNK * 2);
    tokio::spawn(async move {
        let _ = pump(c, noise, key, wire).await;
    });
    app
}

// Each direction has a separate Noise transport key. Nonce 0 was consumed
// by handshake confirmation. Even nonces are data, odd nonces cumulative
// acknowledgements. A retry always reuses the original sealed bytes.
fn seal(cipher: &StatelessTransportState, nonce: u64, data: &[u8]) -> Result<Vec<u8>> {
    let mut sealed = vec![0; 8 + data.len() + 16];
    sealed[..8].copy_from_slice(&nonce.to_be_bytes());
    let len = cipher.write_message(nonce, data, &mut sealed[8..])?;
    sealed.truncate(8 + len);
    Ok(sealed)
}
fn number(b: &[u8]) -> Result<u64> {
    Ok(u64::from_be_bytes(b.try_into()?))
}

async fn pump(
    mut c: Circuit,
    cipher: StatelessTransportState,
    key: Option<[u8; 32]>,
    io: DuplexStream,
) -> Result<()> {
    let (mut reader, mut writer) = tokio::io::split(io);
    let (deliver, mut incoming) = mpsc::channel::<Vec<u8>>(WINDOW);
    // A blocked local write must never prevent processing the other direction's ACKs.
    let writes = async move {
        while let Some(bytes) = incoming.recv().await {
            writer.write_all(&bytes).await?;
        }
        Ok::<_, std::io::Error>(())
    };
    tokio::pin!(writes);
    let mut outstanding = VecDeque::<(u64, Vec<u8>, Instant)>::new();
    let mut buffered = BTreeMap::<u64, Vec<u8>>::new();
    let (mut next, mut wanted, mut ack, mut last_ack) = (1u64, 1u64, 1u64, 0u64);
    let mut tick = tokio::time::interval(Duration::from_millis(200));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut last = Instant::now();
    let mut heartbeat = last;
    let mut topology = c.mesh.topology.subscribe();
    let mut local = vec![0u8; CHUNK];
    loop {
        let mut confirm = false;
        let mut reroute = false;
        tokio::select! {
            _ = &mut writes => break,
            n = reader.read(&mut local), if outstanding.len() < WINDOW => {
                let n = n?;
                let sealed = seal(&cipher, next * 2, &local[..n])?;
                c.mesh.send(c.packet(DATA, sealed.clone()));
                if n == 0 { break }
                outstanding.push_back((next, sealed, Instant::now()));
                next += 1;
            }
            msg = c.rx.recv() => {
                let Some(msg) = msg else {
                    // Notify the other endpoint promptly on token rotation.
                    c.mesh.send(c.packet(DATA, seal(&cipher, next * 2, &[])?));
                    break;
                };
                if msg.kind != DATA || !(24..=CHUNK + 24).contains(&msg.bytes.len()) {
                    continue;
                }
                let nonce = number(&msg.bytes[..8])?;
                let seq = nonce / 2;
                if seq == 0 { continue }
                let mut plain = vec![0; msg.bytes.len()];
                let Ok(len) = cipher.read_message(nonce, &msg.bytes[8..], &mut plain) else {
                    continue;
                };
                plain.truncate(len);
                if nonce % 2 == 1 {
                    if seq <= last_ack { continue }
                    last_ack = seq;
                    let done = number(&plain)?;
                    ensure!(done <= next);
                    while outstanding.front().is_some_and(|(idx, _, _)| *idx < done) {
                        outstanding.pop_front();
                    }
                    last = Instant::now();
                } else {
                    if (wanted..wanted + WINDOW as u64).contains(&seq) {
                        buffered.entry(seq).or_insert_with(|| {
                            last = Instant::now();
                            plain
                        });
                    }
                    // Lost ACKs cause duplicates. Re-ack without re-delivering
                    // or letting a stale replay keep this session alive.
                    confirm = true;
                }
            }
            _ = topology.changed() => reroute = true,
            _ = tick.tick() => {
                ensure!(last.elapsed() < EXPIRE && c.mesh.enabled());
                if let Some(expected) = key {
                    ensure!(c.mesh.token().is_some_and(|t| crypto::key(&t, b"target") == expected));
                }
                if heartbeat.elapsed() >= Duration::from_secs(3) { confirm = true; }
            }
        }
        while deliver.capacity() > 0 {
            let Some(bytes) = buffered.remove(&wanted) else {
                break;
            };
            if bytes.is_empty() {
                return Ok(());
            }
            deliver
                .try_send(bytes)
                .map_err(|_| anyhow::anyhow!("local stream closed"))?;
            wanted += 1;
            confirm = true;
        }
        if confirm || reroute {
            let packet = seal(&cipher, ack * 2 + 1, &wanted.to_be_bytes())?;
            ack += 1;
            c.mesh.send(c.packet(DATA, packet));
            heartbeat = Instant::now();
        }
        for (_, bytes, sent) in &mut outstanding {
            if reroute || sent.elapsed() >= Duration::from_millis(800) {
                c.mesh.send(c.packet(DATA, bytes.clone()));
                *sent = Instant::now();
            }
        }
    }
    Ok(())
}
