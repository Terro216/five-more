import 'dart:convert';
import 'dart:io';

import 'package:five_more/features/history/history_plot.dart';
import 'package:five_more/features/history/history_view.dart';
import 'package:five_more/features/sleep/sleep_review.dart';
import 'package:five_more/l10n/strings.dart';
import 'package:five_more/models/alarm.dart';
import 'package:five_more/models/morning_stats.dart'
    show calendarDistance, hasOffsetChange;
import 'package:five_more/models/sleep_entry.dart';
import 'package:five_more/models/sleep_goals.dart';
import 'package:five_more/models/sleep_session.dart';
import 'package:five_more/services/local_database.dart';
import 'package:five_more/services/sleep_journal.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

final morning = DateTime(2026, 12, 12, 7);
AlarmEvent _event(
  String id,
  int minute,
  String type, {
  String alarm = 'alarm',
  String occurrence = 'a',
  int count = 0,
  int spent = 0,
  String? exit,
  DateTime? next,
}) => AlarmEvent(
  eventId: id,
  alarmId: alarm,
  occurrenceId: occurrence,
  type: type,
  at: morning.add(Duration(minutes: minute)),
  snoozesUsed: count,
  snoozedMinutes: spent,
  exitKind: exit,
  nextAt: next,
);

SleepEntry _night(String id, {int rating = 4, int hours = 8, int offset = 0}) {
  final at = morning.add(Duration(hours: offset));
  return SleepEntry(
    occurrenceId: id,
    bedAt: at.subtract(Duration(hours: hours)),
    wokeAt: at,
    sleepQuality: rating,
    wakeQuality: 4,
  );
}

Map<String, dynamic> _remote(
  String kind,
  String id,
  Map<String, Object?> data,
  int revision,
) => {
  'kind': kind,
  'id': id,
  'data': data,
  'revision': revision,
  'at': data['at'] ?? data['wokeAt'],
  'deleted': false,
};

