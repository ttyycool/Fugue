import 'dart:async';

import 'package:flutter/foundation.dart';

import '../protocol/fugue_models.dart';
import '../protocol/fugue_ws_client.dart';
import '../storage/preferences_store.dart';
import '../terminal/ansi_parser.dart';
import '../terminal/reader_parser.dart';
import 'demo_data.dart';

enum ConnectionMode { demo, connecting, live, offline }

enum ViewportMode { terminal, reader }

typedef TransportFactory = FugueTransport Function({
  required String httpUrl,
  required String token,
  String? label,
});

/// Single source of truth for Fugue Mobile state & actions.
///
/// Contains ZERO widget imports so any future UI refactor (layout, animations,
/// sheets, iPad split view, etc.) reuses this controller cleanly without
/// touching protocol, storage, or terminal logic.
class FugueController extends ChangeNotifier {
  FugueController({
    PreferencesStore? store,
    TransportFactory? transportFactory,
  })  : _store = store ?? InMemoryPreferencesStore(),
        _transportFactory = transportFactory ?? _defaultTransportFactory {
    loadDemoMode(notify: false);
  }

  static FugueTransport _defaultTransportFactory({
    required String httpUrl,
    required String token,
    String? label,
  }) {
    return FugueWsClient(httpUrl: httpUrl, token: token, label: label);
  }

  final PreferencesStore _store;
  final TransportFactory _transportFactory;

  ConnectionMode _mode = ConnectionMode.demo;
  ViewportMode _viewportMode = ViewportMode.terminal;
  bool _isDarkMode = true;
  double _fontSize = 13.0;
  bool _wrapLines = true;
  bool _rawKeyMode = false;

  String _serverName = 'Devbox · 192.0.2.22';
  String _serverUrl = '';
  String _serverToken = '';
  String? _connectError;
  String? _toastMessage;
  Timer? _toastTimer;

  List<SavedHost> _savedHosts = const [];
  List<SessionSnapshot> _sessions = const [];
  String? _activeSessionId;
  String? _activeWindowId;
  final Map<String, String> _buffers = {};
  final Set<String> _unreadWindowIds = {};

  FugueTransport? _transport;
  StreamSubscription<ServerEvent>? _eventSub;
  StreamSubscription<BlockMetaUpdate>? _metaSub;
  StreamSubscription<void>? _disconnectSub;
  String? _subscribedBlockId;
  int? _subscribedStreamId;

  // --- Read-only getters for UI ---
  ConnectionMode get mode => _mode;
  ViewportMode get viewportMode => _viewportMode;
  bool get isDarkMode => _isDarkMode;
  double get fontSize => _fontSize;
  bool get wrapLines => _wrapLines;
  bool get rawKeyMode => _rawKeyMode;
  String get serverName => _serverName;
  String get serverUrl => _serverUrl;
  String get serverToken => _serverToken;
  String? get connectError => _connectError;
  String? get toastMessage => _toastMessage;
  List<SavedHost> get savedHosts => _savedHosts;
  List<SessionSnapshot> get sessions => _sessions;
  Set<String> get unreadWindowIds => Set.unmodifiable(_unreadWindowIds);

  SessionSnapshot? get activeSession {
    if (_sessions.isEmpty) return null;
    for (final s in _sessions) {
      if (s.sessionId == _activeSessionId) return s;
    }
    return _sessions.first;
  }

  WindowSnapshot? get activeWindow {
    final s = activeSession;
    if (s == null || s.windows.isEmpty) return null;
    for (final w in s.windows) {
      if (w.windowId == _activeWindowId) return w;
    }
    if (s.activeWindowId != null) {
      for (final w in s.windows) {
        if (w.windowId == s.activeWindowId) return w;
      }
    }
    return s.windows.first;
  }

  BlockSnapshot? get activeBlock => activeWindow?.focusedBlock;

  String get activeBuffer {
    final blk = activeBlock;
    if (blk == null) return '';
    return _buffers[blk.blockId] ?? '';
  }

  String get activePlainText => AnsiParser.stripAllAnsi(activeBuffer);

  String? get activeApprovalPrompt =>
      ReaderParser.detectApprovalPrompt(activeBuffer);

