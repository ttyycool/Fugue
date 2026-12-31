//! Separate Noise transcripts and keys for adjacent links and routed sessions.
//! Only high-entropy Fugue server tokens should be used as pre-shared secrets.
use anyhow::{ensure, Result};
use sha2::{Digest, Sha256};
use snow::{Builder, StatelessTransportState};

pub(super) fn key(token: &str, purpose: &[u8]) -> [u8; 32] {
    Sha256::new()
        .chain_update(b"fugue-mesh-v1/")
        .chain_update(purpose)
        .chain_update([0])
        .chain_update(token.as_bytes())
        .finalize()
        .into()
}

pub(super) trait Wire {
    async fn send(&mut self, packet: Vec<u8>) -> Result<()>;
    async fn recv(&mut self) -> Result<Vec<u8>>;
}

pub(super) struct Cipher {
    state: StatelessTransportState,
    sent: u64,
    received: u64,
}

impl Cipher {
    pub fn seal(&mut self, plain: &[u8]) -> Result<Vec<u8>> {
        let mut buf = vec![0; plain.len() + 16];
        let n = self.state.write_message(self.sent, plain, &mut buf)?;
        self.sent += 1;
        buf.truncate(n);
        Ok(buf)
    }
    pub fn open(&mut self, packet: &[u8]) -> Result<Vec<u8>> {
        let mut buf = vec![0; packet.len()];
        let n = self.state.read_message(self.received, packet, &mut buf)?;
        self.received += 1;
        buf.truncate(n);
        Ok(buf)
    }
    pub fn into_state(self) -> StatelessTransportState {
        self.state
    }
}

pub(super) async fn handshake(
    wire: &mut impl Wire,
    initiate: bool,
    key: &[u8; 32],
    context: &[u8],
) -> Result<Cipher> {
    let builder = Builder::new("Noise_NNpsk2_25519_ChaChaPoly_SHA256".parse()?)
        .psk(2, key)?
        .prologue(context)?;
    let mut noise = if initiate {
        builder.build_initiator()?
    } else {
        builder.build_responder()?
    };
    let mut buf = [0; 128];
    for writing in [initiate, !initiate] {
        if writing {
            let n = noise.write_message(&[], &mut buf)?;
            wire.send(buf[..n].to_vec()).await?;
        } else {
            let msg = wire.recv().await?;
            ensure!(msg.len() <= buf.len() && noise.read_message(&msg, &mut buf)? == 0);
        }
    }
    let mut cipher = Cipher {
        state: noise.into_stateless_transport_mode()?,
        sent: 0,
        received: 0,
    };
    // NNpsk2's first message is anonymous. Require explicit key confirmation
    // in both directions before registering a link or dispatching a single RPC.
    for writing in [initiate, !initiate] {
        if writing {
            wire.send(cipher.seal(b"ready")?).await?;
        } else {
            ensure!(cipher.open(&wire.recv().await?)? == b"ready");
        }
    }
    Ok(cipher)
}
