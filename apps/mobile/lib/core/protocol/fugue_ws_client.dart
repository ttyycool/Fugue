import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'fugue_frame.dart';
import 'fugue_models.dart';

/// Abstract transport interface so `FugueController` can be unit-tested with
/// mock transports and swapped later (e.g., native SSH tunnel or Rust FFI).
abstract class FugueTransport {
  String get serverUrl;
  String get label;
  bool get isConnected;

  Stream<ServerEvent> get events;
  Stream<BlockMetaUpdate> get blockMetaUpdates;
  Stream<void> get onDisconnected;

  Future<Map<String, dynamic>> connect({Duration timeout});
  Future<dynamic> rpc(String method, [Map<String, dynamic> params]);
  Future<ServerStateSnapshot> fetchState();
  Future<String> captureBlockVt(String blockId);

  int subscribeBlock(
    String blockId, {
    required void Function(String vtSnapshot) onSnapshot,
    required void Function(String outputChunk) onOutput,
  });
  void unsubscribeBlock(String blockId, int streamId);
  void sendPtyInput(int streamId, String data);
  void sendPtyResize(String blockId, int cols, int rows);
  Future<void> close();
}

class _BlockStreamHandlers {
  _BlockStreamHandlers({
    required this.blockId,
    required this.onSnapshot,
    required this.onOutput,
  });

  final String blockId;
  final void Function(String vtSnapshot) onSnapshot;
  final void Function(String outputChunk) onOutput;
  final BytesBuilder snapshotBuilder = BytesBuilder(copy: false);
  bool receivingSnapshot = false;
}

/// Live WebSocket transport speaking Fugue's 12-byte framed binary protocol over `/v1/ws`.
class FugueWsClient implements FugueTransport {
  FugueWsClient({
    required String httpUrl,
    required this.token,
    String? label,
    this.bypassSystemProxy = false,
  })  : serverUrl = httpUrl.replaceFirst(RegExp(r'/+$'), ''),
        label = (label != null && label.trim().isNotEmpty)
            ? label.trim()
            : httpUrl
                .replaceFirst(RegExp(r'^https?://'), '')
                .replaceFirst(RegExp(r'/+$'), '');

  @override
  final String serverUrl;

  final String token;

  @override
  final String label;

  final bool bypassSystemProxy;

  WebSocket? _ws;
  StreamSubscription<dynamic>? _sub;
  Timer? _pingTimer;
  bool _connected = false;
  int _nextRpcId = 1;
  int _nextStreamId = 1;

  final Map<String, Completer<dynamic>> _pendingRpc = {};
  final Map<int, _BlockStreamHandlers> _streams = {};

  final _eventsController = StreamController<ServerEvent>.broadcast();
  final _metaController = StreamController<BlockMetaUpdate>.broadcast();
  final _disconnectController = StreamController<void>.broadcast();

  @override
  bool get isConnected => _connected;

  @override
  Stream<ServerEvent> get events => _eventsController.stream;

  @override
  Stream<BlockMetaUpdate> get blockMetaUpdates => _metaController.stream;

  @override
  Stream<void> get onDisconnected => _disconnectController.stream;

  Uri buildWsUri() {
    final wsBase = serverUrl
        .replaceFirst(RegExp(r'^http://', caseSensitive: false), 'ws://')
        .replaceFirst(RegExp(r'^https://', caseSensitive: false), 'wss://');
    final pathBase = wsBase.endsWith('/v1/ws') ? wsBase : '$wsBase/v1/ws';
    final uri = Uri.parse(pathBase);
    if (token.trim().isEmpty) return uri;
    final qp = Map<String, String>.from(uri.queryParameters);
    qp['token'] = token.trim();
    return uri.replace(queryParameters: qp);
  }

