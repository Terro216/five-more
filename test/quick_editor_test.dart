import 'package:five_more/app/alarm_controller.dart';
import 'package:five_more/app/theme.dart';
import 'package:five_more/features/alarms/alarm_editor.dart';
import 'package:five_more/features/challenges/challenge_models.dart';
import 'package:five_more/l10n/strings.dart';
import 'package:five_more/models/alarm.dart';
import 'package:five_more/services/alarm_storage.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'alarm_fakes.dart';

Future<void> _openEditor(
  WidgetTester tester,
  AlarmController controller, {
  Alarm? alarm,
  double width = 390,
  double height = 844,
  double textScale = 1,
}) async {
  tester.view.physicalSize = Size(width, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: fiveMoreTheme(),
      locale: const Locale('ru'),
      supportedLocales: const [Locale('ru'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => Navigator.of(context).push<bool>(
              MaterialPageRoute<bool>(
                builder: (_) =>
                    AlarmEditor(controller: controller, alarm: alarm),
              ),
            ),
            child: const Text('Открыть настройки'),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('Открыть настройки'));
  await tester.pumpAndSettle();
}

Future<void> _reveal(
  WidgetTester tester,
  Finder finder, {
  double delta = 220,
}) async {
  await tester.scrollUntilVisible(
    finder,
    delta,
    scrollable: find
        .byWidgetPredicate(
          (widget) =>
              widget is Scrollable &&
              axisDirectionToAxis(widget.axisDirection) == Axis.vertical,
        )
        .first,
  );
  await tester.pumpAndSettle();
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await _reveal(tester, finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

final _save = find.byKey(const ValueKey('save-alarm'));

void main() {
  for (final remove in [false, true]) {
    testWidgets('Back cannot restore a dismissed one-shot (delete $remove)', (
      tester,
    ) async {
      final alarm = Alarm(
        id: 'one-shot',
        hour: 7,
        minute: 30,
        configurationId: 'original',
        dismissalMode: 'normal',
        deleteAfterDismiss: remove,
      );
      final gateway = FakeAlarmGateway()..nativeAlarms[alarm.id] = alarm;
      final controller = AlarmController(
        gateway: gateway,
        storage: MemoryAlarmStorage(),
      );
      addTearDown(controller.dispose);
      await controller.initialize(startPolling: false);
      await _openEditor(tester, controller, alarm: alarm);
      final title = find.byKey(const ValueKey('alarm-title'));
      await _reveal(tester, title);
      await tester.enterText(title, 'Изменено до звонка');
      if (remove) {
        gateway.nativeAlarms.remove(alarm.id);
      } else {
        gateway.nativeAlarms[alarm.id] = alarm.copyWith(enabled: false);
      }
      gateway.pendingEvents.add(
        AlarmEvent(
          eventId: 'dismissed',
          alarmId: alarm.id,
          occurrenceId: 'ring',
          type: 'dismissed',
          at: DateTime(2026, 12, 21, 7, 32),
          configurationId: alarm.configurationId,
        ),
      );
      await controller.poll();
      await tester.pumpAndSettle();
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(
        find.text(
          remove
              ? appStrings.thisAlarmHasAlreadyBeenDeleted
              : appStrings.alarmChangedWhileEditing,
        ),
        findsWidgets,
      );
      await tester.tap(find.byKey(const ValueKey('discard-editor')));
      await tester.pumpAndSettle();
      expect(find.byType(AlarmEditor), findsNothing);
      expect(gateway.scheduleCalls, isEmpty);
      expect(
        controller.alarmById(alarm.id)?.enabled,
        remove ? isNull : isFalse,
      );
    });
  }

  testWidgets(
    'budget edits preserve the chosen step and show the actual last snooze',
    (tester) async {
      final gateway = FakeAlarmGateway();
      final controller = AlarmController(
        gateway: gateway,
        storage: MemoryAlarmStorage(),
      );
      addTearDown(controller.dispose);
      await controller.initialize(startPolling: false);
      await _openEditor(tester, controller, width: 320, textScale: 1.5);
      final budget = find.byKey(const ValueKey('snooze-budget'));
      await _reveal(tester, budget);
      final input = find.descendant(
        of: budget,
        matching: find.byType(TextField),
      );
      final step = find.descendant(
        of: find.byKey(const ValueKey('snooze-minutes')),
        matching: find.byType(TextField),
      );
      final summary = find.byKey(const ValueKey('snooze-summary'));
      void expectPlan(int minutes, String label) {
        expect(tester.widget<TextField>(step).controller!.text, '$minutes');
        expect(tester.widget<Text>(summary).data, label);
      }

      Future<void> type(String text) async {
        await tester.enterText(input, text);
        await tester.pump();
      }

      expectPlan(5, appStrings.snoozeBudgetFull(3, 5));
      await type('');
      expect(summary, findsNothing);
      await type('1');
      expectPlan(1, appStrings.snoozeBudgetOnly(1));
      await type('12');
      expectPlan(5, appStrings.snoozeBudgetRemainder(2, 5, 2));
      await type('120');
      expectPlan(5, appStrings.snoozeBudgetFull(24, 5));
      await type('7');
      expectPlan(5, appStrings.snoozeBudgetRemainder(1, 5, 2));
      await type('5');
      expectPlan(5, appStrings.snoozeBudgetOnly(5));
      await type('0');
      expect(summary, findsNothing);
      await type('15');
      expectPlan(5, appStrings.snoozeBudgetFull(3, 5));

      // Intermediate slider callbacks during a single drag must be reversible.
      final slider = find.descendant(of: budget, matching: find.byType(Slider));
      final move = tester.widget<Slider>(slider).onChanged!;
      move(1);
      await tester.pump();
      expectPlan(1, appStrings.snoozeBudgetOnly(1));
      move(60);
      await tester.pump();
      expectPlan(5, appStrings.snoozeBudgetFull(12, 5));
      await tester.tap(_save);
      await tester.pumpAndSettle();
      expect(gateway.scheduleCalls.single.snoozeMinutes, 5);
      expect(gateway.scheduleCalls.single.snoozeBudget, 60);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a shorter budget caps a single tap and a longer step cannot increase it',
    (tester) async {
      final gateway = FakeAlarmGateway();
      final controller = AlarmController(
        gateway: gateway,
        storage: MemoryAlarmStorage(),
      );
      addTearDown(controller.dispose);
      await controller.initialize(startPolling: false);
      await _openEditor(tester, controller);
      final budget = find.byKey(const ValueKey('snooze-budget'));
      await _reveal(tester, budget);
      final field = find.descendant(
        of: budget,
        matching: find.byType(TextField),
      );
      await tester.enterText(field, '3');
      await tester.pump();
      final step = find.descendant(
        of: find.byKey(const ValueKey('snooze-minutes')),
        matching: find.byType(TextField),
      );
      expect(tester.widget<TextField>(step).controller!.text, '3');
      await tester.enterText(step, '8');
      await tester.pump();
      expect(tester.widget<TextField>(field).controller!.text, '3');
      expect(find.text(appStrings.wholeNumberFromTo(1, 3)), findsOneWidget);
      await tester.tap(_save);
      await tester.pumpAndSettle();
      expect(gateway.scheduleCalls, isEmpty);
      await tester.enterText(step, '3');
      await tester.pump();
      await tester.tap(_save);
      await tester.pumpAndSettle();
      expect(gateway.scheduleCalls.single.snoozeBudget, 3);
      expect(gateway.scheduleCalls.single.snoozeMinutes, 3);
    },
  );

  testWidgets(
    'Back on a new alarm preserves an inactive draft and clears invalid QR explicitly',
    (tester) async {
      final gateway = FakeAlarmGateway();
      final controller = AlarmController(
        gateway: gateway,
        storage: MemoryAlarmStorage(),
      );
      addTearDown(controller.dispose);
      await controller.initialize(startPolling: false);
      await _openEditor(tester, controller);
      await _tap(tester, find.text('Один раз'));
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(controller.alarms.single.enabled, isFalse);
      expect(gateway.scheduleCalls.single.enabled, isFalse);
      await _openEditor(tester, controller);
      await _tap(tester, find.text('С заданием'));
      await _tap(tester, find.byKey(const ValueKey('challenge-kind-qr')));
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('discard-editor')));
      await tester.pumpAndSettle();
      expect(find.byType(AlarmEditor), findsNothing);
      expect(gateway.scheduleCalls, hasLength(1));
    },
  );

  testWidgets('new alarm saves a normal ring with no title or protections', (
    tester,
  ) async {
    final gateway = FakeAlarmGateway();
    final controller = AlarmController(
      gateway: gateway,
      storage: MemoryAlarmStorage(),
    );
    addTearDown(controller.dispose);
    await controller.initialize(startPolling: false);
    await _openEditor(tester, controller);
    expect(find.text('Как просыпаться'), findsNothing);
    expect(find.text('Отключение'), findsNothing);
    expect(find.byType(ExpansionTile), findsNothing);
    await _tap(tester, find.text('Один раз'));
    await _reveal(tester, find.byKey(const ValueKey('snooze-budget')));
    await _reveal(tester, find.text('Звук и вибрация'));
    await _reveal(tester, find.byKey(const ValueKey('delete-after-dismiss')));
    expect(find.text('Удалить будильник после отключения'), findsOneWidget);
    await tester.tap(_save);
    await tester.pumpAndSettle();
    final saved = controller.alarms.single;
    expect(saved.requiresChallenge, isFalse);
    expect(saved.title, '');
    expect(saved.snoozeMinutes, 5);
    expect(saved.snoozeBudget, 15);
    expect(saved.escalateOnSnooze, isFalse);
    expect(saved.vibration, isTrue);
    expect(saved.deleteAfterDismiss, isFalse);
    expect(find.byType(AlarmEditor), findsNothing);
  });

  for (final done in [false, true]) {
    testWidgets(
      '${done ? "Done enables" : "back preserves disabled state of"} a legacy alarm',
      (tester) async {
        const original = Alarm(
          id: 'legacy',
          hour: 6,
          minute: 45,
          enabled: false,
          title: '  Моё утро  ',
          difficulty: ChallengeDifficulty.hard,
          snoozeMinutes: 7,
        );
        final gateway = FakeAlarmGateway()
          ..nativeAlarms[original.id] = original;
        final storage = MemoryAlarmStorage()
          ..snapshot = const AlarmSnapshot(alarms: [original]);
        final controller = AlarmController(gateway: gateway, storage: storage);
        addTearDown(controller.dispose);
        await controller.initialize(startPolling: false);
        await _openEditor(tester, controller, alarm: original);
        if (!done) {
          await _reveal(tester, find.byKey(const ValueKey('alarm-title')));
          await tester.enterText(
            find.byKey(const ValueKey('alarm-title')),
            'Правка',
          );
        }
        await tester.tap(done ? _save : find.byType(BackButton));
        await tester.pumpAndSettle();
        final saved = storage.snapshot.alarms.single;
        expect(saved.enabled, done);
        expect(saved.difficulty, ChallengeDifficulty.hard);
        expect(saved.requiresChallenge, isTrue);
        expect(saved.snoozeMinutes, 7);
        expect(saved.title, done ? original.title : 'Правка');
        expect(find.byType(AlarmEditor), findsNothing);
      },
    );
  }

  for (final width in [390.0, 320.0]) {
    testWidgets(
      'editor controls, keyboard and retry fit $width with large text',
      (tester) async {
        final gateway = FakeAlarmGateway()..rejectSchedule = true;
        final controller = AlarmController(
          gateway: gateway,
          storage: MemoryAlarmStorage(),
        );
        addTearDown(controller.dispose);
        await controller.initialize(startPolling: false);
        await _openEditor(
          tester,
          controller,
          width: width,
          height: width == 320 ? 640 : 844,
          textScale: 1.5,
        );
        await _tap(tester, find.text('С заданием'));
        expect(find.byType(ExpansionTile), findsNothing);
        await _tap(
          tester,
          find.byKey(const ValueKey('challenge-kind-sequence')),
        );
        await _reveal(tester, find.byKey(const ValueKey('alarm-snoozes')));
        expect(find.byKey(const ValueKey('practice-alarm')), findsNothing);
        await _reveal(tester, find.byKey(const ValueKey('alarm-title')));
        await tester.enterText(
          find.byKey(const ValueKey('alarm-title')),
          'Длинное название для утреннего будильника',
        );
        expect(tester.takeException(), isNull);
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        await tester.tap(_save);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('alarm-save-error')).hitTestable(),
          findsOneWidget,
        );
        expect(_save.hitTestable(), findsOneWidget);
        gateway.rejectSchedule = false;
        await tester.tap(_save);
        await tester.pumpAndSettle();
        expect(find.byType(AlarmEditor), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('normal mode ignores an old unconfigured QR challenge', (
    tester,
  ) async {
    const alarm = Alarm(
      id: 'qr',
      hour: 7,
      minute: 0,
      challengeKind: ChallengeKind.qr,
    );
    final gateway = FakeAlarmGateway()..nativeAlarms[alarm.id] = alarm;
    final controller = AlarmController(
      gateway: gateway,
      storage: MemoryAlarmStorage(),
    );
    addTearDown(controller.dispose);
    await controller.initialize(startPolling: false);
    await _openEditor(tester, controller, alarm: alarm);
    await _tap(tester, find.text('Обычный звонок'));
    await tester.tap(_save);
    await tester.pumpAndSettle();
    expect(find.byType(AlarmEditor), findsNothing);
    expect(controller.alarms.single.requiresChallenge, isFalse);
  });
}