  String get hostSubtitle {
    switch (_mode) {
      case ConnectionMode.live:
        return '已连接 · $_serverName';
      case ConnectionMode.connecting:
        return '正在连接 · $_serverName';
      case ConnectionMode.offline:
        return '连接已断开 · $_serverName';
      case ConnectionMode.demo:
        return '演示模式 · $_serverName';
    }
  }

  // --- Initialization & Preferences ---
  Future<void> init() async {
    _isDarkMode = await _store.readDarkMode(fallback: true);
    _fontSize = (await _store.readFontSize(fallback: 13.0)).clamp(10.0, 20.0);
    _wrapLines = await _store.readWrapLines(fallback: true);
    _savedHosts = await _store.readSavedHosts();
    notifyListeners();
  }

  Future<void> setDarkMode(bool dark) async {
    if (_isDarkMode == dark) return;
    _isDarkMode = dark;
    notifyListeners();
    await _store.writeDarkMode(dark);
  }

  Future<void> setFontSize(double size) async {
    final clamped = size.clamp(10.0, 20.0);
    if (_fontSize == clamped) return;
    _fontSize = clamped;
    notifyListeners();
    await _store.writeFontSize(clamped);
  }

  Future<void> setWrapLines(bool wrap) async {
    if (_wrapLines == wrap) return;
    _wrapLines = wrap;
    notifyListeners();
    await _store.writeWrapLines(wrap);
  }

  void setViewportMode(ViewportMode mode) {
    if (_viewportMode == mode) return;
    _viewportMode = mode;
    notifyListeners();
  }

  void toggleRawKeyMode() {
    _rawKeyMode = !_rawKeyMode;
    showToast(
      _rawKeyMode
          ? '已开启键盘直通（字符实时发往终端）'
          : '已切回消息缓冲模式（适合中文输入）',
    );
    notifyListeners();
  }

  void showToast(String message) {
    _toastMessage = message;
    _toastTimer?.cancel();
    _toastTimer = Timer(const Duration(milliseconds: 2200), () {
      _toastMessage = null;
      notifyListeners();
    });
    notifyListeners();
  }

  // --- Demo Mode ---
  void loadDemoMode({bool notify = true}) {
    _teardownTransport();
    final demo = buildDemoDataset();
    _mode = ConnectionMode.demo;
    _serverName = 'Devbox · 192.0.2.22';
    _serverUrl = '';
    _serverToken = '';
    _connectError = null;
    _sessions = demo.sessions;
    _buffers
      ..clear()
      ..addAll(demo.buffers);
    _unreadWindowIds.clear();
    _activeSessionId = _sessions.first.sessionId;
    _activeWindowId = _sessions.first.windows.first.windowId;
    if (notify) notifyListeners();
  }

  // --- Live Server Connection ---
  Future<bool> connectServer({
    required String rawUrl,
    required String token,
    String name = '',
  }) async {
    _connectError = null;
    NormalizedServerInput norm;
    try {
      norm = normalizeServerInput(rawUrl, token);
    } on FormatException catch (e) {
      _connectError = e.message;
      notifyListeners();
      return false;
    }

    _teardownTransport();
    _mode = ConnectionMode.connecting;
    _serverUrl = norm.baseUrl;
    _serverToken = norm.token;
    _serverName = name.trim().isNotEmpty
        ? name.trim()
        : norm.baseUrl.replaceFirst(RegExp(r'^https?://'), '');
    notifyListeners();

    final transport = _transportFactory(
      httpUrl: norm.baseUrl,
      token: norm.token,
      label: _serverName,
    );

    try {
      await transport.connect();
      _transport = transport;
      _mode = ConnectionMode.live;
      _wireTransportStreams(transport);

      final host = SavedHost(
        url: norm.baseUrl,
        token: norm.token,
        name: _serverName,
      );
      await _rememberHost(host);

      await refreshLiveState();
      showToast('已连上 $_serverName');
      return true;
    } catch (e) {
      await transport.close();
      _mode = _sessions.isEmpty ? ConnectionMode.offline : ConnectionMode.demo;
      _connectError = e.toString().replaceFirst('Exception: ', '');
      notifyListeners();
      return false;
    }
  }

