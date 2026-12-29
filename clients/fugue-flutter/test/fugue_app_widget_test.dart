import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fugue_mobile/app.dart';
import 'package:fugue_mobile/core/state/fugue_controller.dart';
import 'package:fugue_mobile/core/storage/preferences_store.dart';

void main() {
  testWidgets('switches Terminal/Reader views, opens sheets, toggles Light theme, and sends input', (tester) async {
    final controller = FugueController(store: InMemoryPreferencesStore());
    await controller.init();

    await tester.pumpWidget(FugueMobileApp(controller: controller));
    await tester.pump();

    // Default Terminal view shows demo session & tabs
    expect(find.text('devbox-agy'), findsOneWidget);
    expect(find.text('agy · Gemini 4 Neon'), findsOneWidget);
    expect(find.text('devbox-shell'), findsOneWidget);

    // Switch to 精读 (Agent Reader) view
    await tester.tap(find.text('精读'));
    await tester.pumpAndSettle();
    expect(find.text('你发送的 Prompt'), findsOneWidget);
    expect(find.textContaining('执行了 3 步工具 / 思考'), findsOneWidget);

    // Expand tool group inside Reader view
    await tester.tap(find.textContaining('执行了 3 步工具 / 思考'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Explored 2 files'), findsOneWidget);

    // Open Sessions sheet and then Connect Server sheet
    await tester.tap(find.byKey(const Key('btn_open_sessions')));
    await tester.pumpAndSettle();
    expect(find.text('主机与会话'), findsOneWidget);

    await tester.tap(find.byKey(const Key('btn_open_connect_server')));
    await tester.pumpAndSettle();
    expect(find.text('连接 Fugue Server'), findsOneWidget);

    // Close Connect Server sheet
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();

    // Open Settings sheet and switch to Light mode
    await tester.tap(find.byKey(const Key('btn_open_settings')));
    await tester.pumpAndSettle();
    expect(find.text('设置与显示'), findsOneWidget);
    await tester.tap(find.text('浅色'));
    await tester.pumpAndSettle();
    expect(controller.isDarkMode, isFalse);

    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();

    // Send a message through the composer
    await tester.enterText(find.byKey(const Key('composer_input')), '测试消息');
    await tester.tap(find.byKey(const Key('btn_send')));
    await tester.pumpAndSettle();
    expect(controller.activePlainText, contains('测试消息'));

    controller.dispose();
  });
}
