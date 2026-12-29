import 'package:material_ui/material_ui.dart';

import '../../core/state/fugue_controller.dart';
import '../../theme/fugue_tokens.dart';
import '../components/sheet_scaffold.dart';
import '../components/status_dot.dart';

class SessionsSheet extends StatelessWidget {
  const SessionsSheet({
    super.key,
    required this.controller,
    required this.onOpenConnectServer,
  });

  final FugueController controller;
  final VoidCallback onOpenConnectServer;

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;
    final activeSessId = controller.activeSession?.sessionId;

    return FugueSheetScaffold(
      title: '主机与会话',
      footer: Row(
        children: [
          Expanded(
            child: _SheetButton(
              label: '+ 新建会话',
              primary: false,
              onTap: () async {
                Navigator.of(context).pop();
                await controller.createNewSession();
              },
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: _SheetButton(
              key: const Key('btn_open_connect_server'),
              label: '+ 连接服务器',
              primary: true,
              onTap: () {
                Navigator.of(context).pop();
                onOpenConnectServer();
              },
            ),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Active Host & its Sessions
          Container(
            decoration: BoxDecoration(
              color: t.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: t.border),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: t.surfacePill,
                    border: Border(bottom: BorderSide(color: t.border)),
                  ),
                  child: Row(
                    children: [
                      StatusDot(mode: controller.mode),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          controller.serverName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: t.fg,
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: t.accentSoft,
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: Text(
                          controller.mode == ConnectionMode.live ? '已连接' : '离线演示',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            color: t.accent,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (controller.sessions.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(
                      '当前服务器暂无会话',
                      style: TextStyle(fontSize: 13, color: t.fgSecondary),
                    ),
                  )
                else
                  ...controller.sessions.asMap().entries.map((entry) {
                    final idx = entry.key;
                    final sess = entry.value;
                    final active = sess.sessionId == activeSessId;
                    return InkWell(
                      onTap: () async {
                        Navigator.of(context).pop();
                        if (sess.windows.isNotEmpty) {
                          await controller.selectWindow(
                            sess.sessionId,
                            sess.activeWindowId ?? sess.windows.first.windowId,
                          );
                        }
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 11,
                        ),
                        decoration: BoxDecoration(
                          color: active ? t.accentSoft : Colors.transparent,
                          border: idx == controller.sessions.length - 1
                              ? null
                              : Border(bottom: BorderSide(color: t.border)),
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 28,
                              height: 28,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: active ? t.accent : t.surfacePill,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                '>_',
                                style: TextStyle(
                                  fontFamily: 'Menlo',
                                  fontFamilyFallback: const ['monospace'],
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: active ? t.accentOn : t.fgSecondary,
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    sess.displayName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w600,
                                      color: t.fg,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    sess.windowSummary.isNotEmpty
                                        ? sess.windowSummary
                                        : sess.cwd,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: t.fgSecondary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: t.surfacePill,
                                borderRadius: BorderRadius.circular(99),
                                border: Border.all(color: t.border),
                              ),
                              child: Text(
                                '${sess.windows.length} 标签',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: t.fgSecondary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }),
              ],
            ),
          ),

          // Saved Hosts for 1-tap switching
          if (controller.savedHosts.isNotEmpty) ...[
            const SizedBox(height: 14),
            Text(
              '已保存的服务器',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: t.fgSecondary,
              ),
            ),
            const SizedBox(height: 8),
            Container(
              decoration: BoxDecoration(
                color: t.surface,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: t.border),
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                children: controller.savedHosts.asMap().entries.map((entry) {
                  final idx = entry.key;
                  final host = entry.value;
                  final isCurrent = controller.mode == ConnectionMode.live &&
                      controller.serverUrl == host.url;
                  return InkWell(
                    onTap: () async {
                      Navigator.of(context).pop();
                      await controller.connectServer(
                        rawUrl: host.url,
                        token: host.token,
                        name: host.name,
                      );
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        border: idx == controller.savedHosts.length - 1
                            ? null
                            : Border(bottom: BorderSide(color: t.border)),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.dns_outlined,
                            size: 16,
                            color: isCurrent ? t.green : t.fgSecondary,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  host.displayName,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: t.fg,
                                  ),
                                ),
                                Text(
                                  host.url,
                                  style: TextStyle(
                                    fontFamily: 'Menlo',
                                    fontFamilyFallback: const ['monospace'],
                                    fontSize: 11,
                                    color: t.fgSecondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            onPressed: () => controller.removeSavedHost(host.url),
                            icon: Icon(
                              Icons.delete_outline,
                              size: 16,
                              color: t.fgTertiary,
                            ),
                            visualDensity: VisualDensity.compact,
                          ),
                        ],
                      ),
                    ),
                  );
                }).toList(),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _SheetButton extends StatelessWidget {
  const _SheetButton({
    super.key,
    required this.label,
    required this.primary,
    required this.onTap,
  });

  final String label;
  final bool primary;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 44,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: primary ? t.accent : t.surfacePill,
          borderRadius: BorderRadius.circular(12),
          border: primary ? null : Border.all(color: t.border),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w600,
            color: primary ? t.accentOn : t.fg,
          ),
        ),
      ),
    );
  }
}