void main() {
  test('one series through midnight, separate counts on each civil date', () {
    final today = DateTime(2026, 12, 12);
    final events = [
      _event('first', -423, 'fired'),
      _event('yesterday', -422, 'snoozed', count: 1, spent: 5),
      _event('repeat', -417, 'fired', count: 1, spent: 5),
      _event('end', -415, 'dismissed', count: 1, spent: 5),
      _event('last', -415, 'emergency_dismissed', alarm: 'other'),
      _event('next', 1020, 'fired', occurrence: 'tomorrow'),
    ];
    final stats = MorningStats(
      events.reversed,
      from: today,
      until: DateTime(2026, 12, 13),
    );
    expect(stats.snoozes, 0);
    expect(stats.snoozedMinutes, 0);
    expect(stats.wakeDays, {today: 8.0});
    expect(stats.outcomes, [1, 1, 0]);
    expect(stats.unfinished, 0);
    final before = MorningStats(events, until: today);
    expect(before.snoozeDays, {DateTime(2026, 12, 11): 1.0});
    expect(before.snoozedMinutes, 5);
    expect(before.outcomes, [0, 0, 0]);
    expect(before.unfinished, 1);
  });

  test(
    'Berlin uses elapsed minutes across DST and calendar days for the filter',
    () {
      final from = DateTime(2026, 3, 29), until = DateTime(2026, 3, 30);
      expect(hasOffsetChange(from, until), isTrue);
      expect(
        hasOffsetChange(DateTime(2026, 1, 1), DateTime(2027, 1, 1)),
        isTrue,
      );
      expect(calendarDistance(until, from), 1);
      expect(until.difference(from).inHours, 23);
      final result = MorningStats(
        [
          for (final (kind, at) in [
            ('fired', DateTime.utc(2026, 3, 29, 0, 55)),
            ('dismissed', DateTime.utc(2026, 3, 29, 1, 5)),
          ])
            AlarmEvent(
              eventId: kind,
              alarmId: 'a',
              occurrenceId: 'o',
              type: kind,
              at: at,
            ),
        ],
        from: from,
        until: until,
      );
      expect(result.wakeDays, {from: 10.0});
    },
    skip: Platform.environment['FIVE_MORE_DST_TEST'] != 'true'
        ? 'Run with TZ=Europe/Berlin.'
        : false,
  );

  testWidgets(
    'a bar describes its exact range, keyboard changes selection and a new series resets it',
    (tester) async {
      Future<void> render(int peak) => tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DataPlot(
              points: [
                for (final i in [0, 1, 2])
                  (
                    day: DateTime(2026, 12, i * 3 + 1),
                    label: 'range $i',
                    value: i == peak ? 4.0 : 0.0,
                  ),
              ],
              bars: true,
              lastDay: DateTime(2026, 12, 8),
              unit: 'times',
              color: Colors.blue,
            ),
          ),
        ),
      );
      await render(1);
      expect(find.text('range 1 · 4 times'), findsOneWidget);
      expect(find.text(appShortDate(DateTime(2026, 12, 8))), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(
        find.text('range 2 · ${appStrings.noSnoozeRecords}'),
        findsOneWidget,
      );
      final plot = find
          .descendant(
            of: find.byType(DataPlot),
            matching: find.byType(CustomPaint),
          )
          .last;
      await tester.tapAt(tester.getTopLeft(plot) + const Offset(55, 40));
      await tester.pump();
      expect(
        find.text('range 0 · ${appStrings.noSnoozeRecords}'),
        findsOneWidget,
      );
      await render(2);
      expect(find.text('range 2 · 4 times'), findsOneWidget);
      expect(chartDecimal(.001), '< ${appDecimal(.1)}');
    },
  );

  test(
    'SQLite recovers chain context beyond a day and across cursor ties',
    () async {
      final db = LocalDatabase.instance;
      final events = [
        _event('1', -3000, 'fired'),
        _event('2', -1600, 'snoozed', count: 1, spent: 4),
        for (var i = 0; i < 501; i++)
          _event(
            'old$i',
            -1500,
            'snoozed',
            occurrence: 'other$i',
            count: 1,
            spent: 3,
          ),
        _event('3', 0, 'fired', count: 1, spent: 4),
        _event('4', 1, 'snoozed', count: 2, spent: 11),
        _event('5', 8, 'fired', count: 2, spent: 11),
        _event('6', 9, 'dismissed', count: 2, spent: 11),
        _event('7', 60, 'fired', occurrence: 'b'),
        _event('8', 65, 'dismissed', occurrence: 'b'),
        _event('9', 70, 'fired', occurrence: 'open'),
        _event('10', 90, 'snoozed', occurrence: 'extra', count: 1, spent: 10),
      ];
      await db.saveAlarmState({}, events.reversed.map((e) => e.toJson()));
      final end = morning.add(const Duration(minutes: 90));
      final result = (await db.morningStats(morning, end, active: () => true))!;
      expect(result.eventCount, 7);
      expect(result.snoozes, 1);
      expect(result.snoozedMinutes, 7);
      expect(result.snoozeDays.values.single, 1);
      expect(result.unfinished, 1);
      expect(result.outcomes, [2, 0, 0]);
      expect(result.medianWakeMinutes, (3009 + 5) / 2);
      expect(result.wakeSamples.values.single, 2);
      expect(result.wakeDays.values.single, 1507);
      expect(await db.morningStats(morning, end, active: () => false), isNull);
      await db.saveAlarmState({}, [
        _event(
          '12',
          20,
          'fired',
          occurrence: 'gap',
          count: 1,
          spent: 5,
        ).toJson(),
        _event(
          '13',
          24,
          'dismissed',
          occurrence: 'gap',
          count: 1,
          spent: 5,
        ).toJson(),
      ]);
      final partial = (await db.morningStats(
        morning,
        end,
        active: () => true,
      ))!;
      expect(partial.outcomes, [3, 0, 0]);
      expect(partial.medianWakeMinutes, 1507);
      expect(partial.snoozedMinutes, isNull);
    },
  );

  test('replay, contradictory generations and missing terminal counters', () {
    final first = _event('s', 0, 'snoozed', count: 1, spent: 5);
    expect(MorningStats([first, first]).snoozes, 1);
    for (final broken in [
      _event('same', 1, 'snoozed', count: 1, spent: 6),
      _event('gap', 1, 'snoozed', count: 3, spent: 7),
      _event('back', 1, 'snoozed', count: 2, spent: 4),
      _event('end', 1, 'dismissed', count: 1, spent: 8),
      _event('missing', 1, 'dismissed', count: 2, spent: 10),
    ]) {
      expect(MorningStats([first, broken]).snoozedMinutes, isNull);
    }
    final result = MorningStats([
      _event('f', 0, 'fired'),
      _event('d', 0, 'dismissed'),
      _event('x', 1, 'dismissed', occurrence: ''),
      _event('m', 1, 'missed', occurrence: 'other'),
      _event('i', 2, 'emergency_dismissed', occurrence: 'ios'),
    ]);
    expect(result.outcomes, [1, 1, 1]);
    expect(result.unlinked, 1);
    expect(result.wakeMinutes, isEmpty);
    expect(result.unfinished, 0);
  });

  testWidgets(
    'sleep answers stay separate and goals share the period calendar',
    (tester) async {
      final journal = SleepJournal()
        ..ready = true
        ..goals = const SleepGoals(durationMinutes: 450)
        ..entries = [
          for (var i = 0; i < 8; i++)
            SleepEntry(
              occurrenceId: 's$i',
              wokeAt: DateTime(2026, 12, 12 - i, 23, 30),
              bedAt: DateTime(2026, 12, 12 - i, i < 4 ? 15 : 16, 30),
              sleepQuality: i < 4 ? 5 : 1,
              wakeQuality: i < 4 ? 1 : 5,
            ),
        ];
      addTearDown(journal.dispose);
      final at = journal.entries.first.wokeAt;
      journal.sleepTimezones['s0'] = {
        'wakeAt': at.millisecondsSinceEpoch,
        'wakeOffsetMinutes': at.timeZoneOffset.inMinutes + 120,
      };
      tester.view.physicalSize = const Size(540, 3200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HistoryView(events: const [], journal: journal, now: at),
          ),
        ),
      );
      await tester.tap(find.text(appStrings.days(7)));
      await tester.pumpAndSettle();
      final plots = tester.widgetList<DataPlot>(find.byType(DataPlot)).toList();
      expect(plots, hasLength(3));
      expect(plots.first.duration, PlotDuration.hours);
      expect(plots.first.target, 7.5);
      expect(
        find.text(appStrings.targetLine(appDuration(450))),
        findsOneWidget,
      );
      for (final plot in plots) {
        expect(plot.connect, isFalse);
        expect(plot.points.last.day, at);
        expect(plot.points.length, 7);
      }
      expect(plots[1].points.last.value, 5);
      expect(plots[2].points.last.value, 1);
      expect(plots[1].floor, 1);
      expect(find.text(appStrings.ratingCoverage(7, 7, 0)), findsOneWidget);
      expect(find.textContaining('Лучшие оценки'), findsNothing);
    },
  );

  testWidgets(
    'sleep points, axis labels and the target use hours and minutes',
    (tester) async {
      final entry = SleepEntry(
        occurrenceId: 'precise',
        bedAt: morning.subtract(const Duration(hours: 7, minutes: 48)),
        wokeAt: morning,
        sleepQuality: 4,
        wakeQuality: 3,
      );
      final journal = SleepJournal()
        ..ready = true
        ..entries = [entry]
        ..goals = const SleepGoals(durationMinutes: 455);
      addTearDown(journal.dispose);
      tester.view.physicalSize = const Size(390, 3500);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HistoryView(events: const [], journal: journal, now: morning),
          ),
        ),
      );
      final plots = tester.widgetList<DataPlot>(find.byType(DataPlot));
      final duration = plots.singleWhere(
        (plot) => plot.duration == PlotDuration.hours,
      );
      expect(duration.points.single.value, 7.8);
      expect(find.textContaining('7 ч 48 мин'), findsOneWidget);
      expect(find.textContaining('7 ч 35 мин'), findsOneWidget);
      expect(find.textContaining('7,8 ч'), findsNothing);
      expect(PlotDuration.hours.tickLabel(7.8), '7:48');
      expect(PlotDuration.minutes.tickLabel(480), '8:00');
      expect(PlotDuration.hours.tickLabel(7.999), '8:00');
    },
  );

  for (final (tolerance, included) in [(30, false), (420, true), (720, true)]) {
    testWidgets(
      'regularity comparison respects a $tolerance minute tolerance',
      (tester) async {
        final entry = _night('afternoon', offset: 7);
        final journal = SleepJournal()
          ..ready = true
          ..entries = [entry]
          ..goals = SleepGoals(wakeMinute: 420, toleranceMinutes: tolerance)
          ..sleepTimezones = {
            entry.occurrenceId: {
              'wakeAt': entry.wokeAt.millisecondsSinceEpoch,
              'wakeOffsetMinutes': entry.wokeAt.timeZoneOffset.inMinutes,
            },
          };
        addTearDown(journal.dispose);
        tester.view.physicalSize = const Size(390, 3500);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: HistoryView(
                events: const [],
                journal: journal,
                now: entry.wokeAt,
              ),
            ),
          ),
        );
        final plots = tester
            .widgetList<DataPlot>(find.byType(DataPlot))
            .where((plot) => plot.duration == PlotDuration.minutes);
        expect(plots.length, included ? 1 : 0);
        if (included) {
          expect(plots.single.points.single.value, 420);
          expect(plots.single.target, tolerance);
        }
        expect(
          find.text(
            appStrings.regularityCoverage(
              included ? 1 : 0,
              included ? 0 : 1,
              0,
              appDuration(tolerance < 360 ? 360 : tolerance),
            ),
          ),
          findsOneWidget,
        );
      },
    );
  }

  test('cumulative minutes, median, missing starts and local exit kinds', () {
    final events = [
      _event('1', -10, 'fired'),
      _event('2', -9, 'snoozed', count: 1, spent: 5),
      _event('3', 1, 'snoozed', count: 2, spent: 8),
      _event('4', 4, 'dismissed', count: 2, spent: 8, exit: 'challenge'),
      _event('5', 5, 'fired', occurrence: 'b'),
      _event('6', 7, 'dismissed', occurrence: 'b', exit: 'normal'),
      _event('7', 8, 'fired', occurrence: 'c'),
      _event('8', 8, 'dismissed', occurrence: 'c'),
      _event('9', 10, 'fired', occurrence: 'd'),
      _event('10', 12, 'emergency_dismissed', occurrence: 'd'),
      _event('11', 14, 'fired', occurrence: 'e'),
      _event('12', 17, 'dismissed', occurrence: 'e'),
      _event('13', 19, 'snoozed', alarm: 'preview:one', occurrence: 'preview'),
    ];
    final stats = MorningStats(events.reversed, from: morning);
    expect(stats.snoozes, 1);
    expect(stats.snoozedMinutes, 3);
    expect(stats.outcomes, [4, 1, 0]);
    expect(stats.medianWakeMinutes, 3);
    expect(stats.wakeDays.values.single, closeTo(19 / 3, 1e-8));
    expect((stats.normal, stats.challenge), (1, 1));
    expect(MorningStats(events).snoozedMinutes, 8);
    expect(MorningStats([_event('14', 1, 'snoozed')]).snoozedMinutes, isNull);
  });

  test(
    'short newly scheduled second alarm stays separate even within 90 minutes',
    () {
      final sessions = SleepSession.fromEvents([
        _event('a', 0, 'dismissed'),
        _event(
          'setup',
          30,
          'armed',
          alarm: 'nap',
          occurrence: 'setup',
          next: morning.add(const Duration(hours: 1)),
        ),
        _event('b', 60, 'fired', alarm: 'nap', occurrence: 'b'),
        _event('c', 61, 'dismissed', alarm: 'nap', occurrence: 'b'),
      ]);
      expect(sessions, hasLength(2));
      expect(sessions.last.bedtimeCandidate, isNull);
    },
  );

  test(
    'one calendar slot per date with separate same-day sleeps and true gaps',
    () {
      expect(calendarDistance(DateTime(2026, 3, 30), DateTime(2026, 3, 29)), 1);
      final days = [
        for (final d in [1, 1, 3])
          (day: DateTime(2026, 3, d), label: '', value: 1.0),
      ];
      final positions = plotPositions(days);
      expect(positions[0], closeTo(1 / 12, 1e-8));
      expect(positions[1], closeTo(3 / 12, 1e-8));
      expect(positions[2], closeTo(10 / 12, 1e-8));
    },
  );

  test(
    'archive keyset is stable across ties, sync and export strip local details',
    () async {
      final db = LocalDatabase.instance;
      final events = [
        for (var i = 0; i < 511; i++)
          _event('e$i', 0, 'dismissed', occurrence: 'o$i').toJson(),
      ];
      await db.receivePage([
        _remote('event', 'e0', events.first, 1),
      ], fromHistory: true);
      await db.saveAlarmState({}, [
        {...events.first, 'exitKind': 'challenge'},
        for (final e in events.skip(1)) {...e, 'exitKind': 'normal'},
      ]);
      final rows = await db.records('event', limit: 500);
      final rest = await db.records(
        'event',
        beforeAt: rows.last['at'] as int,
        beforeId: rows.last['eventId'] as String,
      );
      expect(rest, hasLength(11));
      expect(rest.last['eventId'], 'e0');
      expect(rest.last['exitKind'], 'challenge');
      expect((await db.pending()).first['data'], isNot(contains('exitKind')));
      final ids = <String>{};
      await (await db.database).transaction((txn) async {
        String? before;
        int? at;
        while (true) {
          final page = await db.exportPage(
            'event',
            beforeAt: at,
            beforeId: before,
            executor: txn,
          );
          if (page.isEmpty) break;
          expect(page.length, lessThanOrEqualTo(250));
          for (final e in page) {
            expect(ids.add(e['id'] as String), isTrue);
            expect(e['data'], isNot(contains('exitKind')));
          }
          before = page.last['id'] as String;
          at = page.last['at'] as int;
        }
      });
      expect(ids, hasLength(511));
      expect((await db.pending(offset: 500)), hasLength(10));
    },
  );

  test('explicit detachment keeps older events, recovered audio and paired sleep edits local', () async {
    final db = LocalDatabase.instance;
    final old = _event('detached', 0, 'dismissed');
    await db.saveAlarmState({}, [old.toJson()]);
    await (await db.database).transaction(db.detachHistory);
    await db.saveSleepReview(_night('a').toJson(), {'comment': 'private'});
    await db.put('note', 'old', {'file': 'old'}, 1);
    await db.receivePage([
      _remote('event', 'detached', {...old.toJson(), 'type': 'missed'}, 1),
    ]);
    expect((await db.records('event')).single['type'], 'dismissed');
    expect(await db.pending(audio: true, journal: true), isEmpty);
    await db.saveSleepReview(_night('new').toJson(), {'comment': 'new'});
    expect(await db.pending(journal: true), hasLength(2));
  });

  test(
    'open review preserves other edits, rejects a competing note atomically',
    () async {
      final db = LocalDatabase.instance;
      final entry = _night('a');
      final base = (entry: entry.toJson(), comment: 'old');
      final remoteComment = {
        'occurrenceId': 'a',
        'at': entry.wokeAt.millisecondsSinceEpoch,
        'comment': 'other phone',
      };
      await db.receivePage([
        _remote('sleep', 'a', entry.toJson(), 1),
        _remote('journal', 'a', remoteComment, 2),
      ]);
      await expectLater(
        db.saveSleepReview(_night('a', rating: 5).toJson(), {
          'comment': 'local edit',
        }, base: base),
        throwsA(isA<SleepReviewConflict>()),
      );
      expect(await db.pending(journal: true), isEmpty);
      await db.saveSleepReview(_night('a', rating: 5).toJson(), {
        'comment': 'old',
      }, base: base);
      expect((await db.records('journal')).single['comment'], 'other phone');
      expect((await db.records('sleep')).single['sleepQuality'], 5);
      expect((await db.pending(journal: true)).single['kind'], 'sleep');
      final pending = (await db.pending()).single;
      final remote = _remote('sleep', 'a', entry.toJson(), 3);
      await db.saveSleepReview(_night('a', rating: 2).toJson(), {});
      expect(
        await db.resolveConflict(remote, pending, keepLocal: false),
        isFalse,
      );
      final latest = (await db.pending()).single;
      expect(await db.resolveConflict(remote, latest, keepLocal: true), isTrue);
      final kept = (await db.pending()).single;
      expect(kept['revision'], 3);
      expect(jsonDecode(kept['data'] as String)['sleepQuality'], 2);
      expect(await db.resolveConflict(remote, kept, keepLocal: false), isTrue);
      expect(await db.pending(), isEmpty);
    },
  );

  testWidgets(
    'habit applies latency and a missing score cannot silently become three',
    (tester) async {
      final journal = SleepJournal()..ready = true;
      addTearDown(journal.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: SleepReview(
            journal: journal,
            event: _event('1', 0, 'dismissed'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('23:20'), findsOneWidget);
      final save = find.text(appStrings.saveRating);
      await tester.scrollUntilVisible(
        save,
        180,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      expect(save.hitTestable(), findsOneWidget);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(find.text(appStrings.chooseBothRatings), findsOneWidget);
      expect(journal.entries, isEmpty);
    },
  );

  testWidgets(
    'all time starts at the first available date and preserves two episodes',
    (tester) async {
      final journal = SleepJournal()
        ..ready = true
        ..goals = const SleepGoals(durationMinutes: 450)
        ..entries = [_night('one'), _night('two', hours: 1, offset: 8)];
      addTearDown(journal.dispose);
      tester.view.physicalSize = const Size(540, 2300);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HistoryView(
              events: const [],
              journal: journal,
              now: morning.add(const Duration(hours: 10)),
            ),
          ),
        ),
      );
      await tester.tap(find.text(appStrings.allTime));
      await tester.pumpAndSettle();
      expect(find.text(appStrings.ratingCoverage(2, 2, 0)), findsOneWidget);
      final chart = tester
          .widgetList<DataPlot>(find.byType(DataPlot))
          .singleWhere((p) => p.unit == appStrings.hrEstimatedSleep);
      expect(chart.points.map((p) => p.value), [8, 1]);
      final control = tester
          .widgetList<Semantics>(
            find.descendant(
              of: find.byWidget(chart),
              matching: find.byType(Semantics),
            ),
          )
          .singleWhere((s) => s.properties.onDecrease != null);
      expect(control.properties.decreasedValue, isNotEmpty);
      control.properties.onDecrease!();
      await tester.pump();
      final previous = tester
          .widgetList<Semantics>(
            find.descendant(
              of: find.byWidget(chart),
              matching: find.byType(Semantics),
            ),
          )
          .singleWhere((s) => s.properties.onIncrease != null);
      expect(previous.properties.increasedValue, isNotEmpty);
    },
  );
}