  @override
  Future<Map<String, dynamic>> connect({
    Duration timeout = const Duration(seconds: 7),
  }) async {
    final wsUri = buildWsUri();
    final httpClient = HttpClient()..connectionTimeout = timeout;
    if (bypassSystemProxy) {
      httpClient.findProxy = (_) => 'DIRECT';
    }
    final headers = <String, dynamic>{};
    if (token.trim().isNotEmpty) {
      headers['Authorization'] = 'Bearer ${token.trim()}';
    }

    try {
      _ws = await WebSocket.connect(
        wsUri.toString(),
        headers: headers,
        customClient: httpClient,
      ).timeout(timeout);
    } on TimeoutException {
      httpClient.close(force: true);
      throw Exception('连接超时，请确认设备与服务器网络互通且端口可达');
    } catch (e) {
      httpClient.close(force: true);
      throw Exception('WebSocket 连接失败：$e');
    }

    _connected = true;
    _sub = _ws!.listen(
      _onMessage,
      onDone: _handleClosed,
      onError: (_) => _handleClosed(),
      cancelOnError: true,
    );

    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(const Duration(seconds: 25), (_) {
      if (_connected) {
        _sendFrame(FugueFrame(
          kind: FrameKind.ping,
          streamId: 0,
          payload: Uint8List(0),
        ));
      }
    });

    try {
      final info = await rpc('server.info', const {});
      if (info is Map<String, dynamic>) return info;
      return const <String, dynamic>{};
    } catch (e) {
      await close();
      rethrow;
    }
  }

  void _onMessage(dynamic raw) {
    Uint8List bytes;
    if (raw is Uint8List) {
      bytes = raw;
    } else if (raw is List<int>) {
      bytes = Uint8List.fromList(raw);
    } else {
      return;
    }

    FugueFrame frame;
    try {
      frame = FugueFrame.decode(bytes);
    } catch (_) {
      return;
    }

    switch (frame.kind) {
      case FrameKind.rpcResponse:
        _handleRpcResponse(frame);
        break;
      case FrameKind.event:
        try {
          final map = jsonDecode(utf8.decode(frame.payload, allowMalformed: true));
          if (map is Map<String, dynamic>) {
            _eventsController.add(ServerEvent.fromJson(map));
          }
        } catch (_) {}
        break;
      case FrameKind.snapshotBegin:
        final handler = _streams[frame.streamId];
        if (handler != null) {
          handler.snapshotBuilder.clear();
          handler.receivingSnapshot = true;
        }
        break;
      case FrameKind.snapshotChunk:
        final handler = _streams[frame.streamId];
        if (handler != null && handler.receivingSnapshot) {
          handler.snapshotBuilder.add(frame.payload);
        }
        break;
      case FrameKind.snapshotReady:
        final handler = _streams[frame.streamId];
        if (handler != null && handler.receivingSnapshot) {
          handler.receivingSnapshot = false;
          final rawSnap = handler.snapshotBuilder.takeBytes();
          if (rawSnap.isNotEmpty) {
            handler.onSnapshot(utf8.decode(rawSnap, allowMalformed: true));
          }
        }
        break;
      case FrameKind.ptyOutput:
        final handler = _streams[frame.streamId];
        if (handler != null) {
          final unpacked = frame.unpackPtyOutput();
          final payloadBytes = unpacked?.data ?? frame.payload;
          handler.onOutput(utf8.decode(payloadBytes, allowMalformed: true));
        }
        break;
      case FrameKind.blockMeta:
        try {
          final map = jsonDecode(utf8.decode(frame.payload, allowMalformed: true));
          if (map is Map<String, dynamic>) {
            _metaController.add(BlockMetaUpdate.fromJson(map));
          }
        } catch (_) {}
        break;
      case FrameKind.pong:
      default:
        break;
    }
  }

  void _handleRpcResponse(FugueFrame frame) {
    try {
      final decoded = jsonDecode(utf8.decode(frame.payload, allowMalformed: true));
      if (decoded is! Map<String, dynamic>) return;
      final id = decoded['id']?.toString() ?? '';
      final waiter = _pendingRpc.remove(id);
      if (waiter == null || waiter.isCompleted) return;
      if (decoded['ok'] == true) {
        waiter.complete(decoded['result']);
      } else {
        waiter.completeError(
          Exception((decoded['error'] ?? 'RPC 请求失败').toString()),
        );
      }
    } catch (_) {}
  }

