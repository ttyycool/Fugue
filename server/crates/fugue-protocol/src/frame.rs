use bytes::{BufMut, Bytes, BytesMut};
use thiserror::Error;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub const PROTOCOL_VERSION: u8 = 1;
pub const FRAME_HEADER_LEN: usize = 12;
/// 32 MiB hard frame ceiling (large GHOSTSNP snapshots are chunked into 256 KiB slices).
pub const MAX_FRAME_PAYLOAD_LEN: usize = 32 * 1024 * 1024;
pub const DEFAULT_SNAPSHOT_CHUNK_LEN: usize = 256 * 1024;

#[derive(Debug, Error)]
pub enum FrameError {
    #[error("unsupported protocol version: {0}")]
    UnsupportedVersion(u8),
    #[error("unknown frame kind: 0x{0:02x}")]
    UnknownKind(u8),
    #[error("frame payload too large: {0} bytes")]
    PayloadTooLarge(usize),
    #[error("frame buffer truncated: expected {expected} bytes, got {actual}")]
    Truncated { expected: usize, actual: usize },
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
}

#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FrameKind {
    // Client -> Server
    RpcRequest = 0x01,
    PtyInput = 0x02,
    PtyResize = 0x03,
    SubscribeBlock = 0x04,
    UnsubscribeBlock = 0x05,
    Ping = 0x06,
    /// Bytes of a tunnel (`net.tunnel`), after its request was granted.
    TunnelUp = 0x07,

    // Server -> Client
    RpcResponse = 0x81,
    Event = 0x82,
    SnapshotBegin = 0x83,
    SnapshotChunk = 0x84,
    SnapshotReady = 0x85,
    PtyOutput = 0x86,
    BlockMeta = 0x87,
    Pong = 0x88,
    TunnelDown = 0x89,
}

