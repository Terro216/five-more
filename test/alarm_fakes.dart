import 'package:five_more/models/alarm.dart';
import 'package:five_more/services/alarm_gateway.dart';
import 'package:five_more/services/alarm_storage.dart';

class MemoryAlarmStorage implements AlarmStorage {
  AlarmSnapshot snapshot = const AlarmSnapshot();
  bool failLoad = false;
  bool failSave = false;
  int saves = 0;

  @override
  Future<List<AlarmEvent>> eventsBetween(DateTime from, DateTime until) async =>
      snapshot.events
          .where((e) => !e.at.isBefore(from) && e.at.isBefore(until))
          .toList();

  @override
  Future<AlarmSnapshot> load() async {
    if (failLoad) throw StateError('Corrupt storage');
    return snapshot;
  }

  @override
  Future<void> save(AlarmSnapshot value) async {
    if (failSave) throw StateError('Storage full');
    saves++;
    snapshot = AlarmSnapshot(
      alarms: [...value.alarms],
      events: [...value.events],
      deviceCheck: value.deviceCheck,
    );
  }
}

class FakeAlarmGateway implements AlarmGateway {
  bool supported = true;
  bool rejectSchedule = false;
  DateTime? nextScheduleTime;
  final nativeAlarms = <String, Alarm>{};
  final scheduleCalls = <Alarm>[];
  final cancelCalls = <String>[];
  final snoozeCalls = <String>[];
  final dismissCalls = <String>[];
  final acknowledged = <String>[];
  final pendingEvents = <AlarmEvent>[];
  RingingAlarm? ringing;
  final snoozedAlarms = <RingingAlarm>[];
  @override
  Future<List<RingingAlarm>> getSnoozedAlarms() async => [...snoozedAlarms];
  Future<void> Function()? beforeSchedule;
  void Function(List<String>)? beforeAck;

  @override
  Future<AlarmDeviceStatus> status() async => AlarmDeviceStatus(
    platform: supported ? 'android' : 'preview',
    supported: supported,
    exactAlarms: supported,
    notifications: supported,
    fullScreenIntent: supported,
    alarms: nativeAlarms.values.toList(),
  );

  @override
  Future<void> requestPermissions({String? target}) async {}

  @override
  Future<AlarmResult> restoreAlarms() async => const AlarmResult(ok: true);

  @override
  Future<AlarmResult> schedule(Alarm alarm) async {
    scheduleCalls.add(alarm);
    await beforeSchedule?.call();
    if (rejectSchedule) {
      return const AlarmResult(ok: false, error: 'Разрешение не предоставлено');
    }
    final next = alarm.enabled
        ? nextScheduleTime ?? alarm.nextOccurrence(DateTime(2026, 10, 13, 20))
        : null;
    nativeAlarms[alarm.id] = alarm.copyWith(
      nextAt: next,
      clearNextAt: !alarm.enabled,
    );
    return AlarmResult(ok: true, nextAt: next);
  }

  @override
  Future<AlarmResult> quiet(
    String id,
    String occurrenceId,
    int generation,
  ) async => const AlarmResult(ok: true);

  @override
  Future<AlarmResult> cancel(String id, {bool remove = false}) async {
    cancelCalls.add(id);
    final old = nativeAlarms[id];
    if (remove) {
      nativeAlarms.remove(id);
    } else if (old != null) {
      nativeAlarms[id] = old.copyWith(enabled: false, clearNextAt: true);
    }
    return const AlarmResult(ok: true);
  }

  @override
  Future<AlarmResult> snooze(
    String id, {
    required String occurrenceId,
    required int generation,
    int? minutes,
  }) async {
    snoozeCalls.add(id);
    ringing = null;
    return const AlarmResult(ok: true);
  }

  @override
  Future<AlarmResult> dismiss(
    String id, {
    bool emergency = false,
    String? occurrenceId,
    int? generation,
  }) async {
    dismissCalls.add(id);
    snoozedAlarms.removeWhere((a) => a.alarm.id == id);
    ringing = null;
    return const AlarmResult(ok: true);
  }

  @override
  Future<AlarmResult> testAlarm(String id, {int delaySeconds = 5}) async =>
      const AlarmResult(ok: true);

  @override
  Future<AlarmResult> cancelTestAlarm(String id) async =>
      const AlarmResult(ok: true);

  @override
  Future<RingingAlarm?> getRingingAlarm() async => ringing;

  @override
  Future<List<AlarmEvent>> drainEvents() async => [...pendingEvents];

  @override
  Future<void> ackEvents(List<String> eventIds) async {
    beforeAck?.call(eventIds);
    acknowledged.addAll(eventIds);
    pendingEvents.removeWhere((event) => eventIds.contains(event.eventId));
  }
}
