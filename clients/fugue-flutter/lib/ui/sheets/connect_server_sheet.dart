import 'package:material_ui/material_ui.dart';

import '../../core/protocol/fugue_models.dart';
import '../../core/state/fugue_controller.dart';
import '../../theme/fugue_tokens.dart';
import '../components/sheet_scaffold.dart';

class ConnectServerSheet extends StatefulWidget {
  const ConnectServerSheet({super.key, required this.controller});

  final FugueController controller;

  @override
  State<ConnectServerSheet> createState() => _ConnectServerSheetState();
}

class _ConnectServerSheetState extends State<ConnectServerSheet> {
  late final TextEditingController _urlCtrl;
  late final TextEditingController _tokenCtrl;
  late final TextEditingController _nameCtrl;
  bool _submitting = false;
  String? _localError;

  @override
  void initState() {
    super.initState();
    final saved = widget.controller.savedHosts.isNotEmpty
        ? widget.controller.savedHosts.first
        : null;
    _urlCtrl = TextEditingController(
      text: widget.controller.serverUrl.isNotEmpty
          ? widget.controller.serverUrl
          : (saved?.url ?? ''),
    );
    _tokenCtrl = TextEditingController(
      text: widget.controller.serverToken.isNotEmpty
          ? widget.controller.serverToken
          : (saved?.token ?? ''),
    );
    _nameCtrl = TextEditingController(text: saved?.name ?? '');
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    _tokenCtrl.dispose();
    _nameCtrl.dispose();
    super.dispose();
  }

  void _handleUrlChanged(String value) {
    if (value.contains('token=')) {
      try {
        final norm = normalizeServerInput(value, '');
        if (norm.token.isNotEmpty) {
          _urlCtrl.text = norm.baseUrl;
          _tokenCtrl.text = norm.token;
          widget.controller.showToast('已自动提取访问令牌');
        }
      } catch (_) {}
    }
    setState(() {});
  }

  Future<void> _connect() async {
    setState(() {
      _submitting = true;
      _localError = null;
    });
    final ok = await widget.controller.connectServer(
      rawUrl: _urlCtrl.text,
      token: _tokenCtrl.text,
      name: _nameCtrl.text,
    );
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop();
    } else {
      setState(() {
        _submitting = false;
        _localError = widget.controller.connectError ?? '连接失败';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;
    final isSecure = RegExp(r'^(https|wss)://', caseSensitive: false)
        .hasMatch(_urlCtrl.text.trim());

    return FugueSheetScaffold(
      title: '连接 Fugue Server',
      footer: Row(
        children: [
          Expanded(
            child: GestureDetector(
              onTap: () {
                widget.controller.loadDemoMode();
                widget.controller.showToast('已切换到离线演示模式');
                Navigator.of(context).pop();
              },
              child: Container(
                height: 44,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: t.surfacePill,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: t.border),
                ),
                child: Text(
                  '返回演示模式',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: t.fg,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: GestureDetector(
              key: const Key('btn_do_connect'),
              onTap: _submitting ? null : _connect,
              child: Container(
                height: 44,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: t.accent,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  _submitting ? '连接中…' : '连接并接管',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: t.accentOn,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '支持直接粘贴桌面端配对链接（如 http://ip:17777/mobile?token=...），会自动拆分地址和 Token 并通过 WebSocket 实时接管终端。',
            style: TextStyle(fontSize: 12.5, height: 1.5, color: t.fgSecondary),
          ),
          const SizedBox(height: 14),
          _FieldLabel(
            title: '服务器地址',
            trailing: isSecure ? 'HTTPS / WSS' : 'HTTP / WS',
            trailingColor: t.accent,
          ),
          const SizedBox(height: 6),
          _InputBox(
            controller: _urlCtrl,
            hint: 'http://192.0.2.22:17777',
            onChanged: _handleUrlChanged,
            mono: true,
          ),
          const SizedBox(height: 12),
          const _FieldLabel(title: '访问令牌 (Token)', trailing: '可留空'),
          const SizedBox(height: 6),
          _InputBox(
            controller: _tokenCtrl,
            hint: '自动从链接提取或手动粘贴',
            mono: true,
          ),
          const SizedBox(height: 12),
          const _FieldLabel(title: '显示名称（可选）'),
          const SizedBox(height: 6),
          _InputBox(
            controller: _nameCtrl,
            hint: '例如：Devbox Linux',
          ),
          if (_localError != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: t.red.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: t.red.withValues(alpha: 0.45)),
              ),
              child: Text(
                _localError!,
                style: TextStyle(fontSize: 12.5, color: t.red),
              ),
            ),
          ],
          const SizedBox(height: 12),
        ],
      ),
    );
  }
}

class _FieldLabel extends StatelessWidget {
  const _FieldLabel({
    required this.title,
    this.trailing,
    this.trailingColor,
  });

  final String title;
  final String? trailing;
  final Color? trailingColor;

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;
    return Row(
      children: [
        Text(
          title,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
            color: t.fgSecondary,
          ),
        ),
        const Spacer(),
        if (trailing != null)
          Text(
            trailing!,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: trailingColor ?? t.fgTertiary,
            ),
          ),
      ],
    );
  }
}

class _InputBox extends StatelessWidget {
  const _InputBox({
    required this.controller,
    required this.hint,
    this.onChanged,
    this.mono = false,
  });

  final TextEditingController controller;
  final String hint;
  final ValueChanged<String>? onChanged;
  final bool mono;

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: t.bg,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: t.borderStrong),
      ),
      child: TextField(
        controller: controller,
        onChanged: onChanged,
        autocorrect: false,
        style: TextStyle(
          fontFamily: mono ? 'Menlo' : null,
          fontFamilyFallback: mono ? const ['SF Mono', 'monospace'] : null,
          fontSize: 13.5,
          color: t.fg,
        ),
        decoration: InputDecoration(
          border: InputBorder.none,
          hintText: hint,
          hintStyle: TextStyle(color: t.fgTertiary, fontSize: 13),
        ),
      ),
    );
  }
}