impl FrameKind {
    pub fn from_u8(raw: u8) -> Result<Self, FrameError> {
        match raw {
            0x01 => Ok(Self::RpcRequest),
            0x02 => Ok(Self::PtyInput),
            0x03 => Ok(Self::PtyResize),
            0x04 => Ok(Self::SubscribeBlock),
            0x05 => Ok(Self::UnsubscribeBlock),
            0x06 => Ok(Self::Ping),
            0x07 => Ok(Self::TunnelUp),
            0x81 => Ok(Self::RpcResponse),
            0x82 => Ok(Self::Event),
            0x83 => Ok(Self::SnapshotBegin),
            0x84 => Ok(Self::SnapshotChunk),
            0x85 => Ok(Self::SnapshotReady),
            0x86 => Ok(Self::PtyOutput),
            0x87 => Ok(Self::BlockMeta),
            0x88 => Ok(Self::Pong),
            0x89 => Ok(Self::TunnelDown),
            other => Err(FrameError::UnknownKind(other)),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Frame {
    pub kind: FrameKind,
    pub flags: u16,
    pub stream_id: u32,
    pub payload: Bytes,
}

impl Frame {
    pub fn new(kind: FrameKind, stream_id: u32, payload: impl Into<Bytes>) -> Self {
        Self {
            kind,
            flags: 0,
            stream_id,
            payload: payload.into(),
        }
    }

    pub fn json<T: serde::Serialize>(
        kind: FrameKind,
        stream_id: u32,
        value: &T,
    ) -> Result<Self, serde_json::Error> {
        let bytes = serde_json::to_vec(value)?;
        Ok(Self::new(kind, stream_id, bytes))
    }

    /// Pack the payload of a `PtyOutput` frame once so it can be shared zero-copy across
    /// multiple subscribers via `Bytes::clone()`.
    pub fn pty_output_payload(seq: u64, data: &[u8]) -> Bytes {
        let mut buf = BytesMut::with_capacity(8 + data.len());
        buf.put_u64_le(seq);
        buf.put_slice(data);
        buf.freeze()
    }

    /// Pack a `PtyOutput` frame with leading 8-byte little-endian `seq` followed by raw PTY bytes.
    pub fn pty_output(stream_id: u32, seq: u64, data: &[u8]) -> Self {
        Self::new(
            FrameKind::PtyOutput,
            stream_id,
            Self::pty_output_payload(seq, data),
        )
    }

    /// Unpack a `PtyOutput` payload into `(seq, raw_bytes)`.
    pub fn unpack_pty_output(&self) -> Option<(u64, &[u8])> {
        if self.kind != FrameKind::PtyOutput || self.payload.len() < 8 {
            return None;
        }
        let seq = u64::from_le_bytes(self.payload[..8].try_into().ok()?);
        Some((seq, &self.payload[8..]))
    }

    pub fn encode(&self) -> Result<Bytes, FrameError> {
        if self.payload.len() > MAX_FRAME_PAYLOAD_LEN {
            return Err(FrameError::PayloadTooLarge(self.payload.len()));
        }
        let mut out = BytesMut::with_capacity(FRAME_HEADER_LEN + self.payload.len());
        out.put_u8(PROTOCOL_VERSION);
        out.put_u8(self.kind as u8);
        out.put_u16_le(self.flags);
        out.put_u32_le(self.stream_id);
        out.put_u32_le(self.payload.len() as u32);
        out.put_slice(&self.payload);
        Ok(out.freeze())
    }

    pub fn decode(raw: &[u8]) -> Result<Self, FrameError> {
        if raw.len() < FRAME_HEADER_LEN {
            return Err(FrameError::Truncated {
                expected: FRAME_HEADER_LEN,
                actual: raw.len(),
            });
        }
        let version = raw[0];
        if version != PROTOCOL_VERSION {
            return Err(FrameError::UnsupportedVersion(version));
        }
        let kind = FrameKind::from_u8(raw[1])?;
        let flags = u16::from_le_bytes([raw[2], raw[3]]);
        let stream_id = u32::from_le_bytes([raw[4], raw[5], raw[6], raw[7]]);
        let len = u32::from_le_bytes([raw[8], raw[9], raw[10], raw[11]]) as usize;
        if len > MAX_FRAME_PAYLOAD_LEN {
            return Err(FrameError::PayloadTooLarge(len));
        }
        let total = FRAME_HEADER_LEN + len;
        if raw.len() < total {
            return Err(FrameError::Truncated {
                expected: total,
                actual: raw.len(),
            });
        }
        Ok(Self {
            kind,
            flags,
            stream_id,
            payload: Bytes::copy_from_slice(&raw[FRAME_HEADER_LEN..total]),
        })
    }

    pub async fn write_to<W: AsyncWrite + Unpin>(&self, writer: &mut W) -> Result<(), FrameError> {
        let encoded = self.encode()?;
        writer.write_all(&encoded).await?;
        Ok(())
    }

    pub async fn read_from<R: AsyncRead + Unpin>(reader: &mut R) -> Result<Option<Self>, FrameError> {
        let mut header = [0u8; FRAME_HEADER_LEN];
        match reader.read_exact(&mut header).await {
            Ok(_) => {}
            Err(err) if err.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(None),
            Err(err) => return Err(FrameError::Io(err)),
        }
        let version = header[0];
        if version != PROTOCOL_VERSION {
            return Err(FrameError::UnsupportedVersion(version));
        }
        let kind = FrameKind::from_u8(header[1])?;
        let flags = u16::from_le_bytes([header[2], header[3]]);
        let stream_id = u32::from_le_bytes([header[4], header[5], header[6], header[7]]);
        let len = u32::from_le_bytes([header[8], header[9], header[10], header[11]]) as usize;
        if len > MAX_FRAME_PAYLOAD_LEN {
            return Err(FrameError::PayloadTooLarge(len));
        }
        let mut payload = vec![0u8; len];
        if len > 0 {
            reader.read_exact(&mut payload).await?;
        }
        Ok(Some(Self {
            kind,
            flags,
            stream_id,
            payload: Bytes::from(payload),
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_pty_output_frame() {
        let frame = Frame::pty_output(42, 987654321, b"\x1b[32mhello\x1b[0m\xff");
        let encoded = frame.encode().unwrap();
        let decoded = Frame::decode(&encoded).unwrap();
        assert_eq!(decoded.kind, FrameKind::PtyOutput);
        assert_eq!(decoded.stream_id, 42);
        let (seq, data) = decoded.unpack_pty_output().unwrap();
        assert_eq!(seq, 987654321);
        assert_eq!(data, b"\x1b[32mhello\x1b[0m\xff");
    }

    #[tokio::test]
    async fn async_stream_roundtrip() {
        let (mut tx, mut rx) = tokio::io::duplex(1024);
        let original = Frame::new(FrameKind::Ping, 7, b"ping-123".as_slice());
        original.write_to(&mut tx).await.unwrap();
        drop(tx);
        let read_back = Frame::read_from(&mut rx).await.unwrap().unwrap();
        assert_eq!(read_back, original);
        assert!(Frame::read_from(&mut rx).await.unwrap().is_none());
    }
}
