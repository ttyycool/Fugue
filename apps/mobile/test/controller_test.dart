import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fugue_mobile/core/protocol/fugue_models.dart';
import 'package:fugue_mobile/core/protocol/fugue_ws_client.dart';
import 'package:fugue_mobile/core/state/fugue_controller.dart';
import 'package:fugue_mobile/core/storage/preferences_store.dart';

class FakeTransport implements FugueTransport {
  FakeTransport({
    required this.serverUrl,
    required this.label,
    required this.snapshot,
    this.initialVt = 'fake@devbox:~\$ ',
  });

  @override
  final String serverUrl;

  @override
  final String label;

  final ServerStateSnapshot snapshot;
  final String initialVt;

  bool _connected = false;
  final List<String> sentInputs = [];
  final List<String> rpcMethods = [];
  void Function(String)? _onOutput;

  final _events = StreamController<ServerEvent>.broadcast();
  final _meta = StreamController<BlockMetaUpdate>.broadcast();
  final _disc = StreamController<void>.broadcast();

  @override
  bool get isConnected => _connected;

  @override
  Stream<ServerEvent> get events => _events.stream;

  @override
  Stream<BlockMetaUpdate> get blockMetaUpdates => _meta.stream;

  @override
  Stream<void> get onDisconnected => _disc.stream;

  @override
  Future<Map<String, dynamic>> connect({
    Duration timeout = const Duration(seconds: 7),
  }) async {
    _connected = true;
    return {'version': '0.1.0'};
  }

  @override
  Future<dynamic> rpc(
    String method, [
    Map<String, dynamic> params = const {},
  ]) async {
    rpcMethods.add(method);
    return {'ok': true};
  }

  @override
  Future<ServerStateSnapshot> fetchState() async => snapshot;

  @override
  Future<String> captureBlockVt(String blockId) async => initialVt;

  @override
  int subscribeBlock(
    String blockId, {
    required void Function(String vtSnapshot) onSnapshot,
    required void Function(String outputChunk) onOutput,
  }) {
    _onOutput = onOutput;
    onSnapshot(initialVt);
    return 1;
  }

  void pushLiveOutput(String chunk) => _onOutput?.call(chunk);

  @override
  void unsubscribeBlock(String blockId, int streamId) {}

  @override
  void sendPtyInput(int streamId, String data) {
    sentInputs.add(data);
  }

  @override
  void sendPtyResize(String blockId, int cols, int rows) {}

  @override
  Future<void> close() async {
    _connected = false;
  }
}

void main() {
  test('demo mode supports tab switching, new tab, input echo, and preferences', () async {
    final store = InMemoryPreferencesStore();
    final ctrl = FugueController(store: store);
    await ctrl.init();

    expect(ctrl.mode, ConnectionMode.demo);
    expect(ctrl.activeSession?.label, 'devbox-agy');
    expect(ctrl.activeWindow?.label, 'agy · Gemini 4 Neon');

    await ctrl.stepTab(1);
    expect(ctrl.activeWindow?.label, 'devbox-shell');

    ctrl.sendInput('echo hi\r');
    expect(ctrl.activePlainText, contains('executed: echo hi'));

    await ctrl.setDarkMode(false);
    await ctrl.setFontSize(16);
    await ctrl.setWrapLines(false);
    expect(await store.readDarkMode(), isFalse);
    expect(await store.readFontSize(), 16);
    expect(await store.readWrapLines(), isFalse);

    ctrl.dispose();
  });

  test('live transport connects, receives snapshot + streaming PtyOutput, and sends input', () async {
    late FakeTransport fake;
    const snap = ServerStateSnapshot(
      sessions: [
        SessionSnapshot(
          sessionId: 's1',
          label: 'devbox-agy',
          cwd: '/home/dev',
          activeWindowId: 'w1',
          windows: [
            WindowSnapshot(
              windowId: 'w1',
              sessionId: 's1',
              label: 'agy',
              focusedBlockId: 'b1',
              blocks: [
                BlockSnapshot(
                  blockId: 'b1',
                  windowId: 'w1',
                  sessionId: 's1',
                  title: 'agy',
                  programName: 'agy',
                  cwd: '/home/dev',
                ),
              ],
            ),
          ],
        ),
      ],
    );

    final store = InMemoryPreferencesStore();
    final ctrl = FugueController(
      store: store,
      transportFactory: ({required httpUrl, required token, label}) {
        fake = FakeTransport(
          serverUrl: httpUrl,
          label: label ?? httpUrl,
          snapshot: snap,
        );
        return fake;
      },
    );

    final ok = await ctrl.connectServer(
      rawUrl: 'http://192.0.2.22:17777/mobile?token=secret',
      token: '',
      name: 'Devbox',
    );
    expect(ok, isTrue);
    expect(ctrl.mode, ConnectionMode.live);
    expect(ctrl.savedHosts.single.url, 'http://192.0.2.22:17777');
    expect(ctrl.activePlainText, contains('fake@devbox'));

    fake.pushLiveOutput('live-chunk-ok\n');
    expect(ctrl.activePlainText, contains('live-chunk-ok'));

    ctrl.sendInput('pwd\r');
    expect(fake.sentInputs, ['pwd\r']);

    ctrl.dispose();
  });
}
