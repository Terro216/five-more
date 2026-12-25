import 'package:five_more/app/alarm_controller.dart';
import 'package:five_more/l10n/strings.dart';
import 'package:five_more/models/alarm.dart';
import 'package:five_more/services/alarm_gateway.dart';
import 'package:five_more/services/alarm_storage.dart';
import 'package:five_more/services/local_database.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'alarm_fakes.dart';

class _Device extends FakeAlarmGateway {
  bool registered = true;
  bool permission = true;
  bool unavailable = false;

  @override
  Future<AlarmDeviceStatus> status() async {
    if (unavailable) throw PlatformException(code: 'transient');
    return AlarmDeviceStatus.fromJson({
      'supported': true,
      'platform': 'android',
      'exactAlarms': permission,
      'notifications': true,
      'alarms': [
        for (final alarm in nativeAlarms.values)
          {...alarm.toJson(), 'scheduled': registered},
      ],
    });
  }
}

class _ObservedDatabase extends LocalDatabase {
  _ObservedDatabase() : super(path: ':memory:');
  final batchSizes = <int>[];
  bool fail = false;

  @override
  Future<void> saveAlarmState(
    Map<String, Object?> state,
    Iterable<Map<String, Object?>> events,
  ) async {
    batchSizes.add(events.length);
    if (fail) throw StateError('Storage full');
    await super.saveAlarmState(state, events);
  }
}