  void _handleClosed() {
    final wasConnected = _connected;
    _connected = false;
    _pingTimer?.cancel();
    _pingTimer = null;
    for (final c in _pendingRpc.values) {
      if (!c.isCompleted) {
        c.completeError(Exception('服务器连接已断开'));
      }
    }
    _pendingRpc.clear();
    if (wasConnected && !_disconnectController.isClosed) {
      _disconnectController.add(null);
    }
  }

  void _sendFrame(FugueFrame frame) {
    final ws = _ws;
    if (ws == null || !_connected) return;
    ws.add(frame.encode());
  }

  @override
  Future<dynamic> rpc(
    String method, [
    Map<String, dynamic> params = const {},
  ]) async {
    if (!_connected || _ws == null) {
      throw Exception('未连接到服务器');
    }
    final id = '${_nextRpcId++}';
    final completer = Completer<dynamic>();
    _pendingRpc[id] = completer;
    _sendFrame(
      FugueFrame.json(FrameKind.rpcRequest, 0, {
        'id': id,
        'method': method,
        'params': params,
      }),
    );
    return completer.future.timeout(
      const Duration(seconds: 8),
      onTimeout: () {
        _pendingRpc.remove(id);
        throw TimeoutException('RPC $method 超时');
      },
    );
  }

  @override
  Future<ServerStateSnapshot> fetchState() async {
    final raw = await rpc('server.state', const {});
    if (raw is Map<String, dynamic>) {
      return ServerStateSnapshot.fromJson(raw);
    }
    return const ServerStateSnapshot(sessions: []);
  }

  @override
  Future<String> captureBlockVt(String blockId) async {
    final raw = await rpc('block.capture', {
      'block_id': blockId,
      'format': 'vt',
    });
    if (raw is Map<String, dynamic>) {
      return (raw['output'] ?? raw['content'] ?? raw['text'] ?? '') as String;
    }
    return '';
  }

  @override
  int subscribeBlock(
    String blockId, {
    required void Function(String vtSnapshot) onSnapshot,
    required void Function(String outputChunk) onOutput,
  }) {
    final streamId = _nextStreamId++;
    _streams[streamId] = _BlockStreamHandlers(
      blockId: blockId,
      onSnapshot: onSnapshot,
      onOutput: onOutput,
    );
    _sendFrame(
      FugueFrame.json(FrameKind.subscribeBlock, streamId, {
        'block_id': blockId,
        'stream_id': streamId,
        'format': 'vt',
      }),
    );
    return streamId;
  }

  @override
  void unsubscribeBlock(String blockId, int streamId) {
    _streams.remove(streamId);
    _sendFrame(
      FugueFrame.json(FrameKind.unsubscribeBlock, streamId, {
        'block_id': blockId,
        'stream_id': streamId,
      }),
    );
  }

  @override
  void sendPtyInput(int streamId, String data) {
    if (!_connected || streamId <= 0 || data.isEmpty) return;
    _sendFrame(
      FugueFrame(
        kind: FrameKind.ptyInput,
        streamId: streamId,
        payload: Uint8List.fromList(utf8.encode(data)),
      ),
    );
  }

  @override
  void sendPtyResize(String blockId, int cols, int rows) {
    if (!_connected || cols <= 0 || rows <= 0) return;
    _sendFrame(
      FugueFrame.json(FrameKind.ptyResize, 0, {
        'block_id': blockId,
        'cols': cols,
        'rows': rows,
        'cell_width': 9,
        'cell_height': 20,
      }),
    );
  }

  @override
  Future<void> close() async {
    _connected = false;
    _pingTimer?.cancel();
    _pingTimer = null;
    _streams.clear();
    await _sub?.cancel();
    _sub = null;
    try {
      await _ws?.close();
    } catch (_) {}
    _ws = null;
    for (final c in _pendingRpc.values) {
      if (!c.isCompleted) {
        c.completeError(Exception('连接已关闭'));
      }
    }
    _pendingRpc.clear();
  }
}
