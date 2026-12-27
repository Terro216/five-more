import 'package:five_more/app/alarm_controller.dart';
import 'package:five_more/app/five_more_app.dart';
import 'package:five_more/features/challenges/challenge_models.dart';
import 'package:five_more/l10n/strings.dart';
import 'package:five_more/models/alarm.dart';
import 'package:five_more/services/alarm_gateway.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'alarm_fakes.dart';
import 'ui_helpers.dart';

class _Queue extends FakeAlarmGateway {
  final second = RingingAlarm(
    alarm: const Alarm(
      id: 'b',
      title: 'Второй',
      hour: 7,
      minute: 31,
      snoozeBudgetMinutes: 20,
    ),
    occurrenceId: 'second',
    snoozesUsed: 2,
    snoozedMinutes: 7,
    firedAt: DateTime(2026, 12, 12, 7, 31),
  );

  @override
  Future<AlarmResult> dismiss(
    String id, {
    bool emergency = false,
    String? occurrenceId,
    int? generation,
  }) async {
    final result = await super.dismiss(
      id,
      emergency: emergency,
      occurrenceId: occurrenceId,
      generation: generation,
    );
    if (id == 'a') ringing = second;
    return result;
  }

  @override
  Future<AlarmResult> snooze(
    String id, {
    required String occurrenceId,
    required int generation,
    int? minutes,
  }) async {
    expect((id, occurrenceId, generation), ('a', 'first', 1));
    final result = await super.snooze(
      id,
      occurrenceId: occurrenceId,
      generation: generation,
      minutes: minutes,
    );
    ringing = second;
    return result;
  }
}

RingingAlarm _first(int waiting) => RingingAlarm.fromJson({
  'id': 'a',
  'hour': 7,
  'minute': 30,
  'occurrenceId': 'first',
  'snoozesUsed': 1,
  'difficulty': 'hard',
  'challengeKind': 'math',
  'waitingAlarms': waiting,
  'firedAt': DateTime(2026, 12, 12, 7, 30).millisecondsSinceEpoch,
});

void main() {
  testWidgets(
    'an overlapping ring keeps the current problem and typed answer, then opens the next ring',
    (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final gateway = _Queue()..ringing = _first(0);
      final controller = AlarmController(
        gateway: gateway,
        storage: MemoryAlarmStorage(),
      );
      await controller.initialize(startPolling: false);
      await tester.pumpWidget(FiveMoreApp(controller: controller));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ringing-start-challenge')));
      await tester.pumpAndSettle();
      final field = find.byKey(const ValueKey('math-answer-input'));
      String problem() => tester.widget<Text>(find.textContaining(' × ')).data!;
      final firstProblem = problem();
      final answer = evaluateMath(firstProblem).toString();
      await tester.enterText(field, answer);
      tester.view.viewInsets = const FakeViewPadding(bottom: 230);
      gateway.ringing = _first(1);
      await controller.poll();
      await tester.pumpAndSettle();
      expect(problem(), firstProblem);
      expect(tester.widget<TextField>(field).controller!.text, answer);
      expect(
        find.text(appStrings.alarmsWaiting(1)).hitTestable(),
        findsOneWidget,
      );
      expect(
        find.text(appStrings.troubleWithTheChallenge).hitTestable(),
        findsOneWidget,
      );
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      expect(gateway.dismissCalls, isEmpty);
      expect(gateway.snoozeCalls, isEmpty);
      final rounds = ChallengeSession(
        kind: ChallengeKind.math,
        difficulty: ChallengeDifficulty.hard,
      ).totalSteps;
      for (var i = 0; i < rounds; i++) {
        if (i > 0) {
          await tester.enterText(field, evaluateMath(problem()).toString());
          // The answer button stays disabled until the input is valid.
          await tester.pump();
        }
        final submit = find.widgetWithText(FilledButton, appStrings.check);
        expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
        await tester.ensureVisible(find.text(appStrings.check));
        await tester.tap(find.text(appStrings.check));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));
        await tester.pumpAndSettle();
      }
      expect(gateway.dismissCalls, ['a']);
      expect(controller.ringing?.occurrenceId, 'second');
      expect(controller.ringing?.minutesRemaining, 13);
      expect(find.text('Второй'), findsOneWidget);
      expect(find.byKey(const ValueKey('ringing-emergency')), findsOneWidget);
      expect(
        (await controller.dismiss(
          alarmId: 'a',
          occurrenceId: 'first',
          generation: 1,
        )).ok,
        isFalse,
      );
      expect(gateway.dismissCalls, ['a']);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test(
    'snooze targets only the current generation and reveals the waiting ring',
    () async {
      final gateway = _Queue()..ringing = _first(1);
      final controller = AlarmController(
        gateway: gateway,
        storage: MemoryAlarmStorage(),
      );
      addTearDown(controller.dispose);
      await controller.initialize(startPolling: false);
      expect((await controller.snooze(generation: 0)).ok, isFalse);
      expect(gateway.snoozeCalls, isEmpty);
      expect((await controller.snooze(generation: 1)).ok, isTrue);
      expect(gateway.snoozeCalls, ['a']);
      expect(controller.ringing?.occurrenceId, 'second');
      expect(controller.ringing?.snoozesUsed, 2);
      expect(controller.ringing?.minutesRemaining, 13);
    },
  );
}