void main() {
  final morning = DateTime(2026, 12, 12, 7);
  final next = morning.add(const Duration(minutes: 30));
  final alarm = Alarm(id: 'wake', hour: 7, minute: 30, nextAt: next);
  late _Device gateway;
  late MemoryAlarmStorage storage;
  late AlarmController controller;
  setUp(() {
    gateway = _Device()
      ..nativeAlarms[alarm.id] = alarm
      ..nextScheduleTime = next;
    storage = MemoryAlarmStorage()..snapshot = AlarmSnapshot(alarms: [alarm]);
    controller = AlarmController(
      gateway: gateway,
      storage: storage,
      now: () => morning,
    );
  });
  tearDown(() => controller.dispose());

  test(
    'unregistered, missing and revoked schedules never supply a countdown',
    () async {
      gateway.registered = false;
      await controller.initialize(startPolling: false);
      expect(controller.alarms.single.enabled, isTrue);
      expect(controller.isScheduled(alarm), isFalse);
      expect(controller.scheduleError(alarm), appStrings.scheduleUnconfirmed);
      expect(controller.nextAlarm(morning), isNull);
      gateway.registered = true;
      await controller.refreshStatus();
      expect(controller.nextAlarm(morning)?.id, alarm.id);
      expect(controller.nextAlarm(next), isNull);
      gateway.permission = false;
      await controller.refreshStatus();
      expect(controller.isScheduled(alarm), isFalse);
      expect(controller.nextAlarm(morning), isNull);
      gateway.permission = true;
      gateway.nativeAlarms.clear();
      await controller.refreshStatus();
      expect(controller.nextAlarm(morning), isNull);
      expect((await controller.setEnabled(alarm, true)).ok, isTrue);
      expect(controller.nextAlarm(morning)?.id, alarm.id);
    },
  );

  test(
    'a broken status reply cannot erase an alarm or mask a real ring',
    () async {
      gateway.unavailable = true;
      await controller.initialize(startPolling: false);
      expect(controller.device.unavailable, isTrue);
      expect((await controller.deleteAlarm(alarm.id)).ok, isFalse);
      expect(
        (await controller.saveAlarm(alarm.copyWith(minute: 45))).ok,
        isFalse,
      );
      expect(storage.snapshot.alarms.single.minute, 30);
      gateway.ringing = RingingAlarm(
        alarm: alarm,
        occurrenceId: 'live',
        firedAt: morning,
        snoozesUsed: 2,
      );
      await controller.poll();
      expect(controller.ringing?.occurrenceId, 'live');
      expect((await controller.dismiss(emergency: true)).ok, isTrue);
      expect(gateway.dismissCalls, [alarm.id]);
      gateway.unavailable = false;
      await controller.poll();
      expect(controller.device.unavailable, isFalse);
      expect(controller.nextAlarm(morning)?.id, alarm.id);
    },
  );

  test(
    'a committed schedule with a failed local snapshot retries only storage',
    () async {
      await controller.initialize(startPolling: false);
      storage.failSave = true;
      final result = await controller.saveAlarm(alarm);
      expect(result.ok, isTrue);
      expect(controller.error, appStrings.alarmStateSavePending);
      storage.failSave = false;
      await controller.poll();
      expect(controller.error, isNull);
      expect(storage.snapshot.events.single.type, 'armed');
      expect(gateway.scheduleCalls, hasLength(1));
    },
  );

  test(
    're-enabling an expired nap repeats its original interval from now',
    () async {
      final nap = alarm.copyWith(
        enabled: false,
        oneShotAt: morning.subtract(const Duration(hours: 1)),
        armedAt: morning.subtract(const Duration(minutes: 80)),
      );
      gateway.nativeAlarms[nap.id] = nap;
      gateway.nextScheduleTime = morning.add(const Duration(minutes: 20));
      await controller.initialize(startPolling: false);
      expect((await controller.setEnabled(nap, true)).ok, isTrue);
      final saved = gateway.scheduleCalls.single;
      expect(saved.oneShotAt, gateway.nextScheduleTime);
      expect(saved.armedAt, morning);
      expect(saved.hour, 7);
      expect(saved.minute, 20);
    },
  );

  test(
    'mobile status exceptions and incomplete maps do not enable preview mode',
    () async {
      const channel = MethodChannel('five_more/alarm');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final native = NativeAlarmGateway();
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => throw PlatformException(code: 'failed'),
      );
      expect((await native.status()).unavailable, isTrue);
      messenger.setMockMethodCallHandler(channel, (_) async => {'ok': false});
      expect((await native.status()).unavailable, isTrue);
    },
  );

  test(
    'SQLite writes only new events and retries an interrupted delta',
    () async {
      await LocalDatabase.instance.close();
      final db = _ObservedDatabase();
      LocalDatabase.instance = db;
      final local = LocalAlarmStorage();
      AlarmEvent event(int i) => AlarmEvent(
        eventId: 'event-$i',
        occurrenceId: 'wake-$i',
        alarmId: alarm.id,
        type: 'dismissed',
        at: morning.add(Duration(minutes: i)),
        exitKind: 'challenge',
      );
      final initial = AlarmSnapshot(events: List.generate(500, event));
      await local.save(initial);
      final loaded = await local.load();
      await local.save(loaded);
      final changed = AlarmSnapshot(events: [...loaded.events, event(500)]);
      db.fail = true;
      await expectLater(local.save(changed), throwsStateError);
      db.fail = false;
      await local.save(changed);
      expect(db.batchSizes, [500, 0, 1, 1]);
      expect((await local.load()).events.last.exitKind, 'challenge');
      expect((await db.pending()).first['data'], isNot(contains('exitKind')));
    },
  );

  test(
    'a previously synced event accepts local details without uploading them',
    () async {
      final event = AlarmEvent(
        eventId: 'dismissed',
        alarmId: alarm.id,
        occurrenceId: 'morning',
        type: 'dismissed',
        at: morning,
        exitKind: 'challenge',
      );
      final db = LocalDatabase.instance;
      await db.receive({
        'kind': 'event',
        'id': event.eventId,
        'data': event.toJson(),
        'revision': 1,
        'at': morning.millisecondsSinceEpoch,
      });
      gateway.pendingEvents.add(event);
      final reopened = AlarmController(
        gateway: gateway,
        storage: LocalAlarmStorage(),
        now: () => morning,
      );
      addTearDown(reopened.dispose);
      await reopened.initialize(startPolling: false);
      expect((await db.records('event')).single['exitKind'], 'challenge');
      expect(await db.pending(), isEmpty);
      expect(gateway.acknowledged, [event.eventId]);
    },
  );
}
