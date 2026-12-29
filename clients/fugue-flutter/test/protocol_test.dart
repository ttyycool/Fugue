import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fugue_mobile/core/protocol/fugue_frame.dart';
import 'package:fugue_mobile/core/protocol/fugue_models.dart';

void main() {
  group('FugueFrame binary wire format', () {
    test('roundtrips json RpcRequest frame with 12-byte little-endian header', () {
      final frame = FugueFrame.json(FrameKind.rpcRequest, 7, {
        'id': '1',
        'method': 'server.state',
        'params': {},
      });
      final encoded = frame.encode();
      expect(encoded[0], kFugueProtocolVersion);
      expect(encoded[1], FrameKind.rpcRequest.code);
      expect(encoded.length, kFugueFrameHeaderLen + frame.payload.length);

      final decoded = FugueFrame.decode(encoded);
      expect(decoded.kind, FrameKind.rpcRequest);
      expect(decoded.streamId, 7);
      expect(jsonDecode(utf8.decode(decoded.payload))['method'], 'server.state');
    });

    test('roundtrips PtyOutput with 8-byte little-endian sequence number', () {
      final rawBytes = Uint8List.fromList(utf8.encode('\x1b[32mhello\x1b[0m'));
      final frame = FugueFrame.ptyOutput(42, 987654321, rawBytes);
      final decoded = FugueFrame.decode(frame.encode());

      expect(decoded.kind, FrameKind.ptyOutput);
      expect(decoded.streamId, 42);

      final unpacked = decoded.unpackPtyOutput();
      expect(unpacked, isNotNull);
      expect(unpacked!.seq, 987654321);
      expect(utf8.decode(unpacked.data), '\x1b[32mhello\x1b[0m');
    });

    test('rejects unsupported version and truncated buffers', () {
      final badVer = Uint8List(12)..[0] = 99;
      expect(() => FugueFrame.decode(badVer), throwsA(isA<FugueFrameException>()));
      expect(() => FugueFrame.decode(Uint8List(4)), throwsA(isA<FugueFrameException>()));
    });
  });

  group('normalizeServerInput', () {
    test('extracts base URL and token from desktop pairing URL', () {
      final res = normalizeServerInput(
        'http://192.0.2.22:17777/mobile?token=abc123',
        '',
      );
      expect(res.baseUrl, 'http://192.0.2.22:17777');
      expect(res.token, 'abc123');
    });

    test('accepts bare host:port and ws:// schemes', () {
      final bare = normalizeServerInput('192.0.2.22:17777', 'tok');
      expect(bare.baseUrl, 'http://192.0.2.22:17777');
      expect(bare.token, 'tok');

      final wss = normalizeServerInput('wss://fugue.example.com:8443/v1/ws', 't2');
      expect(wss.baseUrl, 'https://fugue.example.com:8443');
      expect(wss.token, 't2');
    });

    test('manual token overrides URL token', () {
      final res = normalizeServerInput(
        'http://10.0.0.1:17777/mobile?token=old',
        'override',
      );
      expect(res.token, 'override');
    });
  });
}
