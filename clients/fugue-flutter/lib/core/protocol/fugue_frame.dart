import 'dart:convert';
import 'dart:typed_data';

/// Exact binary frame wire format matching `server/crates/fugue-protocol/src/frame.rs`.
///
/// Header (12 bytes, little-endian):
///   u8  protocol_version (= 1)
///   u8  kind             (FrameKind)
///   u16 flags            (= 0)
///   u32 stream_id
///   u32 payload_len
const int kFugueProtocolVersion = 1;
const int kFugueFrameHeaderLen = 12;
const int kFugueMaxPayloadLen = 32 * 1024 * 1024;

enum FrameKind {
  // Client -> Server
  rpcRequest(0x01),
  ptyInput(0x02),
  ptyResize(0x03),
  subscribeBlock(0x04),
  unsubscribeBlock(0x05),
  ping(0x06),

  // Server -> Client
  rpcResponse(0x81),
  event(0x82),
  snapshotBegin(0x83),
  snapshotChunk(0x84),
  snapshotReady(0x85),
  ptyOutput(0x86),
  blockMeta(0x87),
  pong(0x88);

  const FrameKind(this.code);
  final int code;

  static FrameKind? fromCode(int code) {
    for (final kind in FrameKind.values) {
      if (kind.code == code) return kind;
    }
    return null;
  }
}

class FugueFrameException implements Exception {
  FugueFrameException(this.message);
  final String message;

  @override
  String toString() => 'FugueFrameException: $message';
}

class PtyOutputChunk {
  const PtyOutputChunk({required this.seq, required this.data});
  final int seq;
  final Uint8List data;
}

class FugueFrame {
  const FugueFrame({
    required this.kind,
    required this.streamId,
    required this.payload,
    this.flags = 0,
  });

  final FrameKind kind;
  final int flags;
  final int streamId;
  final Uint8List payload;

  factory FugueFrame.json(FrameKind kind, int streamId, Object body) {
    final encoded = Uint8List.fromList(utf8.encode(jsonEncode(body)));
    return FugueFrame(kind: kind, streamId: streamId, payload: encoded);
  }

  /// Packs a PtyOutput frame with an 8-byte little-endian sequence number prefix.
  factory FugueFrame.ptyOutput(int streamId, int seq, Uint8List data) {
    final out = Uint8List(8 + data.length);
    final bd = ByteData.sublistView(out);
    bd.setUint64(0, seq, Endian.little);
    out.setRange(8, out.length, data);
    return FugueFrame(kind: FrameKind.ptyOutput, streamId: streamId, payload: out);
  }

  /// Unpacks a PtyOutput frame payload into `(seq, rawBytes)`.
  PtyOutputChunk? unpackPtyOutput() {
    if (kind != FrameKind.ptyOutput || payload.length < 8) return null;
    final bd = ByteData.sublistView(payload);
    final seq = bd.getUint64(0, Endian.little);
    return PtyOutputChunk(seq: seq, data: Uint8List.sublistView(payload, 8));
  }

  Uint8List encode() {
    if (payload.length > kFugueMaxPayloadLen) {
      throw FugueFrameException('Payload too large: ${payload.length}');
    }
    final out = Uint8List(kFugueFrameHeaderLen + payload.length);
    final bd = ByteData.sublistView(out);
    bd.setUint8(0, kFugueProtocolVersion);
    bd.setUint8(1, kind.code);
    bd.setUint16(2, flags, Endian.little);
    bd.setUint32(4, streamId, Endian.little);
    bd.setUint32(8, payload.length, Endian.little);
    out.setRange(kFugueFrameHeaderLen, out.length, payload);
    return out;
  }

  static FugueFrame decode(Uint8List raw) {
    if (raw.length < kFugueFrameHeaderLen) {
      throw FugueFrameException(
        'Truncated frame header: expected $kFugueFrameHeaderLen, got ${raw.length}',
      );
    }
    final bd = ByteData.sublistView(raw);
    final version = bd.getUint8(0);
    if (version != kFugueProtocolVersion) {
      throw FugueFrameException('Unsupported protocol version: $version');
    }
    final kindCode = bd.getUint8(1);
    final kind = FrameKind.fromCode(kindCode);
    if (kind == null) {
      throw FugueFrameException('Unknown frame kind: 0x${kindCode.toRadixString(16)}');
    }
    final flags = bd.getUint16(2, Endian.little);
    final streamId = bd.getUint32(4, Endian.little);
    final len = bd.getUint32(8, Endian.little);
    if (len > kFugueMaxPayloadLen) {
      throw FugueFrameException('Payload too large: $len');
    }
    final total = kFugueFrameHeaderLen + len;
    if (raw.length < total) {
      throw FugueFrameException('Truncated frame payload: expected $total, got ${raw.length}');
    }
    final payload = Uint8List.fromList(
      Uint8List.sublistView(raw, kFugueFrameHeaderLen, total),
    );
    return FugueFrame(kind: kind, flags: flags, streamId: streamId, payload: payload);
  }
}
