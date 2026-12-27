import 'package:five_more/app/alarm_controller.dart';
import 'package:five_more/app/five_more_app.dart';
import 'package:five_more/features/sleep/sleep_review.dart';
import 'package:five_more/l10n/strings.dart';
import 'package:five_more/services/local_database.dart';
import 'package:five_more/services/sleep_journal.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'alarm_fakes.dart';

void main() {
  testWidgets(
    'a night and a nap without an alarm stay separate across edits and reload',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final gateway = FakeAlarmGateway();
      final controller = AlarmController(
        gateway: gateway,
        storage: MemoryAlarmStorage(),
        now: () => DateTime(2026, 12, 12, 15, 30, 42),
      );
      await controller.initialize(startPolling: false);
      await tester.pumpWidget(FiveMoreApp(controller: controller));
      Future<void> waitFor(Finder target) async {
        for (var i = 0; i < 80 && target.evaluate().isEmpty; ++i) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();
        expect(target, findsOneWidget);
      }

      Future<void> tap(Finder target) async {
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      Future<void> time(String key, String hour, String minute) async {
        await tap(find.byKey(ValueKey('sleep-$key-time')));
        await tester.enterText(
          find.byKey(const ValueKey('time-hour-input')),
          hour,
        );
        await tester.enterText(
          find.byKey(const ValueKey('time-minute-input')),
          minute,
        );
        await tester.pump();
        await tap(find.text(appStrings.done));
      }

      final prompt = find.byKey(const ValueKey('rate-sleep-without-alarm'));
      final diary = find.text(appStrings.sleepDiary);
      final save = find.text(appStrings.saveRating);
      final add = find.byKey(const ValueKey('add-sleep-without-alarm'));
      Future<void> rate() async {
        await tap(find.widgetWithText(ChoiceChip, '4').first);
        await tap(find.widgetWithText(ChoiceChip, '3').last);
      }

      await waitFor(prompt);
      await tap(prompt);
      expect(find.textContaining('Время можно уточнить'), findsNothing);
      expect(find.text(appStrings.chooseSleepTime), findsOneWidget);
      await tap(save);
      expect(find.byType(SleepReview), findsOneWidget);
      await rate();
      await time('bed', '23', '15');
      await time('wake', '16', '05');
      await tap(save);
      expect(find.text(appStrings.futureWakeTime), findsOneWidget);
      await time('wake', '07', '45');
      await tap(save);
      await waitFor(diary);
      expect(prompt, findsNothing);
      await tap(diary);
      await tap(add);
      await rate();
      await time('bed', '14', '55');
      await tap(save);
      await waitFor(add);
      expect(find.byType(ListTile), findsNWidgets(2));
      await tap(find.textContaining('15:30'));
      await time('bed', '15', '00');
      await tester.enterText(find.byType(TextField), 'Дневной сон');
      await tap(save);
      await waitFor(add);
      expect(find.textContaining('Дневной сон'), findsOneWidget);
      await tap(add);
      await rate();
      await tap(find.byKey(const ValueKey('sleep-wake-date')));
      await tap(find.text('10'));
      final calendar = tester.element(find.byType(DatePickerDialog));
      await tap(find.text(MaterialLocalizations.of(calendar).okButtonLabel));
      expect(find.textContaining('10.12.2026'), findsOneWidget);
      await time('bed', '15', '10');
      await tap(save);
      await waitFor(add);
      final journal = SleepJournal();
      addTearDown(journal.dispose);
      await tester.runAsync(journal.load);
      final entries = journal.entries
        ..sort((a, b) => a.wokeAt.compareTo(b.wokeAt));
      expect(entries, hasLength(3));
      expect(entries.first.wokeAt, DateTime(2026, 12, 10, 15, 30));
      expect(entries[1].bedAt, DateTime(2026, 12, 11, 23, 15));
      expect(entries[1].wokeAt, DateTime(2026, 12, 12, 7, 45));
      expect(entries.last.hours, .5);
      expect(journal.comments[entries.last.occurrenceId], 'Дневной сон');
      for (final entry in entries) {
        expect(entry.occurrences, isEmpty);
        expect(entry.occurrenceId, startsWith('manual:'));
        expect(entry.wakeSource, 'manual');
        expect(entry.bedSource, 'manual');
        expect(journal.sleepEstimates[entry.occurrenceId]['source'], 'manual');
      }
      expect(controller.events, isEmpty);
      expect(gateway.scheduleCalls, isEmpty);
      expect(
        await tester.runAsync(() => LocalDatabase.instance.records('event')),
        isEmpty,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
