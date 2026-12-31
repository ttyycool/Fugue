/// Immutable protocol data models mirroring `fugue-protocol/src/model.rs` and `rpc.rs`.
///
/// Kept 100% UI-independent so any future UI redesign reuses these models unchanged.
class BlockSnapshot {
  const BlockSnapshot({
    required this.blockId,
    required this.windowId,
    required this.sessionId,
    required this.title,
    this.label,
    required this.programName,
    required this.cwd,
    this.cols = 80,
    this.rows = 24,
    this.starting = false,
    this.exited,
    this.outputSeq = 0,
  });

  final String blockId;
  final String windowId;
  final String sessionId;
  final String title;
  final String? label;
  final String programName;
  final String cwd;
  final int cols;
  final int rows;
  final bool starting;
  final int? exited;
  final int outputSeq;

  String get displayName {
    if (label != null && label!.trim().isNotEmpty) return label!.trim();
    if (title.trim().isNotEmpty) return title.trim();
    if (programName.trim().isNotEmpty) return programName.trim();
    return 'shell';
  }

  BlockSnapshot copyWith({
    String? title,
    String? label,
    String? programName,
    String? cwd,
    int? cols,
    int? rows,
    bool? starting,
    int? exited,
    int? outputSeq,
  }) {
    return BlockSnapshot(
      blockId: blockId,
      windowId: windowId,
      sessionId: sessionId,
      title: title ?? this.title,
      label: label ?? this.label,
      programName: programName ?? this.programName,
      cwd: cwd ?? this.cwd,
      cols: cols ?? this.cols,
      rows: rows ?? this.rows,
      starting: starting ?? this.starting,
      exited: exited ?? this.exited,
      outputSeq: outputSeq ?? this.outputSeq,
    );
  }

  factory BlockSnapshot.fromJson(Map<String, dynamic> json) {
    return BlockSnapshot(
      blockId: (json['block_id'] ?? '') as String,
      windowId: (json['window_id'] ?? '') as String,
      sessionId: (json['session_id'] ?? '') as String,
      title: (json['title'] ?? '') as String,
      label: json['label'] as String?,
      programName: (json['program_name'] ?? '') as String,
      cwd: (json['cwd'] ?? '') as String,
      cols: (json['cols'] as num?)?.toInt() ?? 80,
      rows: (json['rows'] as num?)?.toInt() ?? 24,
      starting: (json['starting'] as bool?) ?? false,
      exited: (json['exited'] as num?)?.toInt(),
      outputSeq: (json['output_seq'] as num?)?.toInt() ?? 0,
    );
  }
}

class WindowSnapshot {
  const WindowSnapshot({
    required this.windowId,
    required this.sessionId,
    required this.label,
    required this.focusedBlockId,
    required this.blocks,
  });

  final String windowId;
  final String sessionId;
  final String label;
  final String focusedBlockId;
  final List<BlockSnapshot> blocks;

  BlockSnapshot? get focusedBlock {
    if (blocks.isEmpty) return null;
    for (final b in blocks) {
      if (b.blockId == focusedBlockId) return b;
    }
    return blocks.first;
  }

  String get displayLabel {
    if (label.trim().isNotEmpty) return label.trim();
    return focusedBlock?.displayName ?? 'tab';
  }

  WindowSnapshot copyWith({
    String? label,
    String? focusedBlockId,
    List<BlockSnapshot>? blocks,
  }) {
    return WindowSnapshot(
      windowId: windowId,
      sessionId: sessionId,
      label: label ?? this.label,
      focusedBlockId: focusedBlockId ?? this.focusedBlockId,
      blocks: blocks ?? this.blocks,
    );
  }

  factory WindowSnapshot.fromJson(Map<String, dynamic> json) {
    final rawBlocks = (json['blocks'] as List<dynamic>?) ?? const [];
    return WindowSnapshot(
      windowId: (json['window_id'] ?? '') as String,
      sessionId: (json['session_id'] ?? '') as String,
      label: (json['label'] ?? '') as String,
      focusedBlockId: (json['focused_block_id'] ?? '') as String,
      blocks: rawBlocks
          .whereType<Map<String, dynamic>>()
          .map(BlockSnapshot.fromJson)
          .toList(growable: false),
    );
  }
}

class SessionSnapshot {
  const SessionSnapshot({
    required this.sessionId,
    required this.label,
    required this.cwd,
    this.activeWindowId,
    this.revision = 0,
    required this.windows,
  });

  final String sessionId;
  final String label;
  final String cwd;
  final String? activeWindowId;
  final int revision;
  final List<WindowSnapshot> windows;

  String get displayName => label.trim().isNotEmpty ? label.trim() : sessionId;

  String get windowSummary => windows.map((w) => w.displayLabel).join(' · ');

  SessionSnapshot copyWith({
    String? label,
    String? cwd,
    String? activeWindowId,
    int? revision,
    List<WindowSnapshot>? windows,
  }) {
    return SessionSnapshot(
      sessionId: sessionId,
      label: label ?? this.label,
      cwd: cwd ?? this.cwd,
      activeWindowId: activeWindowId ?? this.activeWindowId,
      revision: revision ?? this.revision,
      windows: windows ?? this.windows,
    );
  }

