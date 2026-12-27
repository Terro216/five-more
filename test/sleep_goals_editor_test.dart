import 'package:five_more/app/theme.dart';
import 'package:five_more/features/sleep/sleep_goals_editor.dart';
import 'package:five_more/l10n/strings.dart';
import 'package:five_more/models/sleep_goals.dart';
import 'package:five_more/services/local_database.dart';
import 'package:five_more/services/native_extras.dart';
import 'package:five_more/services/sleep_journal.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('each schedule goal only needs its own saved comparison data', () {
    final sleep = DateTime.utc(2026, 12, 24, 0, 10);
    final wake = DateTime.utc(2026, 12, 24, 7, 45);
    const morning = SleepGoals(wakeMinute: 450, toleranceMinutes: 0);
    const night = SleepGoals(bedMinute: 0, toleranceMinutes: 30);
    expect(morning.hasSchedule, isTrue);
    expect(night.hasSchedule, isTrue);
    expect(
      morning.deviations(
        asleep: sleep,
        awake: wake,
        latency: null,
        zone: {'wakeAt': wake.millisecondsSinceEpoch, 'wakeOffsetMinutes': 0},
      ),
      (null, 15),
    );
    expect(
      night.deviations(
        asleep: sleep,
        awake: wake,
        latency: 20,
        zone: {
          'bedAt': sleep.millisecondsSinceEpoch,
          'bedOffsetMinutes': 0,
          'bedtimeAt': sleep
              .subtract(const Duration(minutes: 20))
              .millisecondsSinceEpoch,
        },
      ),
      (10, null),
    );
    expect(
      night.deviations(asleep: sleep, awake: wake, latency: null, zone: null),
      (null, null),
    );
  });

  test('goal and reminder share one time, retain opt-in, and reject failed changes', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var fail = false, enabled = false;
    final calls = <(bool, int, int)>[];
    messenger.setMockMethodCallHandler(NativeExtras.channel, (call) async {
      if (call.method == 'bedtimeState') return {'enabled': enabled};
      if (call.method != 'bedtime') return null;
      final data = call.arguments as Map;
      if (fail) throw PlatformException(code: 'denied', message: 'denied');
      enabled = data['enabled'] as bool;
      calls.add((enabled, data['hour'] as int, data['minute'] as int));
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(NativeExtras.channel, null),
    );
    final journal = SleepJournal()..ready = true;
    addTearDown(journal.dispose);
    await journal.setGoals(
      const SleepGoals(bedMinute: 1350, toleranceMinutes: 10),
    );
    expect(
      (journal.bedHour, journal.bedMinute, journal.reminder),
      (22, 30, false),
    );
    expect(calls, isEmpty);
    await journal.configureReminder(true, 23, 45);
    expect(journal.goals.bedMinute, 1425);
    await journal.setGoals(
      const SleepGoals(bedMinute: 5, toleranceMinutes: 25),
    );
    expect(calls, [(true, 23, 45), (true, 0, 5)]);
    fail = true;
    await expectLater(
      journal.setGoals(const SleepGoals(bedMinute: 55, toleranceMinutes: 0)),
      throwsA(isA<PlatformException>()),
    );
    expect(
      (journal.bedHour, journal.bedMinute, journal.goals.bedMinute),
      (0, 5, 5),
    );
    final restored = SleepJournal();
    addTearDown(restored.dispose);
    await restored.load();
    expect(
      (restored.goals.bedMinute, restored.bedMinute, restored.reminder),
      (5, 5, true),
    );
    await restored.setGoals(
      const SleepGoals(wakeMinute: 420, toleranceMinutes: 0),
    );
    expect(restored.reminder, isTrue);
    expect(restored.goals.bedMinute, isNull);
    expect(calls, hasLength(2));
    expect(await LocalDatabase.instance.pending(), isEmpty);
  });

  for (final active in [true, false]) {
    test(
      'legacy mismatch keeps the ${active ? "scheduled" : "goal"} bedtime',
      () async {
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(NativeExtras.channel, (call) async {
          if (call.method == 'bedtimeState') return {'enabled': active};
          expect(call.method, 'listNotes');
          return [];
        });
        addTearDown(
          () => messenger.setMockMethodCallHandler(NativeExtras.channel, null),
        );
        await LocalDatabase.instance.setSetting('journal', {
          'reminder': active,
          'bedHour': 22,
          'bedMinute': 15,
          'goals': const SleepGoals(
            bedMinute: 1410,
            wakeMinute: 420,
            toleranceMinutes: 20,
          ).toJson(),
        });
        final journal = SleepJournal();
        addTearDown(journal.dispose);
        await journal.load();
        expect(journal.goals.bedMinute, active ? 1335 : 1410);
        expect(
          journal.bedHour * 60 + journal.bedMinute,
          journal.goals.bedMinute,
        );
        expect(journal.goals.wakeMinute, 420);
      },
    );
  }

  for (final bedtime in [true, false]) {
    testWidgets(
      'a single ${bedtime ? "bed" : "wake"} time and exact duration save from a small phone',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(320, 640);
        addTearDown(tester.view.reset);
        final journal = SleepJournal()..ready = true;
        addTearDown(journal.dispose);
        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: fiveMoreTheme(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: const TextScaler.linear(1.5)),
              child: child!,
            ),
            home: SleepGoalsEditor(journal: journal),
          ),
        );
        Finder byKey(String id) => find.byKey(ValueKey(id));
        Future<void> tap(Finder item) async {
          await tester.ensureVisible(item);
          await tester.pumpAndSettle();
          await tester.tap(item);
          await tester.pumpAndSettle();
        }

        await tap(byKey('goal-duration'));
        await tester.enterText(byKey('duration-hours'), '24');
        await tester.enterText(byKey('duration-minutes'), '01');
        await tester.pump();
        expect(
          tester
              .widget<FilledButton>(
                find.widgetWithText(FilledButton, appStrings.done),
              )
              .onPressed,
          isNull,
        );
        await tester.enterText(byKey('duration-hours'), '7');
        await tester.enterText(byKey('duration-minutes'), '35');
        await tester.pump();
        await tap(find.text(appStrings.done));
        expect(find.text(appDuration(455)), findsOneWidget);
        await tap(byKey(bedtime ? 'goal-bed' : 'goal-wake'));
        expect(byKey('time-dial'), findsOneWidget);
        await tester.enterText(byKey('time-hour-input'), bedtime ? '23' : '06');
        await tester.enterText(byKey('time-minute-input'), '12');
        await tester.pump();
        await tap(find.text(appStrings.done));
        expect(byKey('goal-tolerance'), findsOneWidget);
        final save = find.text(appStrings.saveGoal);
        await tester.scrollUntilVisible(
          save,
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tap(save);
        for (
          var i = 0;
          i < 30 && find.byType(SleepGoalsEditor).evaluate().isNotEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pumpAndSettle();
        }
        expect(journal.goals.bedMinute, bedtime ? 1392 : null);
        expect(journal.goals.wakeMinute, bedtime ? null : 372);
        expect(journal.goals.durationMinutes, 455);
        expect(journal.reminder, isFalse);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}
