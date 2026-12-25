import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'app/alarm_controller.dart';
import 'app/five_more_app.dart';
import 'l10n/strings.dart';
import 'services/alarm_gateway.dart';
import 'services/alarm_storage.dart';
import 'services/appearance_settings.dart';
import 'services/phrase_library.dart';
import 'services/sync_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    await AppLanguage.instance.load();
  } catch (_) {}
  try {
    await AppearanceSettings.instance.load();
  } catch (_) {}
  final controller = AlarmController(
    gateway: NativeAlarmGateway(),
    storage: LocalAlarmStorage(),
  );
  PhraseLibrary.instance.setAlarmRinging(!kIsWeb);
  controller.addListener(() {
    final blocked =
        controller.loading ||
        !controller.nativeStateKnown ||
        controller.ringing != null;
    SyncService.instance.setAlarmRinging(blocked);
    // The browser preview never runs a native alarm.
    PhraseLibrary.instance.setAlarmRinging(!kIsWeb && blocked);
  });
  runApp(FiveMoreApp(controller: controller));
  WidgetsBinding.instance.addPostFrameCallback((_) {
    unawaited(PhraseLibrary.instance.load().catchError((Object _) {}));
    unawaited(SyncService.instance.load());
  });
}