  Future<void> _rememberHost(SavedHost host) async {
    final next = [
      host,
      ..._savedHosts.where((h) => h.url != host.url),
    ];
    _savedHosts = next.take(8).toList(growable: false);
    await _store.writeSavedHosts(_savedHosts);
  }

  Future<void> removeSavedHost(String url) async {
    _savedHosts = _savedHosts.where((h) => h.url != url).toList(growable: false);
    await _store.writeSavedHosts(_savedHosts);
    notifyListeners();
  }

  void _wireTransportStreams(FugueTransport transport) {
    _eventSub = transport.events.listen((ev) {
      if (ev.event.startsWith('session.') ||
          ev.event.startsWith('window.') ||
          ev.event.startsWith('block.')) {
        unawaited(refreshLiveState());
      }
    });
    _metaSub = transport.blockMetaUpdates.listen((meta) {
      _applyBlockMeta(meta);
    });
    _disconnectSub = transport.onDisconnected.listen((_) {
      _mode = ConnectionMode.offline;
      showToast('与 $_serverName 的连接已断开');
      notifyListeners();
    });
  }

  void _applyBlockMeta(BlockMetaUpdate meta) {
    var changed = false;
    _sessions = _sessions.map((s) {
      final nextWindows = s.windows.map((w) {
        final nextBlocks = w.blocks.map((b) {
          if (b.blockId != meta.blockId) return b;
          changed = true;
          return b.copyWith(
            title: meta.title,
            label: meta.label,
            programName: meta.programName,
            cwd: meta.cwd,
            exited: meta.exited,
          );
        }).toList(growable: false);
        return w.copyWith(blocks: nextBlocks);
      }).toList(growable: false);
      return s.copyWith(windows: nextWindows);
    }).toList(growable: false);
    if (changed) notifyListeners();
  }

  Future<void> refreshLiveState({
    String? preferSessionId,
    String? preferWindowId,
  }) async {
    final transport = _transport;
    if (_mode != ConnectionMode.live || transport == null) return;
    try {
      final snap = await transport.fetchState();
      _sessions = snap.sessions;
      if (_sessions.isEmpty) {
        _activeSessionId = null;
        _activeWindowId = null;
        notifyListeners();
        return;
      }

      final targetSession = _sessions.firstWhere(
        (s) => s.sessionId == (preferSessionId ?? _activeSessionId),
        orElse: () => _sessions.first,
      );
      _activeSessionId = targetSession.sessionId;

      if (targetSession.windows.isNotEmpty) {
        final wantedWin = preferWindowId ?? _activeWindowId ?? targetSession.activeWindowId;
        final targetWin = targetSession.windows.firstWhere(
          (w) => w.windowId == wantedWin,
          orElse: () => targetSession.windows.first,
        );
        _activeWindowId = targetWin.windowId;
      } else {
        _activeWindowId = null;
      }

      notifyListeners();
      await _syncActiveBlockSubscription();
    } catch (e) {
      showToast('同步状态失败：$e');
    }
  }

  Future<void> selectWindow(String sessionId, String windowId) async {
    _activeSessionId = sessionId;
    _activeWindowId = windowId;
    _unreadWindowIds.remove(windowId);
    notifyListeners();
    if (_mode == ConnectionMode.live) {
      await _syncActiveBlockSubscription();
    }
  }

  Future<void> stepTab(int delta) async {
    final s = activeSession;
    if (s == null || s.windows.length < 2) return;
    final idx = s.windows.indexWhere((w) => w.windowId == activeWindow?.windowId);
    final currentIdx = idx < 0 ? 0 : idx;
    final nextIdx = (currentIdx + delta) % s.windows.length;
    final resolvedIdx = nextIdx < 0 ? nextIdx + s.windows.length : nextIdx;
    await selectWindow(s.sessionId, s.windows[resolvedIdx].windowId);
  }

