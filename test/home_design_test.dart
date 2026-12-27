import 'dart:async';

import 'package:five_more/app/alarm_controller.dart';
import 'package:five_more/app/theme.dart';
import 'package:five_more/features/alarms/alarm_editor.dart';
import 'package:five_more/features/alarms/alarm_home.dart';
import 'package:five_more/features/alarms/device_check_screen.dart';
import 'package:five_more/features/challenges/challenge_models.dart';
import 'package:five_more/features/challenges/challenge_screen.dart';
import 'package:five_more/l10n/strings.dart';
import 'package:five_more/models/alarm.dart';
import 'package:five_more/models/device_alarm_check.dart';
import 'package:five_more/services/alarm_storage.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'alarm_fakes.dart';

const _morning = Alarm(
  id: 'morning',
  hour: 7,
  minute: 30,
  title: 'Рабочее утро',
  weekdays: [1, 2, 3, 4, 5],
  difficulty: ChallengeDifficulty.easy,
  escalateOnSnooze: true,
);

void main() {
  Future<AlarmController> showHome(
    WidgetTester tester, {
    required FakeAlarmGateway gateway,
    List<Alarm> alarms = const [_morning],
    List<AlarmEvent> events = const [],
    DeviceAlarmCheck? check,
    double width = 390,
    double textScale = 1,
  }) async {
    tester.view.physicalSize = Size(width, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    for (final alarm in alarms) {
      gateway.nativeAlarms[alarm.id] = alarm;
    }
    // Construct the controller's async queue inside testWidgets' clock zone.
    final controller = AlarmController(
      gateway: gateway,
      storage: MemoryAlarmStorage()
        ..snapshot = AlarmSnapshot(
          alarms: alarms,
          events: events,
          deviceCheck: check,
        ),
      now: () => DateTime(2026, 10, 23, 6),
    );
    addTearDown(controller.dispose);
    await controller.initialize(startPolling: false);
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
        home: AlarmHome(controller: controller),
      ),
    );
    await tester.pumpAndSettle();
    return controller;
  }

  testWidgets('only non-default alarm sounds have a localized caption', (
    tester,
  ) async {
    const file =
        'My very long morning soundtrack with an extended instrumental intro.mp3';
    await showHome(
      tester,
      gateway: FakeAlarmGateway(),
      width: 320,
      textScale: 2,
      alarms: [
        _morning.copyWith(soundLabel: 'Stale label'),
        const Alarm(
          id: 'tone',
          hour: 8,
          minute: 10,
          sound: 'sunrise',
          soundLabel: 'Gentle sunrise',
        ),
        const Alarm(
          id: 'file',
          hour: 9,
          minute: 20,
          sound: 'file:123',
          soundLabel: file,
        ),
      ],
    );
    expect(find.byKey(const ValueKey('alarm-sound-morning')), findsNothing);
    expect(find.text('Stale label'), findsNothing);
    await tester.scrollUntilVisible(find.text(appStrings.gentleSunrise), 180);
    expect(find.text('Gentle sunrise'), findsNothing);
    await tester.scrollUntilVisible(find.text(file), 180);
    expect(tester.widget<Text>(find.text(file)).maxLines, 2);
    expect(find.text('file:123'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'enabling a later alarm shows its confirmed time and disabling clears the notice',
    (tester) async {
      final gateway = FakeAlarmGateway()
        ..nextScheduleTime = DateTime(2026, 10, 23, 9, 47);
      final controller = await showHome(
        tester,
        gateway: gateway,
        alarms: [
          _morning,
          const Alarm(id: 'later', hour: 10, minute: 0, enabled: false),
        ],
      );
      final toggle = find.byKey(const ValueKey('alarm-toggle-later'));
      await tester.scrollUntilVisible(toggle, 150);
      await Scrollable.ensureVisible(tester.element(toggle), alignment: .4);
      await tester.pumpAndSettle();
      expect(toggle.hitTestable(), findsOneWidget);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(controller.nextAlarm(controller.now)?.id, _morning.id);
      final notice = find.widgetWithText(
        SnackBar,
        'Будильник на ${appClock(9, 47)} сработает через 3 ч 47 мин.',
      );
      expect(notice, findsOneWidget);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(notice, findsNothing);
      gateway.rejectSchedule = true;
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.textContaining('сработает через'), findsNothing);
      expect(find.text('Разрешение не предоставлено'), findsWidgets);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final supported in [true, false]) {
    testWidgets(
      'full editor hands off a countdown only for a scheduled alarm ($supported)',
      (tester) async {
        final gateway = FakeAlarmGateway()
          ..supported = supported
          ..nextScheduleTime = DateTime(2026, 10, 23, 6, 25);
        await showHome(tester, gateway: gateway, alarms: const []);
        await tester.tap(find.byKey(const ValueKey('add-alarm')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('save-alarm')));
        await tester.pumpAndSettle();
        expect(find.byType(AlarmEditor), findsNothing);
        expect(
          find.textContaining('сработает через 25 мин.'),
          supported ? findsOneWidget : findsNothing,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('first screen keeps the alarm controls clear of the add action', (
    tester,
  ) async {
    final gateway = FakeAlarmGateway();
    await showHome(tester, gateway: gateway);
    final add = find.byKey(const ValueKey('add-alarm'));
    final card = find.byKey(const ValueKey('alarm-card-morning'));
    final toggle = find.byKey(const ValueKey('alarm-toggle-morning'));

    expect(find.text('Пятница, 23 октября'), findsOneWidget);
    expect(find.text('До будильника 1 ч 30 мин'), findsOneWidget);
    expect(find.text('Телефон ещё не проверен'), findsOneWidget);
    expect(find.byType(FloatingActionButton), findsOneWidget);
    expect(toggle.hitTestable(), findsOneWidget);
    expect(
      tester.getRect(card).bottom,
      lessThanOrEqualTo(tester.getRect(add).top),
    );
    expect(
      tester.getRect(add).bottom,
      lessThanOrEqualTo(tester.getRect(find.byType(NavigationBar)).top),
    );

    await tester.tap(add);
    await tester.pumpAndSettle();
    expect(find.byType(AlarmEditor), findsOneWidget);
    expect(tester.widget<AlarmEditor>(find.byType(AlarmEditor)).alarm, isNull);
    expect(gateway.scheduleCalls, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('today snooze label is centered in its card at large text size', (
    tester,
  ) async {
    await showHome(
      tester,
      gateway: FakeAlarmGateway(),
      width: 320,
      textScale: 2,
      events: [
        AlarmEvent(
          eventId: 'one',
          alarmId: _morning.id,
          occurrenceId: 'wake',
          type: 'snoozed',
          at: DateTime(2026, 10, 23, 5),
        ),
      ],
    );
    final label = find.text('Переносы сегодня: 1');
    await tester.scrollUntilVisible(label, 160);
    await tester.pumpAndSettle();
    expect(tester.getCenter(label).dx, 160);
    expect(tester.widget<Text>(label).textAlign, TextAlign.center);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'keyboard Done cannot validate the first digit of invalid minutes',
    (tester) async {
      final gateway = FakeAlarmGateway();
      final controller = await showHome(tester, gateway: gateway);
      final time = find.byKey(const ValueKey('alarm-time-morning'));
      await tester.ensureVisible(time);
      await tester.pumpAndSettle();
      await tester.tap(time);
      await tester.pumpAndSettle();
      final minutes = find.byKey(const ValueKey('time-minute-input'));
      await tester.enterText(minutes, '');
      await tester.pump();
      tester.testTextInput.enterText('9');
      tester.testTextInput.enterText('99');
      await tester.pump();
      expect(tester.widget<TextField>(minutes).controller!.text, '99');
      for (final text in ['', '9', '99']) {
        await tester.enterText(minutes, text);
        await tester.pump();
      }
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(minutes).controller!.text, '99');
      expect(find.text('00–59'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, appStrings.done),
            )
            .onPressed,
        isNull,
      );
      await tester.enterText(
        find.byKey(const ValueKey('time-hour-input')),
        '08',
      );
      await tester.pump();
      expect(tester.widget<TextField>(minutes).controller!.text, '99');
      await tester.tapAt(const Offset(6, 8));
      await tester.pumpAndSettle();
      expect(gateway.scheduleCalls, isEmpty);
      expect(controller.alarms.single.hour, _morning.hour);
      expect(controller.alarms.single.minute, _morning.minute);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'quick editor cannot arm an alarm disabled while the sheet was open',
    (tester) async {
      final gateway = FakeAlarmGateway();
      final controller = await showHome(tester, gateway: gateway);
      final time = find.byKey(const ValueKey('alarm-time-morning'));
      await tester.ensureVisible(time);
      await tester.pumpAndSettle();
      await tester.tap(time);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('time-minute-input')),
        '45',
      );
      await tester.pump();
      gateway.nativeAlarms[_morning.id] = _morning.copyWith(enabled: false);
      await controller.refreshStatus();
      await tester.pump();
      await tester.tap(find.text(appStrings.done));
      await tester.pumpAndSettle();
      expect(gateway.scheduleCalls, isEmpty);
      expect(controller.alarms.single.enabled, isFalse);
      expect(find.text(appStrings.alarmChangedWhileEditing), findsWidgets);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final enabled in [false, true]) {
    testWidgets('outside tap saves valid time and preserves enabled=$enabled', (
      tester,
    ) async {
      final gateway = FakeAlarmGateway();
      final controller = await showHome(
        tester,
        gateway: gateway,
        alarms: [_morning.copyWith(enabled: enabled)],
      );
      final time = find.byKey(const ValueKey('alarm-time-morning'));
      Future<void> edit(String minute, {bool done = false}) async {
        await tester.ensureVisible(time);
        await tester.pumpAndSettle();
        await tester.tap(time);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('time-hour-input')),
          '08',
        );
        await tester.enterText(
          find.byKey(const ValueKey('time-minute-input')),
          minute,
        );
        await tester.pump();
        if (done) {
          await tester.tap(find.text(appStrings.done));
        } else {
          await tester.tapAt(const Offset(6, 8));
        }
        await tester.pumpAndSettle();
      }

      await edit('99');
      expect(gateway.scheduleCalls, isEmpty);
      expect(controller.alarms.single.hour, 7);
      await edit('17');
      final alarm = controller.alarms.single;
      expect((alarm.hour, alarm.minute, alarm.enabled), (8, 17, enabled));
      expect(gateway.scheduleCalls.single.enabled, enabled);
      await edit('19', done: true);
      expect(controller.alarms.single.enabled, isTrue);
      expect(controller.alarms.single.minute, 19);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('quick time carries its draft into settings ($enabled)', (
      tester,
    ) async {
      final alarm = _morning.copyWith(
        enabled: enabled,
        dismissalMode: 'normal',
      );
      final gateway = FakeAlarmGateway();
      final controller = await showHome(
        tester,
        gateway: gateway,
        alarms: [alarm],
        width: 320,
        textScale: 1.5,
      );
      tester.view.viewPadding = const FakeViewPadding(
        left: 8,
        right: 8,
        top: 24,
        bottom: 34,
      );
      tester.view.padding = tester.view.viewPadding;
      addTearDown(tester.view.resetPadding);
      addTearDown(tester.view.resetViewPadding);
      addTearDown(tester.view.resetViewInsets);
      final calls = gateway.scheduleCalls.length;
      final time = find.byKey(const ValueKey('alarm-time-morning'));
      await tester.scrollUntilVisible(time, 160);
      await tester.ensureVisible(time);
      await tester.pumpAndSettle();
      await tester.tap(time);
      await tester.pumpAndSettle();
      final hour = find.byKey(const ValueKey('time-hour-input'));
      final minute = find.byKey(const ValueKey('time-minute-input'));
      final actions = find.byKey(const ValueKey('full-alarm-settings'));
      expect(tester.getBottomRight(actions).dy, lessThanOrEqualTo(844 - 34));
      expect(actions.hitTestable(), findsOneWidget);
      await tester.enterText(hour, '08');
      tester.view.padding = const FakeViewPadding(left: 8, right: 8, top: 24);
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pumpAndSettle();
      expect(tester.getBottomRight(actions).dy, lessThanOrEqualTo(844 - 300));
      expect(actions.hitTestable(), findsOneWidget);
      await tester.enterText(minute, '');
      await tester.pump();
      final settings = find.byKey(const ValueKey('full-alarm-settings'));
      expect(tester.widget<TextButton>(settings).onPressed, isNull);
      await tester.enterText(minute, '17');
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      await tester.ensureVisible(settings);
      await tester.pumpAndSettle();
      await tester.tap(settings);
      await tester.pumpAndSettle();
      expect(find.byType(AlarmEditor), findsOneWidget);
      expect(tester.widget<TextField>(hour).controller!.text, '08');
      expect(tester.widget<TextField>(minute).controller!.text, '17');
      expect(gateway.scheduleCalls.length, calls);
      expect(controller.alarms.single.hour, 7);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(controller.alarms.single.hour, 8);
      expect(controller.alarms.single.minute, 17);
      expect(controller.alarms.single.enabled, enabled);
      expect(controller.alarms.single.weekdays, alarm.weekdays);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('editing and toggling remain separate actions on an alarm', (
    tester,
  ) async {
    final gateway = FakeAlarmGateway();
    final controller = await showHome(tester, gateway: gateway);
    final card = find.byKey(const ValueKey('alarm-card-morning'));
    await tester.tap(
      find.descendant(of: card, matching: find.text('Рабочее утро')),
    );
    await tester.pumpAndSettle();
    final editor = find.byType(AlarmEditor);
    expect(tester.widget<AlarmEditor>(editor).alarm?.id, 'morning');
    Navigator.of(tester.element(editor)).pop();
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('alarm-toggle-morning')));
    await tester.pumpAndSettle();
    expect(controller.alarms.single.enabled, isFalse);
    expect(gateway.scheduleCalls.single.enabled, isFalse);
    expect(find.byType(AlarmEditor), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a rejected toggle keeps its state and exposes the failure', (
    tester,
  ) async {
    final gateway = FakeAlarmGateway()..rejectSchedule = true;
    final controller = await showHome(tester, gateway: gateway);
    await tester.tap(find.byKey(const ValueKey('alarm-toggle-morning')));
    await tester.pumpAndSettle();

    expect(controller.alarms.single.enabled, isTrue);
    expect(find.textContaining('Разрешение не предоставлено'), findsWidgets);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('pending device check remains explicit and opens its status', (
    tester,
  ) async {
    final gateway = FakeAlarmGateway();
    await showHome(
      tester,
      gateway: gateway,
      check: DeviceAlarmCheck(
        sourceAlarmId: 'morning',
        previewAlarmId: 'preview:pending',
        startedAt: DateTime(2026, 10, 23, 5, 59, 50),
        dueAt: DateTime(2026, 10, 23, 6, 0, 10),
      ),
    );
    expect(find.text('Проверка срабатывания начата'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('home-device-check')));
    await tester.pumpAndSettle();
    expect(find.byType(DeviceCheckScreen), findsOneWidget);
    expect(gateway.scheduleCalls, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('all training choices remain reachable above navigation', (
    tester,
  ) async {
    final gateway = FakeAlarmGateway();
    await showHome(tester, gateway: gateway);
    await tester.tap(find.text('Задания'));
    await tester.pumpAndSettle();
    final navigationTop = tester.getRect(find.byType(NavigationBar)).top;
    for (final kind in ChallengeKind.values) {
      final row = find.byKey(ValueKey('practice-kind-${kind.name}'));
      await tester.scrollUntilVisible(row, 150);
      await tester.pumpAndSettle();
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      expect(row.hitTestable(), findsOneWidget, reason: kind.name);
      final bounds = tester.getRect(row);
      expect(bounds.height, greaterThanOrEqualTo(48));
      expect(
        bounds.bottom,
        lessThanOrEqualTo(navigationTop),
        reason: kind.name,
      );
    }

    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('practice-kind-sequence')),
      -160,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Порядок'));
    await tester.pumpAndSettle();
    final practice = tester.widget<ChallengeScreen>(
      find.byType(ChallengeScreen),
    );
    expect(practice.kind, ChallengeKind.sequence);
    expect(practice.practice, isTrue);
    expect(gateway.scheduleCalls, isEmpty);
    expect(gateway.dismissCalls, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'narrow enlarged text keeps add, alarm actions and training usable',
    (tester) async {
      final gateway = FakeAlarmGateway();
      await showHome(tester, gateway: gateway, width: 320, textScale: 1.5);
      expect(
        find.byKey(const ValueKey('add-alarm')).hitTestable(),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      final time = find.byKey(const ValueKey('alarm-time-morning'));
      await tester.scrollUntilVisible(time, 160);
      await tester.ensureVisible(time);
      await tester.pumpAndSettle();
      await tester.tap(time);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('time-hour-input')), findsOneWidget);
      expect(find.byType(AlarmEditor), findsNothing);
      expect(find.byKey(const ValueKey('time-remaining')), findsOneWidget);
      expect(find.text('До звонка 1 ч 30 мин'), findsOneWidget);
      Navigator.of(tester.element(find.text('Готово'))).pop();
      await tester.pumpAndSettle();

      await tester.tap(find.text('Задания'));
      await tester.pumpAndSettle();
      final mixed = find.byKey(const ValueKey('practice-kind-mixed'));
      await tester.scrollUntilVisible(mixed, 160);
      await tester.pumpAndSettle();
      await tester.ensureVisible(mixed);
      await tester.pumpAndSettle();
      expect(mixed.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(mixed);
      await tester.pumpAndSettle();
      expect(
        tester.widget<ChallengeScreen>(find.byType(ChallengeScreen)).kind,
        ChallengeKind.mixed,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('empty preview exposes one create action with enlarged text', (
    tester,
  ) async {
    final gateway = FakeAlarmGateway()..supported = false;
    await showHome(
      tester,
      gateway: gateway,
      alarms: const [],
      width: 320,
      textScale: 1.5,
    );
    expect(find.byTooltip('Добавить будильник'), findsOneWidget);
    expect(find.text('Режим знакомства'), findsOneWidget);
    await tester.tap(find.byTooltip('Добавить будильник'));
    await tester.pumpAndSettle();
    expect(find.byType(AlarmEditor), findsOneWidget);
    expect(gateway.scheduleCalls, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets(
    'time sorting keeps ties and neighbor controls during a queued toggle',
    (tester) async {
      const late = Alarm(id: 'late', hour: 23, minute: 0, enabled: false);
      const tieA = Alarm(id: 'tie-a', hour: 7, minute: 0);
      const tieB = Alarm(id: 'tie-b', hour: 7, minute: 0);
      final gateway = FakeAlarmGateway();
      final controller = await showHome(
        tester,
        gateway: gateway,
        alarms: [late, tieA, tieB],
      );
      tester.view.physicalSize = const Size(390, 2400);
      await tester.pumpAndSettle();
      Finder card(String id) => find.byKey(ValueKey('alarm-card-$id'));
      final before = tester.element(card('tie-b'));
      expect(
        tester.getTopLeft(card('tie-a')).dy,
        lessThan(tester.getTopLeft(card('tie-b')).dy),
      );
      expect(
        tester.getTopLeft(card('tie-b')).dy,
        lessThan(tester.getTopLeft(card('late')).dy),
      );
      final gate = Completer<void>();
      gateway.beforeSchedule = () => gate.future;
      final pending = controller.setEnabled(tieA, false);
      await tester.pump();
      expect(
        tester
            .widget<Switch>(find.byKey(const ValueKey('alarm-toggle-tie-a')))
            .onChanged,
        isNull,
      );
      expect(
        tester
            .widget<Switch>(find.byKey(const ValueKey('alarm-toggle-tie-b')))
            .onChanged,
        isNotNull,
      );
      expect(
        tester
            .widget<FloatingActionButton>(
              find.byKey(const ValueKey('add-alarm')),
            )
            .onPressed,
        isNotNull,
      );
      expect(tester.element(card('tie-b')), same(before));
      gate.complete();
      await pending;
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(card('tie-a')).dy,
        lessThan(tester.getTopLeft(card('tie-b')).dy),
      );
      gateway.beforeSchedule = null;
      await controller.saveAlarm(
        controller.alarmById('late')!.copyWith(hour: 6),
      );
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(card('late')).dy,
        lessThan(tester.getTopLeft(card('tie-a')).dy),
      );
      expect(tester.element(card('tie-b')), same(before));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
