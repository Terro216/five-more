// Synthetic UI evidence; this does not test a physical alarm or photo picker.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:five_more/app/alarm_controller.dart';
import 'package:five_more/app/theme.dart';
import 'package:five_more/features/settings/settings_screen.dart';
import 'package:five_more/features/settings/export_screen.dart';
import 'package:five_more/features/challenges/nfc_task.dart';
import 'package:five_more/features/alarms/alarm_home.dart';
import 'package:five_more/features/alarms/ringing_screen.dart';
import 'package:five_more/models/alarm.dart';
import 'package:five_more/services/sleep_journal.dart';
import 'package:five_more/features/challenges/challenge_models.dart';
import 'package:five_more/services/local_database.dart';
import 'package:five_more/services/appearance_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../test/alarm_fakes.dart';

void main() {
  setUpAll(() async {
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({});
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    LocalDatabase.instance = LocalDatabase(path: inMemoryDatabasePath);
    await LocalDatabase.instance.database;
    final sdk = Platform.environment['FIVE_MORE_FLUTTER_SDK']!;
    for (final entry in {
      'Roboto': ['Roboto-Regular.ttf', 'Roboto-Light.ttf', 'Roboto-Bold.ttf'],
      'MaterialIcons': ['MaterialIcons-Regular.otf'],
    }.entries) {
      final loader = FontLoader(entry.key);
      for (final file in entry.value) {
        loader.addFont(
          File('$sdk/bin/cache/artifacts/material_fonts/$file')
              .readAsBytes()
              .then(ByteData.sublistView),
        );
      }
      await loader.load();
    }
  });
  tearDownAll(() => LocalDatabase.instance.close());

  testWidgets('review alarm settings, NFC and the escalation warning', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.localesTestValue = const [Locale('ru')];
    final now = DateTime(2026, 12, 12, 7, 30);
    final alarm = Alarm.fresh().copyWith(
      dismissalMode: 'challenge',
      challengeKind: ChallengeKind.memory,
      difficulty: ChallengeDifficulty.medium,
      escalateOnSnooze: true,
      nextAt: now.add(const Duration(days: 2)),
    );
    final gateway = FakeAlarmGateway()..nativeAlarms[alarm.id] = alarm;
    final controller = AlarmController(
      gateway: gateway,
      storage: MemoryAlarmStorage(),
      now: () => now,
    );
    await controller.initialize(startPolling: false);
    addTearDown(controller.dispose);
    final journal = SleepJournal();
    await tester.runAsync(() => journal.load());
    addTearDown(journal.dispose);
    for (final (brightness, narrow) in [
      (Brightness.dark, false),
      (Brightness.light, true),
    ]) {
      AppearanceSettings.instance.mode = narrow
          ? ThemeMode.light
          : ThemeMode.dark;
      final size = narrow ? const Size(320, 640) : const Size(390, 844);
      tester.view.physicalSize = size;
      final boundary = GlobalKey();
      final prefix = 'review-${size.width.toInt()}';
      Future<void> show(Widget page) async {
        await tester.pumpWidget(
          RepaintBoundary(
            key: boundary,
            child: MaterialApp(
              key: UniqueKey(),
              debugShowCheckedModeBanner: false,
              theme: fiveMoreTheme(brightness: brightness),
              locale: const Locale('ru'),
              supportedLocales: const [Locale('ru'), Locale('en')],
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: TextScaler.linear(narrow ? 1.5 : 1)),
                child: child!,
              ),
              home: page,
            ),
          ),
        );
        await tester.pump();
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        });
        await tester.pumpAndSettle();
      }

      await show(AlarmHome(controller: controller));
      await _capture(tester, boundary, '$prefix-home');

      await show(SettingsScreen(controller: controller, journal: journal));
      await _capture(tester, boundary, '$prefix-settings');
      await show(ExportScreen(controller: controller, journal: journal));
      await _capture(tester, boundary, '$prefix-export');
      await show(
        Scaffold(
          body: SafeArea(
            child: ListView(
              padding: const EdgeInsets.all(24),
              children: [NfcTask(onMatched: (_) {})],
            ),
          ),
        ),
      );
      await _capture(tester, boundary, '$prefix-nfc');
      final ring = RingingAlarm(
        alarm: alarm,
        occurrenceId: 'sample',
        firedAt: now,
        snoozesUsed: 1,
        snoozedMinutes: 5,
      );
      controller.ringing = ring;
      await show(RingingScreen(controller: controller, ringing: ring));
      await _capture(tester, boundary, '$prefix-ring');
      controller.ringing = null;
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundary,
  String name,
) async {
  expect(tester.takeException(), isNull);
  // Replace only the widget-test engine's Ahem fallback, as in capture_080.
  InlineSpan deviceFont(InlineSpan span, [String? parent]) {
    if (span is! TextSpan) return span;
    final original = span.style?.fontFamily ?? parent;
    final family = original == null || original == 'Ahem' ? 'Roboto' : original;
    return TextSpan(
      text: span.text,
      style: (span.style ?? const TextStyle()).copyWith(fontFamily: family),
      children: span.children?.map((s) => deviceFont(s, family)).toList(),
      recognizer: span.recognizer,
      semanticsLabel: span.semanticsLabel,
      locale: span.locale,
    );
  }

  for (final paragraph in tester.renderObjectList<RenderParagraph>(
    find.byType(RichText),
  )) {
    paragraph.text = deviceFont(paragraph.text);
  }
  await tester.pump();
  expect(tester.takeException(), isNull);
  final render =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await render.toImage(pixelRatio: 1);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    final file = File('artifacts/screenshots/$name.png');
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(data!.buffer.asUint8List());
    image.dispose();
  });
}