  Future<void> _syncActiveBlockSubscription() async {
    final transport = _transport;
    final blk = activeBlock;
    if (_mode != ConnectionMode.live || transport == null || blk == null) return;

    if (_subscribedBlockId == blk.blockId && _subscribedStreamId != null) {
      return;
    }

    if (_subscribedBlockId != null && _subscribedStreamId != null) {
      transport.unsubscribeBlock(_subscribedBlockId!, _subscribedStreamId!);
    }

    final blockId = blk.blockId;
    _subscribedBlockId = blockId;
    _subscribedStreamId = transport.subscribeBlock(
      blockId,
      onSnapshot: (vt) {
        _buffers[blockId] = vt;
        notifyListeners();
      },
      onOutput: (chunk) {
        final prev = _buffers[blockId] ?? '';
        var next = prev + chunk;
        if (next.length > 160000) {
          next = next.substring(next.length - 120000);
        }
        _buffers[blockId] = next;
        notifyListeners();
      },
    );

    // Also pull an immediate VT capture as fallback if the stream snapshot is empty.
    if ((_buffers[blockId] ?? '').isEmpty) {
      try {
        final captured = await transport.captureBlockVt(blockId);
        if (captured.isNotEmpty && (_buffers[blockId] ?? '').isEmpty) {
          _buffers[blockId] = captured;
          notifyListeners();
        }
      } catch (_) {}
    }
  }

  void notifyTerminalViewportSize(int cols, int rows) {
    final transport = _transport;
    final blk = activeBlock;
    if (_mode != ConnectionMode.live || transport == null || blk == null) return;
    transport.sendPtyResize(blk.blockId, cols.clamp(30, 220), rows.clamp(12, 80));
  }

  // --- Session & Window Mutations ---
  Future<void> createNewSession() async {
    if (_mode == ConnectionMode.live && _transport != null) {
      try {
        final res = await _transport!.rpc('session.create', {
          'label': 'mobile-${_sessions.length + 1}',
        });
        final newSessId = (res is Map<String, dynamic>)
            ? res['session_id'] as String?
            : null;
        await refreshLiveState(preferSessionId: newSessId);
        showToast('已新建远端会话');
      } catch (e) {
        showToast('新建会话失败：$e');
      }
      return;
    }

    final idx = _sessions.length + 1;
    final sid = 'demo-sess-$idx';
    final wid = 'demo-win-${DateTime.now().millisecondsSinceEpoch}';
    final bid = 'demo-blk-${DateTime.now().millisecondsSinceEpoch}';
    final session = SessionSnapshot(
      sessionId: sid,
      label: 'mobile-$idx',
      cwd: '/data00/home/devbox.qa',
      activeWindowId: wid,
      windows: [
        WindowSnapshot(
          windowId: wid,
          sessionId: sid,
          label: 'bash',
          focusedBlockId: bid,
          blocks: [
            BlockSnapshot(
              blockId: bid,
              windowId: wid,
              sessionId: sid,
              title: 'bash',
              programName: 'bash',
              cwd: '/data00/home/devbox.qa',
            ),
          ],
        ),
      ],
    );
    _sessions = [..._sessions, session];
    _buffers[bid] =
        '\x1b[1;32mdevbox.qa@sample-host\x1b[0m:\x1b[1;34m~\x1b[0m\$ ';
    await selectWindow(sid, wid);
    showToast('已创建演示会话');
  }

  Future<void> createNewTab() async {
    final s = activeSession;
    if (s == null) return;
    if (_mode == ConnectionMode.live && _transport != null) {
      try {
        final res = await _transport!.rpc('window.new', {
          'session_id': s.sessionId,
        });
        final newWinId = (res is Map<String, dynamic>)
            ? res['window_id'] as String?
            : null;
        await refreshLiveState(
          preferSessionId: s.sessionId,
          preferWindowId: newWinId,
        );
        showToast('已新建标签页');
      } catch (e) {
        showToast('新建标签页失败：$e');
      }
      return;
    }

    final wid = 'demo-win-${DateTime.now().millisecondsSinceEpoch}';
    final bid = 'demo-blk-${DateTime.now().millisecondsSinceEpoch}';
    final nextWin = WindowSnapshot(
      windowId: wid,
      sessionId: s.sessionId,
      label: 'shell-${s.windows.length + 1}',
      focusedBlockId: bid,
      blocks: [
        BlockSnapshot(
          blockId: bid,
          windowId: wid,
          sessionId: s.sessionId,
          title: 'shell-${s.windows.length + 1}',
          programName: 'bash',
          cwd: s.cwd,
        ),
      ],
    );
    _sessions = _sessions
        .map((x) => x.sessionId == s.sessionId
            ? x.copyWith(windows: [...x.windows, nextWin])
            : x)
        .toList(growable: false);
    _buffers[bid] =
        '\x1b[1;32mdevbox.qa@sample-host\x1b[0m:\x1b[1;34m~\x1b[0m\$ ';
    await selectWindow(s.sessionId, wid);
    showToast('已新建标签页');
  }

