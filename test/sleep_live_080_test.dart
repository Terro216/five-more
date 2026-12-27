import 'package:five_more/app/alarm_controller.dart';
import 'package:five_more/app/theme.dart';
import 'package:five_more/features/sleep/sleep_review.dart';
import 'package:five_more/features/sleep/sleep_reviews.dart';
import 'package:five_more/models/sleep_entry.dart';
import 'package:five_more/l10n/strings.dart';
import 'package:five_more/models/alarm.dart';
import 'package:five_more/models/sleep_session.dart';
import 'package:five_more/services/alarm_storage.dart';
import 'package:five_more/services/sleep_journal.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'alarm_fakes.dart';

AlarmEvent end(String id, DateTime at) => AlarmEvent(
  eventId: id,
  alarmId: id,
  occurrenceId: id,
  type: 'dismissed',
  at: at,
);

void main() {
  testWidgets(
    'date search can join older proposals on either side of midnight',
    (tester) async {
      final earlier = DateTime(2026, 12, 17, 23, 30);
      final later = DateTime(2026, 12, 18, 1, 45);
      final journal = SleepJournal()..ready = true;
      final controller = AlarmController(
        gateway: FakeAlarmGateway(),
        storage: MemoryAlarmStorage()
          ..snapshot = AlarmSnapshot(
            events: [end('early', earlier), end('late', later)],
          ),
        now: () => DateTime(2026, 12, 26),
      );
      addTearDown(controller.dispose);
      addTearDown(journal.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: SleepReviews(journal: journal, controller: controller),
        ),
      );
      await tester.pumpAndSettle();
      expect(controller.sleepEvents, isEmpty);
      await tester.tap(find.text(appStrings.olderSleepReviews));
      await tester.pumpAndSettle();
      await tester.tap(find.text('18'));
      await tester.pumpAndSettle();
      final calendar = tester.element(find.byType(DatePickerDialog));
      await tester.tap(
        find.text(MaterialLocalizations.of(calendar).okButtonLabel),
      );
      await tester.pumpAndSettle();
      expect(find.text(appDateTime(earlier)), findsNothing);
      await tester.tap(find.text(appDateTime(later)));
      await tester.pumpAndSettle();
      final combine = find.byKey(const ValueKey('combine-sleep'));
      await tester.scrollUntilVisible(
        combine,
        130,
        scrollable: find.byType(Scrollable).first,
      );
      expect(
        find.text(appStrings.joinEarlierSleep(appClock(23, 30))),
        findsOneWidget,
      );
      await tester.tap(combine);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(combine).value, isTrue);
      expect(journal.entries, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('a split cannot wrap an out-of-range clock time into yesterday', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(430, 1450);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final journal = SleepJournal()..ready = true;
    addTearDown(journal.dispose);
    final session = journal.sessionsFor([
      end('one', DateTime(2026, 12, 24, 7)),
      end('two', DateTime(2026, 12, 24, 7, 30)),
    ]).single;
    await tester.pumpWidget(
      MaterialApp(
        home: SleepReview(
          journal: journal,
          event: session.lastEvent,
          session: session,
        ),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> changeMinute(String target, String minute) async {
      await tester.tap(find.byKey(ValueKey(target)));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('time-minute-input')),
        minute,
      );
      await tester.pump();
      await tester.tap(find.text(appStrings.done));
      await tester.pumpAndSettle();
    }

    final save = find.widgetWithText(FilledButton, appStrings.saveRating);
    await changeMinute('split-sleep', '45');
    expect(
      find.text(appStrings.sleepSplitRange('07:00', '07:30')),
      findsOneWidget,
    );
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    expect(find.textContaining('23 ч 45 мин'), findsNothing);
    await changeMinute('sleep-bed-time', '10');
    expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
    await changeMinute('sleep-wake-time', '05');
    expect(
      find.text(appStrings.sleepSplitRange('07:00', '07:05')),
      findsOneWidget,
    );
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    expect(journal.entries, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final language in ['ru', 'en']) {
    testWidgets(
      'sleep rows show local dates, elapsed duration and estimate status in $language',
      (tester) async {
        tester.platformDispatcher.localesTestValue = [Locale(language)];
        tester.view.physicalSize = const Size(320, 1400);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final bed = DateTime(2025, 12, 31, 23, 15);
        final wake = DateTime(2026, 1, 1, 7, 45);
        final journal = SleepJournal()
          ..ready = true
          ..entries = [
            SleepEntry(
              occurrenceId: 'alarm',
              bedAt: bed,
              wokeAt: wake,
              sleepQuality: 4,
              wakeQuality: 3,
              bedSource: 'alarm_setup',
            ),
            SleepEntry(
              occurrenceId: 'manual:nap',
              bedAt: DateTime(2026, 1, 1, 13),
              wokeAt: DateTime(2026, 1, 1, 13, 35),
              sleepQuality: 3,
              wakeQuality: 2,
              wakeSource: 'manual',
            ),
          ];
        final controller = AlarmController(
          gateway: FakeAlarmGateway(),
          storage: MemoryAlarmStorage(),
        );
        addTearDown(controller.dispose);
        addTearDown(journal.dispose);
        await tester.pumpWidget(
          MaterialApp(
            locale: Locale(language),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: SleepReviews(journal: journal, controller: controller),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('${appDate(bed)} – ${appDate(wake)}'), findsOneWidget);
        final approximate = appStrings.sleepApproximateDuration(
          appDuration(510),
        );
        expect(
          find.text('${appClock(23, 15)} – ${appClock(7, 45)} · $approximate'),
          findsOneWidget,
        );
        expect(
          find.text(
            '${appClock(13, 0)} – ${appClock(13, 35)} · ${appDuration(35)}',
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'an ambiguous pair joins only on save and stays joined after reload',
    (tester) async {
      final at = DateTime(2026, 12, 26, 7);
      final events = [
        AlarmEvent(
          eventId: 'setup',
          alarmId: 'first',
          occurrenceId: 'armed',
          type: 'armed',
          at: at.subtract(const Duration(hours: 8)),
          nextAt: at,
        ),
        end('first', at),
        end('last', at.add(const Duration(hours: 2))),
      ];
      final journal = SleepJournal()..ready = true;
      final controller = AlarmController(
        gateway: FakeAlarmGateway(),
        storage: MemoryAlarmStorage(),
        now: () => at.add(const Duration(hours: 3)),
      )..sleepEvents = events;
      addTearDown(controller.dispose);
      addTearDown(journal.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: fiveMoreTheme(),
          home: SleepReviews(journal: journal, controller: controller),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(appStrings.unrated), findsNWidgets(2));
      await tester.tap(find.text(appStrings.unrated).first);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, '4').first);
      await tester.tap(find.widgetWithText(ChoiceChip, '3').last);
      final scroll = find.byType(Scrollable).first;
      final combine = find.byKey(const ValueKey('combine-sleep'));
      await tester.scrollUntilVisible(combine, 130, scrollable: scroll);
      expect(tester.widget<SwitchListTile>(combine).value, isFalse);
      await tester.tap(combine);
      await tester.pumpAndSettle();
      expect(journal.entries, isEmpty);
      final save = find.text(appStrings.saveRating);
      await tester.scrollUntilVisible(save, 150, scrollable: scroll);
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      await tester.tap(save);
      for (var i = 0; i < 50 && journal.entries.isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(journal.entries.single.occurrences, ['first', 'last']);
      expect(journal.entries.single.wokeAt, at.add(const Duration(hours: 2)));
      expect(
        journal.entries.single.bedAt,
        at.subtract(const Duration(hours: 7, minutes: 40)),
      );
      expect(find.text(appStrings.unrated), findsNothing);
      final restored = SleepJournal();
      addTearDown(restored.dispose);
      await tester.runAsync(() => restored.load());
      expect(restored.entries.single.occurrenceId, 'first');
      expect(
        restored.sessionsFor(events).map(restored.reviewFor).toSet().single,
        restored.entries.single,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'a rearmed chain offers one review each morning and keeps saved sleep intact',
    (tester) async {
      final today = DateTime(2026, 12, 26, 7);
      final yesterday = today.subtract(const Duration(days: 1));
      final events = <AlarmEvent>[
        for (final morning in [yesterday, today]) ...[
          end('initial-${morning.day}', morning),
          AlarmEvent(
            eventId: 'setup-${morning.day}',
            alarmId: 'later-${morning.day}',
            occurrenceId: 'setup',
            type: 'armed',
            at: morning.add(const Duration(minutes: 2)),
            nextAt: morning.add(const Duration(minutes: 35)),
          ),
          end('later-${morning.day}', morning.add(const Duration(minutes: 35))),
        ],
      ];
      final journal = SleepJournal()..ready = true;
      final controller = AlarmController(
        gateway: FakeAlarmGateway(),
        storage: MemoryAlarmStorage(),
        now: () => today.add(const Duration(hours: 9)),
      )..sleepEvents = events;
      addTearDown(controller.dispose);
      addTearDown(journal.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: fiveMoreTheme(),
          home: SleepReviews(journal: journal, controller: controller),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining(appStrings.unrated), findsNWidgets(2));
      expect(find.text(appStrings.skipAllUnrated(2)), findsOneWidget);
      await tester.tap(find.textContaining(appStrings.unrated).first);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<SleepReview>(find.byType(SleepReview))
            .session!
            .occurrences,
        ['initial-26', 'later-26'],
      );
      expect(find.text(appStrings.fromDismissal('07:35')), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      final manual = SleepEntry(
        occurrenceId: 'manual:26',
        bedAt: today.subtract(const Duration(hours: 7)),
        wokeAt: today.add(const Duration(minutes: 32)),
        sleepQuality: 3,
        wakeQuality: 4,
        wakeSource: 'manual',
      );
      await tester.runAsync(
        () => journal.saveEntry(manual, comment: 'Ночная запись'),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining(appStrings.unrated), findsOneWidget);
      expect(find.text(appStrings.skipAllUnrated(1)), findsOneWidget);
      expect(find.textContaining('Ночная запись'), findsOneWidget);
      expect(journal.entries.single.occurrences, isEmpty);
      expect(journal.entries.single.wokeAt, manual.wokeAt);
      final nap = end('nap', today.add(const Duration(hours: 6)));
      expect(journal.reviewFor(journal.sessionsFor([nap]).single), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'large-text diary keeps notes and save visible without helper paragraphs',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 640);
      tester.view.viewPadding = const FakeViewPadding(top: 24, bottom: 34);
      tester.view.padding = tester.view.viewPadding;
      addTearDown(tester.view.reset);
      final journal = SleepJournal()..ready = true;
      addTearDown(journal.dispose);
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          theme: fiveMoreTheme(),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: SleepReview(
            journal: journal,
            event: end('sample', DateTime(2026, 11, 30, 7)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final input = find.byType(TextField);
      final list = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(input, 140, scrollable: list);
      await tester.enterText(input, 'Запись');
      expect(find.textContaining('Для переноса заметок'), findsNothing);
      expect(find.textContaining('Время можно уточнить'), findsNothing);
      tester.view.padding = const FakeViewPadding(top: 24);
      tester.view.viewInsets = const FakeViewPadding(bottom: 230);
      await tester.pumpAndSettle();
      final save = find.widgetWithText(FilledButton, appStrings.saveRating);
      await tester.scrollUntilVisible(save, 100, scrollable: list);
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      expect(save.hitTestable(), findsOneWidget);
      expect(tester.getRect(save).bottom, lessThanOrEqualTo(410));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  test(
    'sleep interval query keeps setup outside the latest 500 events',
    () async {
      final storage = LocalAlarmStorage();
      final now = DateTime(2026, 11, 10, 7);
      final bedtime = now.subtract(const Duration(hours: 8));
      await storage.save(
        AlarmSnapshot(
          events: [
            AlarmEvent(
              eventId: 'setup',
              alarmId: 'a',
              occurrenceId: 'setup',
              type: 'armed',
              at: bedtime,
              nextAt: now,
            ),
            for (var i = 0; i < 550; i++)
              AlarmEvent(
                eventId: 'noise$i',
                alarmId: 'noise',
                occurrenceId: 'p$i',
                type: 'snoozed',
                at: now.subtract(Duration(seconds: 600 - i)),
              ),
            AlarmEvent(
              eventId: 'final',
              alarmId: 'a',
              occurrenceId: 'wake',
              type: 'dismissed',
              at: now,
            ),
          ],
        ),
      );
      expect((await storage.load()).events, hasLength(500));
      final events = await storage.eventsBetween(
        bedtime.subtract(const Duration(hours: 1)),
        now.add(const Duration(minutes: 1)),
      );
      expect(events, hasLength(552));
      expect(SleepSession.fromEvents(events).single.bedtimeCandidate, bedtime);
    },
  );

  testWidgets(
    'open proposal follows a later completion and preserves confirmed times',
    (tester) async {
      final now = DateTime(2026, 11, 10, 7);
      final first = end('one', now);
      final gateway = FakeAlarmGateway();
      final storage = MemoryAlarmStorage()
        ..snapshot = AlarmSnapshot(events: [first]);
      final controller = AlarmController(
        gateway: gateway,
        storage: storage,
        now: () => now.add(const Duration(hours: 1)),
      );
      await controller.initialize(startPolling: false);
      addTearDown(controller.dispose);
      final journal = SleepJournal()..ready = true;
      addTearDown(journal.dispose);
      Future<void> mount(AlarmEvent event, SleepSession session) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: fiveMoreTheme(),
            home: SleepReview(
              journal: journal,
              event: event,
              session: session,
              controller: controller,
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await mount(first, SleepSession.fromEvents([first]).single);
      expect(find.text(appStrings.fromDismissal('07:00')), findsOneWidget);
      expect(
        tester
            .widgetList<ChoiceChip>(find.byType(ChoiceChip))
            .every((chip) => !chip.selected),
        isTrue,
      );
      await tester.tap(find.widgetWithText(ChoiceChip, '4').first);
      await tester.tap(find.widgetWithText(ChoiceChip, '2').last);
      await tester.pumpAndSettle();
      gateway.pendingEvents.add(
        end('two', now.add(const Duration(minutes: 30))),
      );
      await controller.poll();
      await tester.pumpAndSettle();
      expect(find.text(appStrings.fromDismissal('07:30')), findsOneWidget);
      final save = find.text('Сохранить оценку');
      await tester.scrollUntilVisible(
        save,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(save);
      await tester.tap(save);
      for (var i = 0; i < 50 && journal.entries.isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(
        journal.entries.single.wokeAt,
        now.add(const Duration(minutes: 30)),
      );
      expect(journal.entries.single.occurrences, ['one', 'two']);
      await tester.pumpWidget(const SizedBox.shrink());
      await mount(
        first,
        SleepSession.fromEvents(controller.sleepEvents).single,
      );
      gateway.pendingEvents.add(
        end('three', now.add(const Duration(minutes: 50))),
      );
      await controller.poll();
      await tester.pumpAndSettle();
      expect(find.text(appStrings.fromDismissal('07:30')), findsOneWidget);
      expect(find.text(appStrings.fromDismissal('07:50')), findsNothing);
    },
  );
  testWidgets('a later alarm keeps manually edited wake time', (tester) async {
    final now = DateTime(2026, 11, 10, 7);
    final first = end('one', now);
    final gateway = FakeAlarmGateway();
    final controller = AlarmController(
      gateway: gateway,
      storage: MemoryAlarmStorage()..snapshot = AlarmSnapshot(events: [first]),
      now: () => now.add(const Duration(hours: 1)),
    );
    await controller.initialize(startPolling: false);
    addTearDown(controller.dispose);
    final journal = SleepJournal()..ready = true;
    addTearDown(journal.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: fiveMoreTheme(),
        home: SleepReview(
          journal: journal,
          event: first,
          session: SleepSession.fromEvents([first]).single,
          controller: controller,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Время подъёма'),
      160,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Время подъёма'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('time-minute-input')),
      '12',
    );
    await tester.tap(find.text('Готово'));
    await tester.pumpAndSettle();
    gateway.pendingEvents.add(end('two', now.add(const Duration(minutes: 30))));
    await controller.poll();
    await tester.pumpAndSettle();
    expect(find.text('07:12'), findsOneWidget);
    expect(find.text(appStrings.fromDismissal('07:30')), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