  factory SessionSnapshot.fromJson(Map<String, dynamic> json) {
    final rawWindows = (json['windows'] as List<dynamic>?) ?? const [];
    return SessionSnapshot(
      sessionId: (json['session_id'] ?? '') as String,
      label: (json['label'] ?? '') as String,
      cwd: (json['cwd'] ?? '') as String,
      activeWindowId: json['active_window_id'] as String?,
      revision: (json['revision'] as num?)?.toInt() ?? 0,
      windows: rawWindows
          .whereType<Map<String, dynamic>>()
          .map(WindowSnapshot.fromJson)
          .toList(growable: false),
    );
  }
}

class ServerStateSnapshot {
  const ServerStateSnapshot({
    this.protocol = 1,
    this.serverPid = 0,
    this.version = '',
    required this.sessions,
  });

  final int protocol;
  final int serverPid;
  final String version;
  final List<SessionSnapshot> sessions;

  factory ServerStateSnapshot.fromJson(Map<String, dynamic> json) {
    final rawSessions = (json['sessions'] as List<dynamic>?) ?? const [];
    return ServerStateSnapshot(
      protocol: (json['protocol'] as num?)?.toInt() ?? 1,
      serverPid: (json['server_pid'] as num?)?.toInt() ?? 0,
      version: (json['version'] ?? '') as String,
      sessions: rawSessions
          .whereType<Map<String, dynamic>>()
          .map(SessionSnapshot.fromJson)
          .toList(growable: false),
    );
  }
}

class ServerEvent {
  const ServerEvent({
    required this.seq,
    required this.event,
    this.sessionId,
    this.windowId,
    this.blockId,
    this.payload,
  });

  final int seq;
  final String event;
  final String? sessionId;
  final String? windowId;
  final String? blockId;
  final dynamic payload;

  factory ServerEvent.fromJson(Map<String, dynamic> json) {
    return ServerEvent(
      seq: (json['seq'] as num?)?.toInt() ?? 0,
      event: (json['event'] ?? '') as String,
      sessionId: json['session_id'] as String?,
      windowId: json['window_id'] as String?,
      blockId: json['block_id'] as String?,
      payload: json['payload'],
    );
  }
}

class BlockMetaUpdate {
  const BlockMetaUpdate({
    required this.blockId,
    required this.title,
    this.label,
    required this.programName,
    required this.cwd,
    this.exited,
  });

  final String blockId;
  final String title;
  final String? label;
  final String programName;
  final String cwd;
  final int? exited;

  factory BlockMetaUpdate.fromJson(Map<String, dynamic> json) {
    return BlockMetaUpdate(
      blockId: (json['block_id'] ?? '') as String,
      title: (json['title'] ?? '') as String,
      label: json['label'] as String?,
      programName: (json['program_name'] ?? '') as String,
      cwd: (json['cwd'] ?? '') as String,
      exited: (json['exited'] as num?)?.toInt(),
    );
  }
}

class SavedHost {
  const SavedHost({
    required this.url,
    required this.token,
    required this.name,
  });

  final String url;
  final String token;
  final String name;

  String get displayName {
    if (name.trim().isNotEmpty) return name.trim();
    return url.replaceFirst(RegExp(r'^https?://'), '');
  }

  Map<String, dynamic> toJson() => {'url': url, 'token': token, 'name': name};

  factory SavedHost.fromJson(Map<String, dynamic> json) => SavedHost(
        url: (json['url'] ?? '') as String,
        token: (json['token'] ?? '') as String,
        name: (json['name'] ?? '') as String,
      );

  @override
  bool operator ==(Object other) =>
      other is SavedHost &&
      other.url == url &&
      other.token == token &&
      other.name == name;

  @override
  int get hashCode => Object.hash(url, token, name);
}

class NormalizedServerInput {
  const NormalizedServerInput({required this.baseUrl, required this.token});
  final String baseUrl;
  final String token;
}

/// Parses either a plain host/URL (`http://192.0.2.22:17777`, `192.0.2.22:17777`)
/// or a full desktop pairing URL (`http://ip:17777/mobile?token=xxx`).
NormalizedServerInput normalizeServerInput(String rawUrl, String manualToken) {
  var trimmed = rawUrl.trim();
  if (trimmed.isEmpty) {
    throw const FormatException('请输入 Fugue Server 地址');
  }
  if (!RegExp(r'^(https?|wss?)://', caseSensitive: false).hasMatch(trimmed)) {
    trimmed = 'http://$trimmed';
  }
  trimmed = trimmed
      .replaceFirst(RegExp(r'^ws://', caseSensitive: false), 'http://')
      .replaceFirst(RegExp(r'^wss://', caseSensitive: false), 'https://');

  final uri = Uri.parse(trimmed);
  if (uri.host.isEmpty) {
    throw const FormatException('服务器地址格式不正确');
  }
  final extractedToken = uri.queryParameters['token']?.trim() ?? '';
  final portPart = uri.hasPort ? ':${uri.port}' : '';
  final base = '${uri.scheme}://${uri.host}$portPart';
  final token = manualToken.trim().isNotEmpty ? manualToken.trim() : extractedToken;
  return NormalizedServerInput(baseUrl: base, token: token);
}
