import 'package:material_ui/material_ui.dart';

import '../../core/state/demo_data.dart';
import '../../core/state/fugue_controller.dart';
import '../../theme/fugue_tokens.dart';
import '../components/sheet_scaffold.dart';

class SnippetsSheet extends StatelessWidget {
  const SnippetsSheet({super.key, required this.controller});

  final FugueController controller;

  @override
  Widget build(BuildContext context) {
    final t = context.fugueTokens;
    return FugueSheetScaffold(
      title: '常用指令',
      child: GridView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        itemCount: kDefaultQuickSnippets.length,
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2,
          mainAxisSpacing: 8,
          crossAxisSpacing: 8,
          childAspectRatio: 2.35,
        ),
        itemBuilder: (context, index) {
          final item = kDefaultQuickSnippets[index];
          return GestureDetector(
            onTap: () {
              Navigator.of(context).pop();
              controller.sendInput('${item.command}\r');
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: t.surface,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: t.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    item.command,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: 'Menlo',
                      fontFamilyFallback: const ['SF Mono', 'monospace'],
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: t.fg,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    item.description,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: t.fgSecondary),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