  Future<void> closeActiveTab() async {
    final s = activeSession;
    final w = activeWindow;
    if (s == null || w == null) return;
    if (s.windows.length <= 1) {
      showToast('这是该会话最后一个标签页');
      return;
    }

    if (_mode == ConnectionMode.live && _transport != null) {
      try {
        await _transport!.rpc('window.close', {'window_id': w.windowId});
        await refreshLiveState(preferSessionId: s.sessionId);
        showToast('已关闭标签页');
      } catch (e) {
        showToast('关闭失败：$e');
      }
      return;
    }

    final remaining = s.windows.where((x) => x.windowId != w.windowId).toList();
    _sessions = _sessions
        .map((x) => x.sessionId == s.sessionId ? x.copyWith(windows: remaining) : x)
        .toList(growable: false);
    await selectWindow(s.sessionId, remaining.first.windowId);
    showToast('已关闭标签页');
  }

  // --- Sending Input to Active PTY ---
  void sendInput(String data) {
    final blk = activeBlock;
    if (blk == null || data.isEmpty) return;

    if (_mode == ConnectionMode.live && _transport != null) {
      if (_subscribedStreamId != null && _subscribedBlockId == blk.blockId) {
        _transport!.sendPtyInput(_subscribedStreamId!, data);
      } else {
        unawaited(_transport!.rpc('block.write', {
          'block_id': blk.blockId,
          'data': data,
        }));
      }
      return;
    }

    _handleDemoInput(blk, data);
  }

  void _handleDemoInput(BlockSnapshot blk, String data) {
    final current = _buffers[blk.blockId] ?? '';
    if (data == '\x03') {
      _buffers[blk.blockId] = '$current^C\n\x1b[1;32mdevbox.qa@sample-host\x1b[0m:\x1b[1;34m~\x1b[0m\$ ';
      notifyListeners();
      return;
    }
    final cmd = data.replaceAll('\r', '').trim();
    if (cmd.isEmpty) {
      _buffers[blk.blockId] = '$current\n';
      notifyListeners();
      return;
    }
    if (cmd == 'clear') {
      _buffers[blk.blockId] =
          '\x1b[1;32mdevbox.qa@sample-host\x1b[0m:\x1b[1;34m~\x1b[0m\$ ';
      notifyListeners();
      return;
    }

    if (blk.programName == 'agy') {
      _buffers[blk.blockId] =
          '$current\n\n\x1b[1;34m> $cmd\x1b[0m\n'
          '\x1b[32m●\x1b[0m Ran (simulated demo reply)\n'
          '  收到你的消息「$cmd」（当前为离线演示模式，点左上角胶囊即可连接真机 Fugue Server）。\n';
    } else {
      _buffers[blk.blockId] =
          '$current$cmd\n'
          '[demo] executed: $cmd\n'
          '\x1b[1;32mdevbox.qa@sample-host\x1b[0m:\x1b[1;34m~\x1b[0m\$ ';
    }
    notifyListeners();
  }

  void _teardownTransport() {
    _eventSub?.cancel();
    _eventSub = null;
    _metaSub?.cancel();
    _metaSub = null;
    _disconnectSub?.cancel();
    _disconnectSub = null;
    _subscribedBlockId = null;
    _subscribedStreamId = null;
    final t = _transport;
    _transport = null;
    if (t != null) {
      unawaited(t.close());
    }
  }

  @override
  void dispose() {
    _toastTimer?.cancel();
    _teardownTransport();
    super.dispose();
  }
}
