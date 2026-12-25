import 'package:five_more/app/alarm_controller.dart';
import 'package:five_more/features/challenges/challenge_models.dart';
import 'package:five_more/services/alarm_gateway.dart';
import 'package:five_more/services/alarm_storage.dart';
import 'package:five_more/services/local_database.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('restoring two native rings after a lost ack preserves each occurrence and its minute budget', () async {
    const channel = MethodChannel('five_more/alarm');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final now = DateTime(2026, 12, 12, 7, 30);
    final start = now.subtract(const Duration(days: 1));
    final first = {
      'id': 'a',
      'occurrenceId': 'wake-a',
      'state': 'ringing',
      'hour': 7,
      'minute': 30,
      'enabled': true,
      'scheduled': true,
      'firedAt': start.millisecondsSinceEpoch,
      'difficulty': 'easy',
      'escalateOnSnooze': true,
      'snoozeBudgetMinutes': 15,
      'snoozesUsed': 3,
      'snoozedMinutes': 14,
      'waitingAlarms': 1,
    };
    final second = {
      ...first,
      'id': 'b',
      'occurrenceId': 'wake-b',
      'firedAt': start.millisecondsSinceEpoch + 60000,
      'snoozesUsed': 1,
      'snoozedMinutes': 2,
      'waitingAlarms': 0,
    };
    final events = [
      for (final alarm in [first, second])
        {
          ...alarm,
          'eventId': 'fire-${alarm['id']}',
          'type': 'fired',
          'at': alarm['firedAt'],
        },
      {
        'id': 'preview:check',
        'occurrenceId': 'check-only',
        'eventId': 'preview-timeout',
        'type': 'timed_out',
        'at': start.millisecondsSinceEpoch,
      },
    ];
    final actions = <MethodCall>[];
    final durableAtAck = <Set<Object?>>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'status':
          return {
            'platform': 'android',
            'supported': true,
            'exactAlarms': true,
            'notifications': true,
            'alarms': [first, second],
          };
        case 'getRingingAlarm':
          return actions.isEmpty ? first : second;
        case 'getSnoozedAlarms':
          return [
            if (actions.isNotEmpty)
              {
                ...first,
                'state': 'snoozed',
                'snoozesUsed': 4,
                'snoozedMinutes': 15,
                'nextAt': now.millisecondsSinceEpoch + 60000,
              },
          ];
        case 'drainEvents':
          return events;
        case 'ackEvents':
          final saved = await LocalDatabase.instance.records('event');
          durableAtAck.add(saved.map((row) => row['eventId']).toSet());
          if (durableAtAck.length == 1) {
            throw PlatformException(code: 'interrupted');
          }
          events.clear();
          return {'ok': true};
        default:
          actions.add(call);
          return {'ok': true};
      }
    });

    Future<AlarmController> reopen() async {
      final controller = AlarmController(
        gateway: NativeAlarmGateway(),
        storage: LocalAlarmStorage(),
        now: () => now,
      );
      await controller.initialize(startPolling: false);
      return controller;
    }

    final before = await reopen();
    expect(before.ringing?.waitingAlarms, 1);
    expect(events, hasLength(3));
    before.dispose();
    final restored = await reopen();
    addTearDown(restored.dispose);
    expect(restored.events, hasLength(2));
    expect(durableAtAck, [
      {'fire-a', 'fire-b'},
      {'fire-a', 'fire-b'},
    ]);
    expect(events, isEmpty);
    expect(restored.ringing?.occurrenceId, 'wake-a');
    expect(restored.ringing?.firedAt, start);
    expect(restored.ringing?.minutesRemaining, 1);
    expect(restored.ringing?.challengeDifficulty, ChallengeDifficulty.extreme);
    expect(restored.ringing?.alarm.difficulty, ChallengeDifficulty.easy);
    expect((await restored.snooze(generation: 2)).ok, isFalse);
    expect((await restored.snooze(minutes: 2)).ok, isFalse);
    expect(actions, isEmpty);

    expect((await restored.snooze()).ok, isTrue);
    expect(actions.single.method, 'snooze');
    expect(actions.single.arguments, {
      'id': 'a',
      'occurrenceId': 'wake-a',
      'generation': 3,
      'minutes': 1,
    });
    expect(restored.ringing?.occurrenceId, 'wake-b');
    expect(restored.ringing?.minutesRemaining, 13);
    expect(restored.ringing?.challengeDifficulty, ChallengeDifficulty.medium);
    expect(restored.snoozedAlarms.single.occurrenceId, 'wake-a');
    expect(restored.snoozedAlarms.single.minutesRemaining, 0);
    expect(restored.snoozedAlarms.single.snoozesUsed, 4);
    final stale = await restored.dismiss(
      alarmId: 'a',
      occurrenceId: 'wake-a',
      generation: 3,
    );
    expect(stale.ok, isFalse);
    expect(actions, hasLength(1));
    expect(restored.ringing?.occurrenceId, 'wake-b');
  });
}
