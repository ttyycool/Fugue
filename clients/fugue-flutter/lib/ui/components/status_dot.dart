import 'package:material_ui/material_ui.dart';

import '../../core/state/fugue_controller.dart';
import '../../theme/fugue_tokens.dart';

class StatusDot extends StatelessWidget {
  const StatusDot({super.key, required this.mode, this.size = 8});

  final ConnectionMode mode;
  final double size;

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;
    Color fill;
    Color? halo;
    switch (mode) {
      case ConnectionMode.live:
        fill = t.green;
        halo = t.green.withValues(alpha: 0.22);
        break;
      case ConnectionMode.connecting:
        fill = t.amber;
        halo = t.amber.withValues(alpha: 0.22);
        break;
      case ConnectionMode.demo:
        fill = t.accent;
        halo = t.accentSoft;
        break;
      case ConnectionMode.offline:
        fill = t.fgTertiary;
        halo = null;
        break;
    }

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: fill,
        shape: BoxShape.circle,
        boxShadow: halo == null
            ? null
            : [
                BoxShadow(
                  color: halo,
                  spreadRadius: 3,
                ),
              ],
      ),
    );
  }
}
