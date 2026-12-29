import 'package:flutter/widgets.dart';

import 'app.dart';
import 'core/state/fugue_controller.dart';
import 'core/storage/preferences_store.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final store = await SharedPreferencesStore.create();
  final controller = FugueController(store: store);
  await controller.init();
  runApp(FugueMobileApp(controller: controller));
}
